import Foundation

/// Several accounts for each official agent CLI. Every extra account has its own configuration folder in the VM
/// (or on the SSH host); switching only changes which folder the CLI is pointed at. The CLIs sign in themselves and
/// keep their own credentials there: the app never reads them.
public enum AgentAccountKind: String, CaseIterable, Codable, Identifiable {
    case claude, copilot, cursor, codex
    public var id: String { rawValue }
    /// Copilot CLI has no sign-out command.
    public var canSignOut: Bool { self != .copilot }
    public var title: String {
        switch self {
        case .claude: return "Claude"
        case .copilot: return "GitHub Copilot"
        case .cursor: return "Cursor"
        case .codex: return "ChatGPT (Codex)"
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
            // Only the terminal VM has several accounts (on its own disk, not on the shared /root).
            return "export A3012_CLAUDE_DIR=\(folder(kind, id)) CLAUDE_CONFIG_DIR=\(folder(kind, id)); mkdir -p \"$A3012_CLAUDE_DIR\"; chmod 700 \"$A3012_CLAUDE_DIR\"\n"
        case .copilot:
            return "export COPILOT_HOME=\(folder(kind, id)); mkdir -p \"$COPILOT_HOME\"; chmod 700 \"$COPILOT_HOME\"\n"
        case .cursor:
            return "export A3012_AGENT_HOME=\(folder(kind, id)) HOME=\(folder(kind, id)); mkdir -p \"$HOME\"; chmod 700 \"$HOME\"; D=\"$HOME/.3012-cursor\"; mkdir -p \"$D\"\n"
        case .codex:
            return "export CODEX_HOME=\(folder(kind, id)); mkdir -p \"$CODEX_HOME\"; chmod 700 \"$CODEX_HOME\"\n"
        }
    }

    public static func exports(_ kind: AgentAccountKind) -> String { exports(kind, id: activeID(kind)) }

    public static let activeFolder = "/var/lib/cityiscoding-home/accounts"

    /// Records the active accounts in the VM so that commands typed in a terminal use them too.
    public static func publishScript(_ ids: [AgentAccountKind: String]) -> String {
        var lines = ["mkdir -p \(activeFolder)"]
        for kind in AgentAccountKind.allCases {
            let id = ids[kind] ?? ""
            let file = "\(activeFolder)/\(kind.rawValue).active"
            lines.append(isValid(id) ? "printf %s \(id) > \(file)" : "rm -f \(file)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Part of the VM's shell profile: variables of a previous choice are dropped first (a tmux server keeps them),
    /// then the ones of the recorded active accounts are set. `base` is the accounts folder.
    public static func profileScript(base: String = activeFolder) -> String {
        """
        case "${CLAUDE_CONFIG_DIR:-}" in \(base)/*) unset CLAUDE_CONFIG_DIR A3012_CLAUDE_DIR ;; esac
        case "${COPILOT_HOME:-}" in \(base)/*) unset COPILOT_HOME ;; esac
        case "${A3012_AGENT_HOME:-}" in \(base)/*) unset A3012_AGENT_HOME ;; esac
        case "${CODEX_HOME:-}" in \(base)/*) unset CODEX_HOME ;; esac
        for a3012_kind in claude copilot cursor codex; do
          a3012_id=$(cat "\(base)/$a3012_kind.active" 2>/dev/null)
          case "$a3012_id" in ''|*[!0-9a-f]*) continue ;; esac
          a3012_dir="\(base)/$a3012_kind-$a3012_id"
          case $a3012_kind in
            claude) export A3012_CLAUDE_DIR="$a3012_dir" CLAUDE_CONFIG_DIR="$a3012_dir" ;;
            copilot) export COPILOT_HOME="$a3012_dir" ;;
            cursor) export A3012_AGENT_HOME="$a3012_dir" ;;
            codex) export CODEX_HOME="$a3012_dir" ;;
          esac
        done
        unset a3012_kind a3012_id a3012_dir
        """
    }

    /// Removes an extra account's folder (never the default one).
    public static func removal(_ kind: AgentAccountKind, id: String) -> String {
        guard isValid(id) else { return "true" }
        return "rm -rf \(folder(kind, id)) \"$HOME/.claude-accounts/\(id)\""
    }
}
