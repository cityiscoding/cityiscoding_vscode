import Foundation

/// Several accounts for each official agent CLI. Every extra account has its own configuration folder in the VM
/// (or on the SSH host); switching only changes which folder the CLI is pointed at. The CLIs sign in themselves and
/// keep their own credentials there: the app never reads them.
public enum AgentAccountKind: String, CaseIterable, Codable, Identifiable {
    case claude, copilot, cursor
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .claude: return "Claude"
        case .copilot: return "GitHub Copilot"
        case .cursor: return "Cursor"
        }
    }
}

public struct AgentAccount: Codable, Identifiable, Equatable {
    /// Empty for the account that was there before (the CLI's usual folder).
    public var id: String
    public var kind: AgentAccountKind
    public var label: String
    /// What the CLI itself says about the sign-in (user name, plan, e-mail).
    public var info: String

    public init(id: String, kind: AgentAccountKind, label: String, info: String = "") {
        self.id = id
        self.kind = kind
        self.label = label
        self.info = info
    }

    public var isDefault: Bool { id.isEmpty }
}

public enum AgentAccountStorage {
    static func activeKey(_ kind: AgentAccountKind) -> String { "3012.accounts.active." + kind.rawValue }

    /// Only short hex ids ever reach a shell script or `rm`.
    public static func isValid(_ id: String) -> Bool {
        (6...16).contains(id.count) && id.allSatisfy { "0123456789abcdef".contains($0) }
    }

    public static func newID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
    }

    public static func activeID(_ kind: AgentAccountKind, defaults: UserDefaults = .standard) -> String {
        let id = defaults.string(forKey: activeKey(kind)) ?? ""
        return isValid(id) ? id : ""
    }

    public static func setActive(_ id: String, _ kind: AgentAccountKind, defaults: UserDefaults = .standard) {
        defaults.set(isValid(id) ? id : "", forKey: activeKey(kind))
    }

    public static func folder(_ kind: AgentAccountKind, _ id: String) -> String {
        "/var/lib/cityiscoding-home/accounts/\(kind.rawValue)-\(id)"
    }

    /// Shell lines that point the CLI at the account's folder; nothing for the default account.
    public static func exports(_ kind: AgentAccountKind, id: String) -> String {
        guard isValid(id) else { return "" }
        switch kind {
        case .claude:
            // The VM keeps it on its own disk; an SSH host keeps it under the user's home.
            return "if [ -f /etc/alpine-release ]; then A3012_CLAUDE_DIR=\(folder(kind, id)); else A3012_CLAUDE_DIR=\"$HOME/.claude-accounts/\(id)\"; fi\n"
                + "export A3012_CLAUDE_DIR CLAUDE_CONFIG_DIR=\"$A3012_CLAUDE_DIR\"; mkdir -p \"$A3012_CLAUDE_DIR\"; chmod 700 \"$A3012_CLAUDE_DIR\"\n"
        case .copilot:
            return "export COPILOT_HOME=\(folder(kind, id)); mkdir -p \"$COPILOT_HOME\"; chmod 700 \"$COPILOT_HOME\"\n"
        case .cursor:
            return "export A3012_AGENT_HOME=\(folder(kind, id)) HOME=\(folder(kind, id)); mkdir -p \"$HOME\"; chmod 700 \"$HOME\"; D=\"$HOME/.3012-cursor\"; mkdir -p \"$D\"\n"
        }
    }

    public static func exports(_ kind: AgentAccountKind) -> String { exports(kind, id: activeID(kind)) }

    /// Removes an extra account's folder (never the default one).
    public static func removal(_ kind: AgentAccountKind, id: String) -> String {
        guard isValid(id) else { return "true" }
        return "rm -rf \(folder(kind, id)) \"$HOME/.claude-accounts/\(id)\""
    }
}
