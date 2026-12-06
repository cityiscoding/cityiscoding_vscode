import Combine
import Foundation
import Network
import UIKit

/// One place that keeps the agents current: Cursor CLI, Copilot CLI (both official releases, installed in the VM),
/// the free models of "Agent free" and the other providers' model lists. Checks at launch and on return to the
/// app; large downloads wait for an unmetered network, a ready VM and an idle agent.
@MainActor
final class AgentAutoUpdater: ObservableObject {
    static let shared = AgentAutoUpdater()

    enum Kind: String, CaseIterable, Identifiable {
        case cursor, copilot, claude, codex, freeModels, providerModels
        var id: String { rawValue }
        var title: String {
            switch self {
            case .cursor: return "Cursor CLI"
            case .copilot: return "GitHub Copilot CLI"
            case .claude: return "Claude Code (máy ảo)"
            case .codex: return "ChatGPT · Codex CLI"
            case .freeModels: return "Agent free (model miễn phí)"
            case .providerModels: return "Danh sách model API"
            }
        }
        var icon: String {
            switch self {
            case .cursor: return "cursorarrow.rays"
            case .copilot: return "person.crop.circle.badge.checkmark"
            case .claude: return "sparkles"
            case .codex: return "bubble.left.and.text.bubble.right"
            case .freeModels: return "gift"
            case .providerModels: return "list.bullet.rectangle"
            }
        }
        /// Seconds between two automatic checks.
        var interval: TimeInterval { self == .freeModels ? 6 * 3600 : 24 * 3600 }
    }

    enum State: Equatable {
        case idle, checking, updating
        case upToDate
        case notInstalled
        case waiting(String)
        case failed(String)
    }

    struct Item: Equatable {
        var state: State = .idle
        var detail = ""
        var checkedAt: Date?
    }

    @Published private(set) var items: [Kind: Item] = [:]
    @Published private(set) var running = false
    /// The newest release each CLI check saw (the settings offer an update only when it differs).
    @Published private(set) var available: [Kind: String] = [:]
    @Published var enabled: Bool = UserDefaults.standard.object(forKey: "3012.agents.autoUpdate") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "3012.agents.autoUpdate")
            if enabled { Task { await run() } }
        }
    }

    weak var agent: AIAgentService?
    private let monitor = NWPathMonitor()
    /// Cellular or a personal hotspot.
    private var metered = false

    private init() {
        for kind in Kind.allCases {
            let at = UserDefaults.standard.double(forKey: Self.checkedKey(kind))
            items[kind] = Item(checkedAt: at > 0 ? Date(timeIntervalSince1970: at) : nil)
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let expensive = path.isExpensive
            Task { @MainActor [weak self] in self?.metered = expensive }
        }
        monitor.start(queue: DispatchQueue(label: "3012.agent.update.network"))
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            // After the return has settled on screen (the way back from PiP included), and only if still active.
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard UIApplication.shared.applicationState == .active else { return }
                await AgentAutoUpdater.shared.run()
            }
        }
        mirrorServices()
        retryWhenPossible()
    }

    /// A check that had to wait ("Chờ máy ảo khởi động", "Chờ agent trả lời xong") used to wait for the next time the
    /// app came to the front. It now runs as soon as the VM connects or the agent finishes, and hourly while the
    /// app is open (only checks that are due do anything).
    private func retryWhenPossible() {
        VMGuestSSH.shared.$connected
            .removeDuplicates()
            .filter { $0 }
            .debounce(for: .seconds(20), scheduler: DispatchQueue.main)
            .sink { _ in Task { @MainActor in await AgentAutoUpdater.shared.runIfWaiting(all: true) } }
            .store(in: &subscriptions)
        Timer.publish(every: 3600, on: .main, in: .common).autoconnect()
            .sink { _ in
                Task { @MainActor in
                    guard UIApplication.shared.applicationState == .active else { return }
                    await AgentAutoUpdater.shared.run()
                }
            }
            .store(in: &subscriptions)
    }

    /// Called when the agent stops answering, and (`all`) when the VM connects.
    func runIfWaiting(all: Bool = false) async {
        let waiting = items.values.contains { if case .waiting = $0.state { return true }; return false }
        guard all || waiting else { return }
        await run()
    }

    // MARK: - Live state

    private var subscriptions = Set<AnyCancellable>()

    /// The CLI rows follow what each service knows right now; the daily check only adds "is there a newer release".
    /// (They used to keep their own copy, still saying "not installed" a while after an install.)
    private func mirrorServices() {
        let changes: [(AnyPublisher<Void, Never>, Kind)] = [
            (CursorCLIService.shared.$status.map { _ in () }.eraseToAnyPublisher(), .cursor),
            (CopilotCLIService.shared.$status.map { _ in () }.eraseToAnyPublisher(), .copilot),
            (CopilotCLIService.shared.$isInstalling.map { _ in () }.eraseToAnyPublisher(), .copilot),
            (ClaudeCodeSSHService.vm.$status.map { _ in () }.eraseToAnyPublisher(), .claude),
            (ClaudeCodeSSHService.vm.$isInstalling.map { _ in () }.eraseToAnyPublisher(), .claude),
            (CodexCLIService.shared.$status.map { _ in () }.eraseToAnyPublisher(), .codex),
            (CodexCLIService.shared.$isInstalling.map { _ in () }.eraseToAnyPublisher(), .codex)
        ]
        for (publisher, kind) in changes {
            // `@Published` announces before the value is stored: read it on the next turn of the main queue.
            publisher
                .receive(on: DispatchQueue.main)
                .sink { [weak self] in
                    Task { @MainActor [weak self] in self?.apply(kind) }
                }
                .store(in: &subscriptions)
        }
    }

    private func apply(_ kind: Kind) {
        var version: String?
        var installing = false
        var missing = false
        switch kind {
        case .cursor:
            if case .installed(let value) = CursorCLIService.shared.status { version = value }
            missing = CursorCLIService.shared.status == .notInstalled
        case .copilot:
            let service = CopilotCLIService.shared
            installing = service.isInstalling
            if case .installed(let value) = service.status { version = value }
            missing = service.status == .notInstalled
        case .claude:
            let service = ClaudeCodeSSHService.vm
            installing = service.isInstalling
            switch service.status {
            case .ready(let value, _), .needsLogin(let value): version = String(value.prefix { $0 != " " })
            case .notInstalled: missing = true
            default: break
            }
        case .codex:
            let service = CodexCLIService.shared
            installing = service.isInstalling
            if case .installed(let value) = service.status { version = value }
            missing = service.status == .notInstalled
        case .freeModels, .providerModels:
            return
        }
        if installing {
            set(kind, .updating, "Đang cài…")
        } else if let version {
            if let latest = available[kind], latest.compare(version, options: .numeric) == .orderedDescending {
                set(kind, .waiting("Có bản \(latest)"), version)
            } else {
                set(kind, .upToDate, version)
            }
        } else if missing {
            set(kind, .notInstalled, "Chưa cài")
        }
    }

    /// Asks again about every CLI not known to be installed (it may have been installed from a terminal since), all
    /// at once. Installed ones are left alone: starting each CLI takes long on an emulated CPU.
    func refreshInstalled() async {
        guard VirtualMachineService.shared.isPrimaryRunning, VMGuestSSH.shared.isConnected else { return }
        let first = Task { @MainActor in
            let cursor = CursorCLIService.shared
            if !cursor.isInstalled, !cursor.busy { await cursor.refreshStatus() }
        }
        let second = Task { @MainActor in
            let copilot = CopilotCLIService.shared
            if case .installed = copilot.status { return }
            if !copilot.isInstalling, !copilot.loggingIn { await copilot.refreshStatus() }
        }
        let third = Task { @MainActor in
            let claude = ClaudeCodeSSHService.vm
            switch claude.status {
            case .ready, .needsLogin, .checking: return
            default: break
            }
            if !claude.isInstalling, claude.loginPhase == .idle { await claude.refreshStatus(ssh: VMGuestSSH.shared) }
        }
        let fourth = Task { @MainActor in
            let codex = CodexCLIService.shared
            if codex.isInstalled || codex.isInstalling || codex.loggingIn { return }
            await codex.refreshStatus()
        }
        await first.value
        await second.value
        await third.value
        await fourth.value
        for kind in [Kind.cursor, .copilot, .claude, .codex] { apply(kind) }
    }

    private static func checkedKey(_ kind: Kind) -> String { "3012.agents.checked." + kind.rawValue }

    private func set(_ kind: Kind, _ state: State, _ detail: String? = nil) {
        var item = items[kind] ?? Item()
        item.state = state
        if let detail { item.detail = detail }
        items[kind] = item
    }

    private func finished(_ kind: Kind, _ state: State, _ detail: String) {
        set(kind, state, detail)
        let now = Date()
        items[kind]?.checkedAt = now
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.checkedKey(kind))
    }

    private func due(_ kind: Kind) -> Bool {
        guard let last = items[kind]?.checkedAt else { return true }
        return Date().timeIntervalSince(last) >= kind.interval
    }

    /// `force`: the user asked, so check everything now, on any network.
    func run(force: Bool = false) async {
        guard !running else { return }
        running = true
        defer { running = false }
        // What is installed first: it is quick, while the model lists below can take minutes.
        await refreshInstalled()
        if force || (enabled && due(.freeModels)) { await updateFreeModels() }
        // The provider lists keep their own switch and interval (model catalogue settings).
        if force || due(.providerModels), let agent {
            set(.providerModels, .checking)
            if force {
                await ModelCatalogService.shared.updateAll(aiService: agent, announce: false)
            } else {
                await ModelCatalogService.shared.autoUpdateIfNeeded(aiService: agent)
            }
            finished(.providerModels, .upToDate, ModelCatalogService.shared.message)
        }
        guard force || enabled else { return }
        if force || due(.cursor) { await updateCursor(force: force) }
        if force || due(.copilot) { await updateCopilot(force: force) }
        if force || due(.claude) { await updateClaude(force: force) }
        if force || due(.codex) { await updateCodex(force: force) }
    }

    private func updateCodex(force: Bool) async {
        let codex = CodexCLIService.shared
        if !VirtualMachineService.shared.isPrimaryRunning {
            set(.codex, .waiting("Chờ máy ảo khởi động"))
            return
        }
        if codex.status == .unknown { await codex.refreshStatus() }
        guard case .installed(let current) = codex.status else {
            if codex.status == .notInstalled { finished(.codex, .notInstalled, "Chưa cài") }
            return
        }
        set(.codex, .checking, current)
        guard let latest = await CodexCLIService.latestRelease()?.version else {
            set(.codex, .failed("Không đọc được bản mới nhất"), current)
            return
        }
        available[.codex] = latest
        if latest.compare(current, options: .numeric) != .orderedDescending {
            finished(.codex, .upToDate, current)
            return
        }
        if let reason = blocker(force: force) {
            set(.codex, .waiting(reason), "\(current) → \(latest)")
            return
        }
        set(.codex, .updating, "\(current) → \(latest)")
        await codex.install()
        if case .installed(let now) = codex.status, now.compare(current, options: .numeric) == .orderedDescending {
            finished(.codex, .upToDate, now)
        } else {
            finished(.codex, .failed("Cập nhật chưa thành công (xem nhật ký Codex)"), current)
        }
    }

    private func updateFreeModels() async {
        guard let agent, let id = agent.profiles.first(where: { $0.presetID == "agent-free" })?.id else {
            set(.freeModels, .notInstalled, "Chưa thêm Agent free")
            return
        }
        set(.freeModels, .checking)
        if await agent.refreshModels(for: id, announceChanges: false) {
            let count = agent.profile(id: id)?.cachedModels.count ?? 0
            finished(.freeModels, .upToDate, "\(count) model")
        } else {
            set(.freeModels, .failed("Không lấy được danh sách, sẽ thử lại."))
        }
    }

    /// Why a CLI download must wait, or nil when it may start now.
    private func blocker(force: Bool) -> String? {
        if agent?.isThinking == true { return "Chờ agent trả lời xong" }
        if !VirtualMachineService.shared.isPrimaryRunning { return "Chờ máy ảo khởi động" }
        if !force && metered { return "Chờ Wi-Fi (đang dùng mạng di động)" }
        return nil
    }

    private func updateCursor(force: Bool) async {
        let cursor = CursorCLIService.shared
        if !VirtualMachineService.shared.isPrimaryRunning {
            set(.cursor, .waiting("Chờ máy ảo khởi động"))
            return
        }
        if cursor.status == .unknown { await cursor.refreshStatus() }
        guard case .installed(let current) = cursor.status else {
            if cursor.status == .notInstalled { finished(.cursor, .notInstalled, "Chưa cài") }
            return
        }
        set(.cursor, .checking, current)
        guard let latest = await CursorCLIService.latestRelease()?.version else {
            set(.cursor, .failed("Không đọc được bản mới nhất"), current)
            return
        }
        available[.cursor] = latest
        if latest == current {
            finished(.cursor, .upToDate, current)
            return
        }
        if let reason = blocker(force: force) {
            set(.cursor, .waiting(reason), "\(current) → \(latest)")
            return
        }
        set(.cursor, .updating, "\(current) → \(latest)")
        await cursor.install()
        if case .installed(let now) = cursor.status, now == latest {
            finished(.cursor, .upToDate, now)
        } else {
            finished(.cursor, .failed("Cập nhật chưa thành công (xem nhật ký Cursor)"), current)
        }
    }

    private func updateCopilot(force: Bool) async {
        let copilot = CopilotCLIService.shared
        if !VirtualMachineService.shared.isPrimaryRunning {
            set(.copilot, .waiting("Chờ máy ảo khởi động"))
            return
        }
        if copilot.status == .unknown { await copilot.refreshStatus() }
        guard case .installed(let current) = copilot.status else {
            if copilot.status == .notInstalled { finished(.copilot, .notInstalled, "Chưa cài") }
            return
        }
        set(.copilot, .checking, current)
        guard let latest = await Self.latestCopilotVersion() else {
            set(.copilot, .failed("Không đọc được bản mới nhất"), current)
            return
        }
        available[.copilot] = latest
        if latest.compare(current, options: .numeric) != .orderedDescending {
            finished(.copilot, .upToDate, current)
            return
        }
        if let reason = blocker(force: force) {
            set(.copilot, .waiting(reason), "\(current) → \(latest)")
            return
        }
        set(.copilot, .updating, "\(current) → \(latest)")
        await copilot.install()
        if case .installed(let now) = copilot.status, now.compare(current, options: .numeric) == .orderedDescending {
            finished(.copilot, .upToDate, now)
        } else {
            finished(.copilot, .failed("Cập nhật chưa thành công (xem nhật ký Copilot)"), current)
        }
    }

    private func updateClaude(force: Bool) async {
        let claude = ClaudeCodeSSHService.vm
        if !VirtualMachineService.shared.isPrimaryRunning {
            set(.claude, .waiting("Chờ máy ảo khởi động"))
            return
        }
        if claude.status == .unknown { await claude.refreshStatus(ssh: VMGuestSSH.shared) }
        let current: String
        switch claude.status {
        case .ready(let version, _), .needsLogin(let version): current = String(version.prefix { $0 != " " })
        case .notInstalled:
            finished(.claude, .notInstalled, "Chưa cài")
            return
        default: return
        }
        set(.claude, .checking, current)
        guard let latest = await Self.latestClaudeVersion() else {
            set(.claude, .failed("Không đọc được bản mới nhất"), current)
            return
        }
        if latest.compare(current, options: .numeric) != .orderedDescending {
            finished(.claude, .upToDate, current)
            return
        }
        if let reason = blocker(force: force) {
            set(.claude, .waiting(reason), "\(current) → \(latest)")
            return
        }
        set(.claude, .updating, "\(current) → \(latest)")
        await claude.install(ssh: VMGuestSSH.shared)
        switch claude.status {
        case .ready(let version, _), .needsLogin(let version):
            let now = String(version.prefix { $0 != " " })
            if now.compare(current, options: .numeric) == .orderedDescending {
                finished(.claude, .upToDate, now)
                return
            }
        default: break
        }
        finished(.claude, .failed("Cập nhật chưa thành công (xem nhật ký Claude Code)"), current)
    }

    /// The newest release the official installer would fetch ("2.1.3").
    private static func latestClaudeVersion() async -> String? {
        guard let url = URL(string: "https://downloads.claude.ai/claude-code-releases/latest") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression) != nil else { return nil }
        return text
    }

    /// Tag of github/copilot-cli's newest release, without the "v".
    private static func latestCopilotVersion() async -> String? {
        guard let url = URL(string: "https://api.github.com/repos/github/copilot-cli/releases/latest") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tag = object["tag_name"] as? String else { return nil }
        return tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }
}
