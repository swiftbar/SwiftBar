import Combine
import Foundation
import os

struct Agent {
    static let cacheLifetime: TimeInterval = 24 * 60 * 60
    /// Added to cached responses, because servers date a response by its creation.
    private static let cachedAtHeader = "X-SwiftBar-Cached-At"

    enum ResponseError: Error {
        case badStatus(Int)
    }

    /// Has no cache of its own, so only checked responses are stored.
    static let uncachedSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    var session = Agent.uncachedSession
    var cache = URLCache.shared
    var now: () -> Date = Date.init

    struct Response<T> {
        let value: T
        let response: URLResponse
    }

    func run<T: Decodable>(_ request: URLRequest, _ decoder: JSONDecoder = JSONDecoder()) -> AnyPublisher<Response<T>, Error> {
        // Also the fallback for a failed request, however old it is.
        let cachedResponse = request.cachePolicy == .reloadIgnoringCacheData ? nil : cache.cachedResponse(for: request)
        let cachedValue = cachedResponse.flatMap { cachedResponse in
            (try? decoder.decode(T.self, from: cachedResponse.data)).map { Response(value: $0, response: cachedResponse.response) }
        }
        if let cachedValue, isFresh(cachedValue.response) {
            return Just(cachedValue)
                .setFailureType(to: Error.self)
                .receive(on: DispatchQueue.main)
                .eraseToAnyPublisher()
        }

        return session
            .dataTaskPublisher(for: request)
            .tryMap { result -> Response<T> in
                if let response = result.response as? HTTPURLResponse, !(200 ..< 300).contains(response.statusCode) {
                    throw ResponseError.badStatus(response.statusCode)
                }
                let value = try decoder.decode(T.self, from: result.data)
                let cachedData = CachedURLResponse(response: stamped(result.response), data: result.data)
                cache.storeCachedResponse(cachedData, for: request)
                return Response(value: value, response: result.response)
            }
            .tryCatch { error -> Just<Response<T>> in
                guard let cachedValue else { throw error }
                os_log("Using expired plugin repository data: %{public}@", log: Log.repository, type: .error, String(describing: error))
                return Just(cachedValue)
            }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func isFresh(_ response: URLResponse) -> Bool {
        guard let stamp = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: Self.cachedAtHeader),
              let cachedAt = TimeInterval(stamp)
        else { return false }
        return (0 ..< Self.cacheLifetime).contains(now().timeIntervalSince1970 - cachedAt)
    }

    private func stamped(_ response: URLResponse) -> URLResponse {
        guard let response = response as? HTTPURLResponse, let url = response.url else { return response }
        var headers = response.allHeaderFields as? [String: String] ?? [:]
        headers[Self.cachedAtHeader] = String(now().timeIntervalSince1970)
        return HTTPURLResponse(url: url, statusCode: response.statusCode, httpVersion: nil, headerFields: headers) ?? response
    }
}

enum PluginRepositoryAPI {
    static var agent = Agent()
    static func base() -> URL {
        PreferencesStore.shared.pluginRepositoryURL
    }
}

extension PluginRepositoryAPI {
    static func categories(ignoreCache: Bool = false) -> AnyPublisher<RepositoryCategory, Error> {
        run(URLRequest(url: base().appendingPathComponent("categories.json"),
                       cachePolicy: ignoreCache ? .reloadIgnoringCacheData : .returnCacheDataElseLoad))
    }

    static func plugins(category: String, ignoreCache: Bool = false) -> AnyPublisher<RepositoryPlugin, Error> {
        run(URLRequest(url: base().appendingPathComponent("\(category)/plugins.json"),
                       cachePolicy: ignoreCache ? .reloadIgnoringCacheData : .returnCacheDataElseLoad))
    }

    static func run<T: Decodable>(_ request: URLRequest) -> AnyPublisher<T, Error> {
        agent.run(request)
            .map(\.value)
            .eraseToAnyPublisher()
    }
}
