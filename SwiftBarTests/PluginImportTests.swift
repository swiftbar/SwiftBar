import Combine
import Foundation
import Testing

@testable import SwiftBar

private let script = Data("#!/bin/sh\necho imported\n".utf8)

@MainActor
struct PluginImportTests {
    private func importPlugin(_ url: URL, with manager: PluginManager) async -> Result<Any, PluginManager.ImportPluginError> {
        await withCheckedContinuation { continuation in
            manager.importPlugin(from: url) { result in
                #expect(Thread.isMainThread)
                continuation.resume(returning: result)
            }
        }
    }

    private func download(_ url: URL, to directory: URL) async -> Result<URL, PluginManager.ImportPluginError> {
        await withCheckedContinuation { continuation in
            downloadPluginFile(from: url, temporaryDirectory: directory) { continuation.resume(returning: $0) }
        }
    }

    @Test func downloadInstallsAnExecutableFile() async throws {
        let server = try LoopbackHTTPServer { _ in .init(headers: ["Content-Type": "text/plain"], body: script) }
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }

        let result = await importPlugin(server.baseURL.appendingPathComponent("my plugin.1h.sh"), with: TestDirectoryPluginManager(pluginDirectoryURL: folder))

        #expect(throws: Never.self) { try result.get() }
        let installed = folder.appendingPathComponent("my plugin.1h.sh")
        #expect(try Data(contentsOf: installed) == script)
        #expect(FileManager.default.isExecutableFile(atPath: installed.path))
    }

    @Test func downloadLeavesNeighbouringFilesAlone() async throws {
        let server = try LoopbackHTTPServer { _ in .init(headers: ["Content-Type": "text/plain"], body: script) }
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let neighbour = temporary.appendingPathComponent("plugin.sh")
        try Data("keep".utf8).write(to: neighbour)

        let file = try await download(server.baseURL.appendingPathComponent("plugin.sh"), to: temporary).get()

        #expect(file.deletingLastPathComponent().path != temporary.path)
        #expect(try Data(contentsOf: neighbour) == Data("keep".utf8))
    }

    @Test(arguments: ["", "/", "/.", "/..", "/%2e%2e", "/a%2Fb.sh", "/..%2Fb.sh", "/x%00.sh"])
    func unsafeFileNamesAreRejectedBeforeAnyRequest(path: String) async throws {
        let server = try LoopbackHTTPServer { _ in .init(body: script) }
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let base = String(server.baseURL.absoluteString.dropLast())
        let url = try #require(URL(string: base + path))

        #expect(importedPluginFileName(for: url) == nil)
        let result = await download(url, to: temporary)
        #expect(throws: PluginManager.ImportPluginError.badURL) { _ = try result.get() }
        #expect(server.requestedPaths.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty)
    }

    @Test(arguments: [(404, "text/plain"), (500, "text/plain"), (200, "text/html; charset=utf-8"), (200, "application/xhtml+xml")])
    func errorAndWebPagesAreNotInstalled(status: Int, type: String) async throws {
        let server = try LoopbackHTTPServer { _ in .init(status: status, headers: ["Content-Type": type], body: script) }
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }

        let result = await importPlugin(server.baseURL.appendingPathComponent("plugin.sh"), with: TestDirectoryPluginManager(pluginDirectoryURL: folder))

        #expect(throws: PluginManager.ImportPluginError.badResponse) { _ = try result.get() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func temporaryDirectoryIsRemovedWhenInstallationFails() async throws {
        let server = try LoopbackHTTPServer { _ in .init(headers: ["Content-Type": "text/plain"], body: script) }
        let folder = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = "occupied-\(UUID().uuidString).sh"
        try Data("mine".utf8).write(to: folder.appendingPathComponent(name))

        let result = await importPlugin(server.baseURL.appendingPathComponent(name), with: TestDirectoryPluginManager(pluginDirectoryURL: folder))

        #expect(throws: PluginManager.ImportPluginError.importFail) { _ = try result.get() }
        #expect(try Data(contentsOf: folder.appendingPathComponent(name)) == Data("mine".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("swiftbar-import-") && FileManager.default.fileExists(atPath: $0.appendingPathComponent(name).path) }
        #expect(leftovers.isEmpty)
    }

    /// Trusts the self-signed certificate of the test server.
    private final class TrustingDelegate: NSObject, URLSessionDelegate {
        func urlSession(_: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard let trust = challenge.protectionSpace.serverTrust else { return completionHandler(.performDefaultHandling, nil) }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
    }

    @available(macOS 15.0, *)
    @Test func secureDownloadsAreNotRedirectedToPlainHTTP() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let session = URLSession(configuration: .ephemeral, delegate: TrustingDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let file = LoopbackHTTPServer.Response(headers: ["Content-Type": "text/plain"], body: script)
        let plain = try LoopbackHTTPServer { _ in file }
        let secure = try LoopbackHTTPServer(identity: LoopbackHTTPServer.makeIdentity()) { _ in file }
        secure.setHandler { path in
            switch path {
            case "/to-http.sh": .init(status: 302, headers: ["Location": plain.baseURL.appendingPathComponent("a.sh").absoluteString])
            case "/to-https.sh": .init(status: 302, headers: ["Location": "/a.sh"])
            default: file
            }
        }
        func download(_ url: URL) async -> Result<URL, PluginManager.ImportPluginError> {
            await withCheckedContinuation { continuation in
                downloadPluginFile(from: url, session: session, temporaryDirectory: temporary) { continuation.resume(returning: $0) }
            }
        }

        let downgraded = await download(secure.baseURL.appendingPathComponent("to-http.sh"))
        #expect(throws: PluginManager.ImportPluginError.badResponse) { _ = try downgraded.get() }
        #expect(plain.requestedPaths.isEmpty)
        let secured = try await download(secure.baseURL.appendingPathComponent("to-https.sh")).get()
        #expect(try Data(contentsOf: secured) == script)
        plain.setHandler { $0 == "/start.sh" ? .init(status: 302, headers: ["Location": "/a.sh"]) : file }
        let unsecured = try await download(plain.baseURL.appendingPathComponent("start.sh")).get()
        #expect(try Data(contentsOf: unsecured) == script)
    }
}

@Suite(.serialized)
@MainActor
struct PluginRepositoryTests {
    private let categories = Data(#"{"version":"1","lastUpdated":"x","categories":[{"path":"p","text":"Dev Tools","lastUpdated":"x"}]}"#.utf8)
    private func plugins(title: String = "Weather Report", path: String = "Dev/weather.1h.sh", aboutURL: String = "") -> Data {
        Data(#"{"version":"1","lastUpdated":"x","plugins":[{"path":"\#(path)","filename":"f","dir":"d","docsPlugin":"","docsCategory":"","title":"\#(title)","version":"1","desc":"Shows the forecast","imageURL":"","authors":[{"name":"Ada Example","primary":true}],"aboutURL":"\#(aboutURL)"}]}"#.utf8)
    }

    private func plugin(title: String = "Weather Report", path: String = "Dev/weather.1h.sh", aboutURL: String = "") throws -> RepositoryPlugin.Plugin {
        try #require(JSONDecoder().decode(RepositoryPlugin.self, from: plugins(title: title, path: path, aboutURL: aboutURL)).plugins.first)
    }

    private func value<T: Decodable>(_ type: T.Type, from request: URLRequest, agent: Agent) async throws -> T {
        var subscription: AnyCancellable?
        defer { subscription?.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            subscription = agent.run(request).sink(receiveCompletion: {
                if case let .failure(error) = $0 { continuation.resume(throwing: error) }
            }, receiveValue: { (response: Agent.Response<T>) in continuation.resume(returning: response.value) })
        }
    }

    private func makeCache() -> URLCache { URLCache(memoryCapacity: 10_000_000, diskCapacity: 0) }

    @Test func cachedDataExpiresAfterADay() async throws {
        let server = try LoopbackHTTPServer { _ in .init(body: Data(#"["one"]"#.utf8)) }
        let request = URLRequest(url: server.baseURL.appendingPathComponent("a.json"), cachePolicy: .returnCacheDataElseLoad)
        var date = Date()
        let agent = Agent(cache: makeCache(), now: { date })

        #expect(try await value([String].self, from: request, agent: agent) == ["one"])
        server.setHandler { _ in .init(body: Data(#"["two"]"#.utf8)) }
        #expect(try await value([String].self, from: request, agent: agent) == ["one"])
        date += Agent.cacheLifetime + 1
        #expect(try await value([String].self, from: request, agent: agent) == ["two"])
        #expect(server.requestedPaths.count == 2)
    }

    @Test func expiredDataIsUsedWhenTheNetworkFails() async throws {
        var server: LoopbackHTTPServer? = try LoopbackHTTPServer { _ in .init(body: Data(#"["old"]"#.utf8)) }
        let url = try #require(server?.baseURL.appendingPathComponent("a.json"))
        let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad)
        var date = Date()
        let agent = Agent(cache: makeCache(), now: { date })
        _ = try await value([String].self, from: request, agent: agent)
        date += Agent.cacheLifetime * 30

        server?.setHandler { _ in .init(status: 503) }
        #expect(try await value([String].self, from: request, agent: agent) == ["old"])
        server = nil // refuses connections
        #expect(try await value([String].self, from: request, agent: agent) == ["old"])
        await #expect(throws: (any Error).self) { _ = try await value([Int].self, from: request, agent: agent) }
        let reload = URLRequest(url: url, cachePolicy: .reloadIgnoringCacheData)
        await #expect(throws: (any Error).self) { _ = try await value([String].self, from: reload, agent: agent) }
    }

    @Test func undecodableCacheFallsBackToTheNetwork() async throws {
        let server = try LoopbackHTTPServer { _ in .init(body: Data(#"["text"]"#.utf8)) }
        let request = URLRequest(url: server.baseURL.appendingPathComponent("a.json"), cachePolicy: .returnCacheDataElseLoad)
        let agent = Agent(cache: makeCache())
        _ = try await value([String].self, from: request, agent: agent)
        server.setHandler { _ in .init(body: Data("[1]".utf8)) }
        #expect(try await value([Int].self, from: request, agent: agent) == [1])
    }

    @Test func errorResponsesFailAndAreNotCached() async throws {
        let server = try LoopbackHTTPServer { _ in .init(status: 503, body: Data(#"["bad"]"#.utf8)) }
        let request = URLRequest(url: server.baseURL.appendingPathComponent("a.json"), cachePolicy: .returnCacheDataElseLoad)
        let agent = Agent(cache: makeCache())
        await #expect(throws: Agent.ResponseError.self) { _ = try await value([String].self, from: request, agent: agent) }
        server.setHandler { _ in .init(body: Data(#"["good"]"#.utf8)) }
        #expect(try await value([String].self, from: request, agent: agent) == ["good"])
    }

    @Test func repositoryReportsFailureAndRecovers() async throws {
        let server = try LoopbackHTTPServer { _ in .init(status: 500) }
        let originalAgent = PluginRepositoryAPI.agent
        UserDefaults.standard.set(server.baseURL.absoluteString, forKey: PreferencesStore.PreferencesKeys.PluginRepositoryURL.rawValue)
        PluginRepositoryAPI.agent = Agent(cache: makeCache())
        defer {
            UserDefaults.standard.removeObject(forKey: PreferencesStore.PreferencesKeys.PluginRepositoryURL.rawValue)
            PluginRepositoryAPI.agent = originalAgent
        }

        let repository = PluginRepository()
        try await waitForPluginCondition { repository.loadFailed }
        #expect(repository.categories.isEmpty)

        let categories = categories
        server.setHandler { $0.contains("categories") ? .init(body: categories) : .init(status: 500) }
        repository.refreshIfNeeded()
        #expect(!repository.loadFailed)
        try await waitForPluginCondition { repository.failedCategories == ["Dev Tools"] }
        #expect(repository.categories == ["Dev Tools"])

        let plugins = plugins()
        server.setHandler { _ in .init(body: plugins) }
        repository.refreshIfNeeded()
        try await waitForPluginCondition { repository.plugins["Dev Tools"]?.count == 1 }
        #expect(repository.failedCategories.isEmpty)
        #expect(server.requestedPaths.last == "/Dev%20Tools/plugins.json")
        #expect(repository.searchPlugins(with: "weath").count == 1)
    }

    @Test(arguments: [("weath", true), ("REPORT forecast", true), ("ada", true), ("weather missing", false)])
    func searchMatchesPartsOfEveryTerm(query: String, matches: Bool) throws {
        #expect(try plugin().matches(query) == matches)
    }

    @Test func sourceURLEncodesThePath() throws {
        #expect(try plugin(path: "Dev/my plugin#1.1h.sh").sourceFileURL?.absoluteString ==
            "https://raw.githubusercontent.com/matryer/xbar-plugins/master/Dev/my%20plugin%231.1h.sh")
    }

    @Test(arguments: [("https://example.com/about", true), ("http://example.com", true), ("file:///System/Applications/Calculator.app", false),
                      ("swiftbar://refreshallplugins", false), ("", false)])
    func aboutLinksAreWebPagesOnly(link: String, allowed: Bool) throws {
        #expect(try (plugin(aboutURL: link).webAboutURL != nil) == allowed)
    }

    @Test func imageLoaderIgnoresErrorResponses() async throws {
        let server = try LoopbackHTTPServer { _ in .init(status: 404, body: Data("missing".utf8)) }
        let url = server.baseURL.appendingPathComponent("image.png")
        let cache = makeCache()
        // An error response stored by another client of the shared cache.
        let stored = try #require(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil))
        cache.storeCachedResponse(CachedURLResponse(response: stored, data: Data("missing".utf8)), for: URLRequest(url: url))

        let failed = ImageLoader(url: url, cache: cache)
        try await waitForPluginCondition { server.requestedPaths.count == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(failed.imageData == nil)

        server.setHandler { _ in .init(body: Data("image".utf8)) }
        let loaded = ImageLoader(url: url, cache: cache)
        try await waitForPluginCondition { loaded.imageData == Data("image".utf8) }
    }
}
