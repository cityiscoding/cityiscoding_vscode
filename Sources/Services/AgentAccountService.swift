import Foundation

/// The list of agent accounts and the switch between them (see `AgentAccountStorage`).
@MainActor
public final class AgentAccountService: ObservableObject {
    public static let shared = AgentAccountService()

    @Published private var extra: [AgentAccount] = []
    @Published private var infos: [String: String] = [:]
    @Published public private(set) var active: [AgentAccountKind: String] = [:]
    @Published public private(set) var switching = ""
    /// kind + account id of the switch in progress.
    @Published public private(set) var switchingID = ""
    @Published public var message = ""
    /// Whose section `message` belongs to.
    @Published public private(set) var messageKind: AgentAccountKind?
    @Published private var mainLabels: [String: String] = [:]

    private static let listKey = "3012.accounts.list"
    private static let infoKey = "3012.accounts.info"
    private static let mainLabelKey = "3012.accounts.mainLabels"

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.listKey),
           let decoded = try? JSONDecoder().decode([AgentAccount].self, from: data) {
            extra = decoded.filter { AgentAccountStorage.isValid($0.id) }
        }
        infos = (UserDefaults.standard.dictionary(forKey: Self.infoKey) as? [String: String]) ?? [:]
        mainLabels = (UserDefaults.standard.dictionary(forKey: Self.mainLabelKey) as? [String: String]) ?? [:]
        for kind in AgentAccountKind.allCases { active[kind] = AgentAccountStorage.activeID(kind) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(extra) { UserDefaults.standard.set(data, forKey: Self.listKey) }
        UserDefaults.standard.set(infos, forKey: Self.infoKey)
        UserDefaults.standard.set(mainLabels, forKey: Self.mainLabelKey)
    }

    public func accounts(_ kind: AgentAccountKind) -> [AgentAccount] {
        let main = AgentAccount(id: "", kind: kind, label: mainLabels[kind.rawValue] ?? "Tài khoản chính")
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
        messageKind = account.kind
        guard !agentBusy, switching.isEmpty else {
            message = agentBusy ? "Agent đang chạy: dừng hoặc đợi xong rồi đổi tài khoản." : "Đang chuyển tài khoản khác, đợi một chút."
            return
        }
        switching = account.label
        switchingID = account.kind.rawValue + account.id
        defer {
            switching = ""
            switchingID = ""
        }
        AgentAccountStorage.setActive(account.id, account.kind)
        active[account.kind] = account.id
        message = "Đang dùng \(account.kind.title): \(account.label)."
        await publishToVM()
        await refresh(account.kind)
    }

    /// So that `claude`, `copilot`, `cursor-agent` and `codex` typed in a new terminal use the same accounts.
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
        case .codex:
            await CodexCLIService.shared.switchedAccount()
        }
    }

    public func add(_ kind: AgentAccountKind, label: String) async {
        messageKind = kind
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
        case .codex:
            await CodexCLIService.shared.beginLogin()
        }
    }

    public func rename(_ account: AgentAccount, to label: String) {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        if account.isDefault {
            mainLabels[account.kind.rawValue] = name
        } else {
            guard let index = extra.firstIndex(where: { $0.id == account.id && $0.kind == account.kind }) else { return }
            extra[index].label = name
        }
        save()
    }

    /// Signs the account out with the CLI's own command (it becomes the active one first).
    public func signOut(_ account: AgentAccount) async {
        guard account.kind.canSignOut, !agentBusy else { return }
        await select(account)
        guard (active[account.kind] ?? "") == account.id else { return }
        messageKind = account.kind
        switch account.kind {
        case .claude:
            await ClaudeCodeSSHService.vm.logout(ssh: VMGuestSSH.shared)
        case .cursor:
            await CursorCLIService.shared.logout()
        case .codex:
            await CodexCLIService.shared.logout()
        case .copilot:
            return
        }
        note(account.kind, info: "chưa đăng nhập")
        message = "Đã đăng xuất “\(account.label)”."
    }

    /// Asks the CLI who the active account is, so its row shows more than a name.
    public func readIdentity(_ kind: AgentAccountKind) async {
        guard VMGuestSSH.shared.isConnected, switching.isEmpty else { return }
        switch kind {
        case .claude:
            let claude = ClaudeCodeSSHService.vm
            if claude.status == .unknown || claude.status == .notConnected { await claude.refreshStatus(ssh: VMGuestSSH.shared) }
        case .copilot:
            let copilot = CopilotCLIService.shared
            if copilot.status == .unknown { await copilot.refreshStatus() }
            if case .installed = copilot.status, current(kind).info.isEmpty { _ = await copilot.probeSignedIn() }
        case .cursor:
            let cursor = CursorCLIService.shared
            if case .unknown = cursor.status { await cursor.refreshStatus() }
            if cursor.isInstalled { await cursor.refreshAccountIdentity() }
        case .codex:
            let codex = CodexCLIService.shared
            if case .unknown = codex.status { await codex.refreshStatus() }
        }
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
        messageKind = account.kind
        message = "Đã xoá tài khoản “\(account.label)”."
    }
}
