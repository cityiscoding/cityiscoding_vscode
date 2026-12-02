import Foundation

@main struct QMPRegression {
    @MainActor static func main() async throws {
        var client: QMPClient!
        var reject = false
        var respond = true
        client = QMPClient { bytes in
            let request = try! JSONSerialization.jsonObject(with: Data(bytes)) as! [String: Any]
            guard respond else { return }
            let id = request["id"] as! String
            let value: [String: Any] = reject
                ? ["id": id, "error": ["desc": "échec thử nghiệm"]]
                : ["id": id, "return": ["running": true]]
            let data = Array(try! JSONSerialization.data(withJSONObject: value)) + [13, 10]
            for byte in data { client.receive([byte]) }
        }
        client.receive(Array("{\"QMP\":{\"version\":{}}}\r\n{\"event\":\"RESET\"}\r\n".utf8))
        try await client.waitForGreeting(timeout: 0.1)
        let reply = try await client.request("query-status")
        precondition((reply["return"] as? [String: Any])?["running"] as? Bool == true)
        reject = true
        do { try await client.request("eject"); preconditionFailure("error reply accepted") }
        catch { precondition(error.localizedDescription.contains("échec")) }
        respond = false
        do { try await client.request("timeout", timeout: 0.01); preconditionFailure("timeout accepted") }
        catch { precondition(error.localizedDescription.contains("timeout")) }
        let cancelled = Task { try await client.request("cancel", timeout: 10) }
        await Task.yield()
        cancelled.cancel()
        do { _ = try await cancelled.value; preconditionFailure("cancel accepted") } catch is CancellationError {} catch { preconditionFailure("wrong cancellation: \(error)") }
        let disconnected = Task { try await client.request("closed", timeout: 10) }
        await Task.yield()
        client.close()
        do { _ = try await disconnected.value; preconditionFailure("close accepted") } catch {}
        let malformed = QMPClient { _ in }
        var failed = false
        malformed.onFailure = { _ in failed = true }
        malformed.receive(Array("not-json\n".utf8))
        precondition(failed)
        print("QMP regression: greeting, fragmented UTF-8, replies, error, timeout, cancel, close and malformed JSON passed")
    }
}
