import Foundation
import Network

/// HTTP server on the loopback interface, for tests of real downloads.
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Response {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackHTTPServer")
    private var handler: (String) -> Response
    private var paths: [String] = []

    /// Paths requested so far, as sent on the wire.
    var requestedPaths: [String] { queue.sync { paths } }
    var baseURL: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/")! }

    init(handler: @escaping (String) -> Response) throws {
        self.handler = handler
        let parameters = NWParameters.tcp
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
