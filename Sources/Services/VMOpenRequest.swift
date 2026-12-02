import Foundation

/// A request survives process termination; it is removed only after startup accepts it.
struct VMOpenRequest: Codable, Equatable {
    enum Action: String, Codable { case terminal, install, desktop }
    let target: UUID
    let action: Action
    private static let key = "pendingVMOpenRequest"

    @discardableResult func save() -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        UserDefaults.standard.set(data, forKey: Self.key)
        return UserDefaults.standard.synchronize()
    }
    static func load() -> VMOpenRequest? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(VMOpenRequest.self, from: data)
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

extension Notification.Name {
    static let vmTerminalReady = Notification.Name("cityiscoding.vmTerminalReady")
}
