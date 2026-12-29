import Foundation
import Testing
import Network
import Security

/// HTTP server on the loopback interface, for tests of real downloads.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
    }

    private let listener: NWListener
    private let scheme: String
    private let queue = DispatchQueue(label: "LoopbackHTTPServer")
    private var handler: (String) -> Response
    private var paths: [String] = []

    /// Paths requested so far, as sent on the wire.
    var requestedPaths: [String] { queue.sync { paths } }
    var baseURL: URL { URL(string: "\(scheme)://127.0.0.1:\(listener.port!.rawValue)/")! }

    /// Serves https when given an identity.
    init(identity: SecIdentity? = nil, handler: @escaping (String) -> Response) throws {
        self.handler = handler
        scheme = identity == nil ? "http" : "https"
        let parameters: NWParameters
        if let identity {
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, try #require(sec_identity_create(identity)))
            parameters = NWParameters(tls: options)
        } else {
            parameters = .tcp
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(on: connection, request: Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success else { throw POSIXError(.ETIMEDOUT) }
    }

    deinit { listener.cancel() }

    /// A self-signed identity that never touches a keychain.
    @available(macOS 15.0, *)
    static func makeIdentity() throws -> SecIdentity {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func openssl(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            process.arguments = arguments
            process.currentDirectoryURL = directory
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try openssl("req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "certificate.pem", "-days", "2", "-subj", "/CN=127.0.0.1")
        try openssl("pkcs12", "-export", "-inkey", "key.pem", "-in", "certificate.pem", "-out", "identity.p12", "-passout", "pass:test")
        var items: CFArray?
        let options: [CFString: Any] = [kSecImportExportPassphrase: "test", kSecImportToMemoryOnly: true]
        let status = SecPKCS12Import(try Data(contentsOf: directory.appendingPathComponent("identity.p12")) as CFData, options as CFDictionary, &items)
        try #require(status == errSecSuccess)
        let item = try #require((items as? [[CFString: Any]])?.first?[kSecImportItemIdentity])
        return item as! SecIdentity
    }

    func setHandler(_ handler: @escaping (String) -> Response) {
        queue.sync { self.handler = handler }
    }

    private func receive(on connection: NWConnection, request: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { return connection.cancel() }
            let request = request + (data ?? Data())
            guard request.range(of: Data("\r\n\r\n".utf8)) != nil else {
                return isComplete ? connection.cancel() : self.receive(on: connection, request: request)
            }
            let path = String(decoding: request, as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? ""
            self.paths.append(path)
            let response = self.handler(path)
            var head = "HTTP/1.1 \(response.status) Test\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
            for (name, value) in response.headers { head += "\(name): \(value)\r\n" }
            connection.send(content: Data((head + "\r\n").utf8) + response.body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
