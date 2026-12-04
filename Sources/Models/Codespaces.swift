import Foundation

public struct GitHubCodespace: Identifiable, Equatable {
    public var id: String { name }
    public var name: String
    public var displayName: String
    public var repository: String
    public var branch: String
    public var state: String
    public var machine: String
    public var webURL: URL?
    public var lastUsed: Date?

    public var isRunning: Bool { state == "Available" }

    /// GitHub is moving it between states (starting, stopping, being built): the list follows it on its own.
    public var isSettling: Bool { Self.settlingStates.contains(state) }

    /// Stopped in a way a start request wakes up.
    public var canStart: Bool { ["Shutdown", "Archived", "Unknown", ""].contains(state) }

    public static let settlingStates: Set<String> = ["Starting", "ShuttingDown", "Provisioning", "Queued", "Created", "Awaiting",
                                                     "Rebuilding", "Exporting", "Updating", "Moved"]

    /// The REST API's states, in Vietnamese.
    public var stateLabel: String {
        switch state {
        case "Available": return "Đang chạy"
        case "Shutdown": return "Đã dừng"
        case "Starting": return "Đang bật"
        case "ShuttingDown": return "Đang dừng"
        case "Provisioning", "Queued", "Created", "Awaiting": return "Đang dựng máy"
        case "Rebuilding": return "Đang dựng lại"
        case "Updating", "Exporting", "Moved": return "Đang cập nhật"
        case "Archived": return "Đã lưu trữ"
        case "Failed": return "Lỗi"
        case "Unavailable": return "Không dùng được"
        case "Deleted": return "Đã xoá"
        default: return state.isEmpty ? "Không rõ" : state
        }
    }

    /// The `codespaces` list of the REST API.
    public static func list(from data: Data) -> [GitHubCodespace] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = object["codespaces"] as? [[String: Any]] else { return [] }
        return items.compactMap(parse)
    }

    public static func parse(_ item: [String: Any]) -> GitHubCodespace? {
        // The name goes into a shell command: anything unusual is refused.
        guard let name = item["name"] as? String, isSafeName(name) else { return nil }
        let repository = (item["repository"] as? [String: Any])?["full_name"] as? String ?? ""
        let git = item["git_status"] as? [String: Any]
        return GitHubCodespace(name: name, displayName: (item["display_name"] as? String) ?? name, repository: repository,
                               branch: git?["ref"] as? String ?? "", state: item["state"] as? String ?? "",
                               machine: (item["machine"] as? [String: Any])?["display_name"] as? String ?? "",
                               webURL: (item["web_url"] as? String).flatMap { URL(string: $0) },
                               lastUsed: (item["last_used_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    public static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 100 && !name.hasPrefix("-")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
    }

    /// `owner/repo` from what the user typed (also a github.com address).
    public static func slug(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://github.com/", "http://github.com/", "git@github.com:"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        if text.hasSuffix(".git") { text.removeLast(4) }
        if text.hasSuffix("/") { text.removeLast() }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts.allSatisfy({ isSafeName($0) && $0 != "." && $0 != ".." }) else { return nil }
        return parts.joined(separator: "/")
    }
}
