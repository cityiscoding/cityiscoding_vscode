import Foundation

/// One QMP connection. Owns framing and command waiters, never the emulator's lifetime.
@MainActor
final class QMPClient {
    enum Failure: LocalizedError {
        case disconnected, timeout(String), protocolError(String), rejected(String, String)
        var errorDescription: String? {
            switch self {
            case .disconnected: return "Kênh điều khiển QEMU đã đóng."
            case .timeout(let command): return "QEMU không phản hồi lệnh \(command) đúng hạn."
            case .protocolError(let reason): return "QMP không hợp lệ: \(reason)"
            case .rejected(let command, let reason): return "QEMU từ chối \(command): \(reason)"
            }
        }
    }

    private struct Pending {
        let command: String
        let continuation: CheckedContinuation<[String: Any], Error>
        let timer: Task<Void, Never>
    }
    private let send: ([UInt8]) -> Void
    private var pending: [String: Pending] = [:]
    private var buffer = Data()
    private var closed = false
    private(set) var greeted = false
    var onEvent: ((String, [String: Any]) -> Void)?
    var onFailure: ((String) -> Void)?

    init(send: @escaping ([UInt8]) -> Void) { self.send = send }

    func receive(_ bytes: [UInt8]) {
        guard !closed else { return }
        buffer.append(contentsOf: bytes)
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer.subdata(in: buffer.startIndex..<end)
            buffer.removeSubrange(buffer.startIndex...end)
            guard line.count <= 1024 * 1024 else { failProtocol("thông điệp quá lớn"); return }
            if line.allSatisfy({ $0 == 13 || $0 == 32 }) { continue }
            guard let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                failProtocol("JSON lỗi"); return
            }
            if reply["QMP"] != nil { greeted = true; continue }
            if let event = reply["event"] as? String {
                onEvent?(event, reply["data"] as? [String: Any] ?? [:]); continue
            }
            guard let id = reply["id"] as? String, let waiter = pending.removeValue(forKey: id) else { continue }
            waiter.timer.cancel()
            if let error = reply["error"] as? [String: Any] {
                waiter.continuation.resume(throwing: Failure.rejected(waiter.command, error["desc"] as? String ?? "unknown"))
            } else if reply["return"] != nil {
                waiter.continuation.resume(returning: reply)
            } else {
                waiter.continuation.resume(throwing: Failure.protocolError("thiếu return/error"))
            }
        }
        if buffer.count > 1024 * 1024 { failProtocol("dòng quá lớn") }
    }

    func waitForGreeting(timeout: TimeInterval = 15) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !greeted {
            try Task.checkCancellation()
            guard !closed else { throw Failure.disconnected }
            guard Date() < deadline else { throw Failure.timeout("greeting") }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @discardableResult
    func request(_ command: String, arguments: [String: Any] = [:], timeout: TimeInterval = 15) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard !closed else { throw Failure.disconnected }
        let id = UUID().uuidString
        let payload: [String: Any] = ["execute": command, "arguments": arguments, "id": id]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, !closed else {
                    continuation.resume(throwing: Task.isCancelled ? CancellationError() : Failure.disconnected); return
                }
                let timer = Task { @MainActor [weak self] in
                    do { try await Task.sleep(nanoseconds: UInt64(max(0.001, timeout) * 1_000_000_000)) }
                    catch { return }
                    self?.complete(id, error: Failure.timeout(command))
                }
                pending[id] = Pending(command: command, continuation: continuation, timer: timer)
                send(Array(data) + [10])
            }
        }, onCancel: {
            Task { @MainActor [weak self] in self?.complete(id, error: CancellationError()) }
        })
    }

    func close() {
        guard !closed else { return }
        closed = true
        buffer.removeAll()
        let waiters = pending
        pending.removeAll()
        for waiter in waiters.values {
            waiter.timer.cancel()
            waiter.continuation.resume(throwing: Failure.disconnected)
        }
    }

    private func complete(_ id: String, error: Error) {
        guard let waiter = pending.removeValue(forKey: id) else { return }
        waiter.timer.cancel()
        waiter.continuation.resume(throwing: error)
    }

    private func failProtocol(_ message: String) {
        onFailure?(Failure.protocolError(message).localizedDescription)
        close()
    }
}
