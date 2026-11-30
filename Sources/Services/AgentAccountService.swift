import Foundation

/// The list of agent accounts and the switch between them (see `AgentAccountStorage`).
@MainActor
public final class AgentAccountService: ObservableObject {
    public static let shared = AgentAccountService()

    @Published private var extra: [AgentAccount] = []
    @Published private var infos: [String: String] = [:]
    @Published public private(set) var active: [AgentAccountKind: String] = [:]
    @Published public private(set) var switching = ""
    @Published public var message = ""

    private static let listKey = "3012.accounts.list"
    private static let infoKey = "3012.accounts.info"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.listKey),
           let decoded = try? JSONDecoder().decode([AgentAccount].self, from: data) {
            extra = decoded.filter { AgentAccountStorage.isValid($0.id) }
        }
        infos = (UserDefaults.standard.dictionary(forKey: Self.infoKey) as? [String: String]) ?? [:]
        for kind in AgentAccountKind.allCases { active[kind] = AgentAccountStorage.activeID(kind) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(extra) { UserDefaults.standard.set(data, forKey: Self.listKey) }
        UserDefaults.standard.set(infos, forKey: Self.infoKey)
    }

    public func accounts(_ kind: AgentAccountKind) -> [AgentAccount] {
        let main = AgentAccount(id: "", kind: kind, label: "Tài khoản chính")
        return ([main] + extra.filter { $0.kind == kind }).map { account in
            var account = account
            account.info = infos[key(kind, account.id)] ?? ""
            return account
        }
    }

    public func current(_ kind: AgentAccountKind) -> AgentAccount {
        accounts(kind).first { $0.id == (active[kind] ?? "") } ?? accounts(kind)[0]
    }

    private func key(_ kind: AgentAccountKind, _ id: String) -> String { kind.rawValue + ":" + id }

    /// What the CLI reported for the active account (user name, plan, e-mail).
    public func note(_ kind: AgentAccountKind, info: String) {
        let key = key(kind, active[kind] ?? "")
        guard infos[key] != info else { return }
        infos[key] = info
        save()
    }

    private var agentBusy: Bool { AIAgentService.current?.isThinking == true || ClaudeCodeSSHService.vm.isRunning }

    public func select(_ account: AgentAccount) async {
        guard active[account.kind] != account.id else { return }
        guard !agentBusy, switching.isEmpty else {
            message = "Agent đang chạy: dừng hoặc đợi xong rồi đổi tài khoản."
            return
        }
        switching = account.label
        defer { switching = "" }
        AgentAccountStorage.setActive(account.id, account.kind)
        active[account.kind] = account.id
        message = "Đang dùng \(account.kind.title): \(account.label)."
        await publishToVM()
        await refresh(account.kind)
    }

    /// So that `claude`, `copilot` and `cursor-agent` typed in a new terminal use the same accounts.
    public func publishToVM() async {
        guard VMGuestSSH.shared.isConnected else { return }
        _ = await VMGuestSSH.shared.run(AgentAccountStorage.publishScript(active), timeout: 30)
    }

    private func refresh(_ kind: AgentAccountKind) async {
        switch kind {
        case .claude:
            await ClaudeCodeSSHService.vm.switchedAccount(ssh: VMGuestSSH.shared)
            note(kind, info: ClaudeCodeSSHService.vm.accountLabel)
        case .copilot:
            await CopilotCLIService.shared.switchedAccount()
        case .cursor:
            await CursorCLIService.shared.switchedAccount()
        }
    }

    public func add(_ kind: AgentAccountKind, label: String) async {
        guard !agentBusy else {
            message = "Agent đang chạy: đợi xong rồi thêm tài khoản."
            return
        }
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let account = AgentAccount(id: AgentAccountStorage.newID(), kind: kind,
                                   label: name.isEmpty ? "\(kind.title) \(accounts(kind).count + 1)" : name)
        extra.append(account)
        save()
        await select(account)
    }

    /// Signs in the active account with the CLI's own flow.
    public func signIn(_ kind: AgentAccountKind) async {
        switch kind {
        case .claude:
            await ClaudeCodeSSHService.vm.beginLogin(ssh: VMGuestSSH.shared)
        case .copilot:
            await CopilotCLIService.shared.beginLogin()
        case .cursor:
            await CursorCLIService.shared.beginLogin()
        }
    }

    public func rename(_ account: AgentAccount, to label: String) {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = extra.firstIndex(where: { $0.id == account.id && $0.kind == account.kind }) else { return }
        extra[index].label = name
        save()
    }

    public func delete(_ account: AgentAccount) async {
        guard !account.isDefault, !agentBusy else { return }
        if active[account.kind] == account.id { await select(accounts(account.kind)[0]) }
        extra.removeAll { $0.id == account.id && $0.kind == account.kind }
        infos[key(account.kind, account.id)] = nil
        save()
        if VMGuestSSH.shared.isConnected {
            _ = await VMGuestSSH.shared.run(AgentAccountStorage.removal(account.kind, id: account.id), timeout: 60)
        }
        message = "Đã xoá tài khoản “\(account.label)”."
    }
}
