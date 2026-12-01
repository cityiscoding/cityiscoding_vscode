import Foundation
import Network

/// Serves the two small files of an unattended Debian install (preseed and late script) while it runs. It listens on
/// the loopback interface only; the VM reaches it as 10.0.2.2.
final class PreseedServer {
    private let queue = DispatchQueue(label: "3012.preseed")
    private var listener: NWListener?
    private var stored: [String: String] = [:]

    /// Path ("/preseed.cfg") → content.
    var files: [String: String] {
        get { queue.sync { stored } }
        set { queue.sync { stored = newValue } }
    }

    /// Starts listening on a free port and returns it.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    once.done = true
                    continuation.resume(throwing: error)
                case .cancelled:
                    once.done = true
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Set on `queue` only: the continuation is resumed a single time.
    private final class Once {
        var done = false
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }
            // "GET /preseed.cfg HTTP/1.1"; this handler already runs on `queue`.
            let parts = request.split(separator: " ", maxSplits: 2)
            let body = parts.count > 1 ? self.stored[String(parts[1])] : nil
            let payload = Data((body ?? "not found\n").utf8)
            var response = Data(("HTTP/1.0 " + (body == nil ? "404 Not Found" : "200 OK")
                + "\r\nContent-Type: text/plain\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n").utf8)
            response.append(payload)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
