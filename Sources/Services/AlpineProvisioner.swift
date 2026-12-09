import Foundation
import Network

/// Keeps the Alpine toolchain complete: after Alpine boots it checks which packages the coding agents rely on are
/// missing and installs only those (nothing is touched when everything is already there).
@MainActor
public final class AlpineProvisioner: ObservableObject {
    public static let shared = AlpineProvisioner()

    public enum Phase: Equatable {
        case idle
        case waitingForWiFi
        case checking
        case installing(String)
        case finished
        case failed(String)
    }

    public enum GroupState: Equatable {
        case pending
        case installing
        case ok
        case partial([String])
        case failed(String)
    }

    private enum Keys {
        static let auto = "3012.alpine.provision.auto"
        static let profile = "3012.alpine.provision.profile"
        static let wifiOnly = "3012.alpine.provision.wifiOnly"
        // v2: a broken apt (Debian 11) had every package recorded as "does not exist" and never asked for again.
        // v3: Debian / Ubuntu now use their own package names; the v2 lists hold Alpine names from the apk shim.
        static let unavailable = "3012.alpine.provision.unavailable.v3"
        static let lastOK = "3012.alpine.provision.lastOK.v2"
        static let lastProfile = "3012.alpine.provision.lastOKProfile"
    }

    @Published public var autoProvision: Bool {
        didSet { UserDefaults.standard.set(autoProvision, forKey: Keys.auto) }
    }
    @Published public var profile: AlpineProvisionProfile {
        didSet {
            UserDefaults.standard.set(profile.rawValue, forKey: Keys.profile)
            guard profile != oldValue else { return }
            // A larger set is installed as soon as it is chosen; during a run it follows that run (see `run`).
            if !isRunning { Task { @MainActor in await self.run(force: true) } }
        }
    }
    @Published public var wifiOnly: Bool {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: Keys.wifiOnly) }
    }

    @Published public private(set) var phase: Phase = .idle
    @Published public private(set) var groupStates: [String: GroupState] = [:]
    @Published public private(set) var progress: Double = 0
    @Published public private(set) var currentItem: String = ""
    @Published public private(set) var log: [String] = []
    @Published public private(set) var isRunning = false
    @Published public private(set) var unavailablePackages: [String] = []
    @Published public private(set) var lastCheck: Date?
    /// When the running install began, for the elapsed time shown next to it.
    @Published public private(set) var startedAt: Date?
    /// The package-level state of the running transaction.
    @Published public private(set) var packageProgress = PackageProgress()

    private let monitor = NWPathMonitor()
    private var hasNetwork = true
    private var isExpensive = false

    /// "Everything installed" is remembered per VM: a new or switched machine must be checked again.
    private var lastOKKey: String { Keys.lastOK + "." + (VirtualMachineService.shared.primaryID?.uuidString ?? "ish") }

    private init() {
        let defaults = UserDefaults.standard
        autoProvision = (defaults.object(forKey: Keys.auto) as? Bool) ?? true
        // "Tối thiểu" by default (base, Python, C/C++, Node): "Cân bằng" also pulled Go, Ruby, PHP, Lua/Perl and the
        // linters through an emulated CPU right after the first boot, which kept a fresh VM busy and laggy for a long
        // time. A profile the user chose is kept; more toolchains come when chosen here or when an extension asks.
        profile = AlpineProvisionProfile(rawValue: defaults.string(forKey: Keys.profile) ?? "") ?? .minimal
        // Toolchains are installed as soon as any network is up (Wi-Fi or cellular); the user can still switch to
        // Wi-Fi only. Earlier builds defaulted to Wi-Fi only, which left a fresh VM without node/python on 4G/5G.
        if !defaults.bool(forKey: "3012.alpine.provision.anyNetworkMigrated") {
            defaults.set(true, forKey: "3012.alpine.provision.anyNetworkMigrated")
            defaults.set(false, forKey: Keys.wifiOnly)
        }
        wifiOnly = (defaults.object(forKey: Keys.wifiOnly) as? Bool) ?? false
        startNetworkMonitor()
    }

    /// The groups of the chosen profile, with the package names of the system in use.
    public var activeGroups: [AlpineToolGroup] {
        ToolchainCatalog.groups(for: system, profile: profile)
    }

    /// Debian and Ubuntu VMs install with apt under their own package names; iSH and Alpine VMs with apk.
    private var system: ToolchainSystem {
        guard AlpineRuntimeService.shared.usesVM else { return .alpine }
        return ToolchainSystem(family: VirtualMachineService.shared.terminalDistro.family)
    }

    public var statusText: String {
        switch phase {
        case .idle: return ""
        case .waitingForWiFi: return "Chờ Wi-Fi để cài bộ công cụ"
        case .checking: return "Đang kiểm tra bộ công cụ…"
        case .installing(let title): return title
        case .finished: return "Bộ công cụ đã đầy đủ"
        case .failed(let reason): return reason
        }
    }

    // MARK: - Network

    private func startNetworkMonitor() {
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let expensive = path.isExpensive
            Task { @MainActor in
                guard let self else { return }
                let cameOnline = satisfied && !self.hasNetwork
                let couldDownload = self.mayDownload
                self.hasNetwork = satisfied
                self.isExpensive = expensive
                // A network to download over again: graphify may still be missing in the running VM.
                if self.mayDownload && !couldDownload { self.installGraphifyInBackground() }
                guard satisfied, !(expensive && self.wifiOnly), self.autoProvision, !self.isRunning else { return }
                // The moment a usable network appears: resume a wait, retry a failure, or do the first check.
                var shouldRun = self.phase == .waitingForWiFi || (cameOnline && self.lastCheck == nil)
                if case .failed = self.phase, cameOnline { shouldRun = true }
                if shouldRun { await self.runIfNeeded() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "3012.provision.network"))
    }

    // MARK: - Entry points

    /// Called after Alpine has booted: installs whatever is missing, silently does nothing when complete.
    public func runIfNeeded() async {
        if autoProvision {
            // Without JIT the install still runs (a fresh VM without node/python is useless), but at the lowest CPU
            // priority (`nice` in `install`), so the shell stays responsive while apk works in the background.
            await run(force: false)
        }
        installGraphifyInBackground()
    }

    /// A network the packages may be downloaded over: any, but not a metered one while "Wi-Fi only" is on.
    private var mayDownload: Bool { hasNetwork && !(isExpensive && wifiOnly) }

    /// graphify in every terminal VM (ProjectMapService.installGraphifyIfNeeded, its own "auto graphify" setting): after
    /// the packages (it uses their python3), in the background, under the same network rule as the packages.
    private func installGraphifyInBackground() {
        guard !isRunning, mayDownload else { return }
        Task { @MainActor in await ProjectMapService.shared.installGraphifyIfNeeded() }
    }

    /// Re-checks right now (also used by the "Install now" button).
    public func run(force: Bool) async {
        guard !isRunning else { return }
        let alpine = AlpineRuntimeService.shared
        guard alpine.state == .ready else { return }
        // "Already complete" is about one machine: another VM (a Debian after an Alpine) starts from nothing.
        let machine = lastOKKey
        if machine != checkedMachine { forgetMachine() }
        checkedMachine = machine
        if !force, !autoProvision { return }
        if !force {
            if phase == .finished, let last = lastCheck, Date().timeIntervalSince(last) < 6 * 3600 { return }
            let lastOK = UserDefaults.standard.double(forKey: lastOKKey)
            let lastProfile = UserDefaults.standard.string(forKey: Keys.lastProfile) ?? ""
            if lastOK > 0, lastProfile == profile.rawValue, Date().timeIntervalSince1970 - lastOK < 24 * 3600 {
                phase = .finished
                lastCheck = Date(timeIntervalSince1970: lastOK)
                return
            }
        }

        // OpenWrt has no Node.js package: its node group is empty and nothing waits for Node there.
        let nodeActive = activeGroups.contains { $0.id == "node" } && system.hasNode

        if wifiOnly && !force && (isExpensive || !hasNetwork) {
            // Cheap local checks first: if nothing is missing there is no reason to wait for Wi-Fi.
            var nodeNeedsWork = false
            if nodeActive {
                await AlpineNodeCompat.shared.ensureNode(allowInstall: false)
                nodeNeedsWork = AlpineNodeCompat.shared.needsRepair
            }
            let missing = await missingByGroup(alpine: alpine, nodeReady: AlpineNodeCompat.shared.isReady)
            if !nodeNeedsWork && missing.values.allSatisfy({ $0.isEmpty }) {
                phase = .finished
                lastCheck = Date()
                return
            }
            phase = .waitingForWiFi
            AppDiagnosticLog.shared.record("provisioning", "packages missing; waiting for Wi-Fi")
            return
        }

        isRunning = true
        startedAt = Date()
        packageProgress = PackageProgress()
        let runStarted = Date()
        // What this run installs. Until 8.7.2 the end of a run recorded `profile` as it was then: a profile changed
        // during the run ("Gọn" → "Đầy đủ") was recorded as complete without its groups, and nothing installed them
        // for 24 h.
        let runProfile = profile
        AppDiagnosticLog.shared.record("provisioning", force ? "check started (asked by the user)" : "check started")
        defer {
            isRunning = false
            startedAt = nil
            if profile != runProfile {
                AppDiagnosticLog.shared.record("provisioning", "toolchain changed to \(profile.rawValue) during the run: installing its groups")
                Task { @MainActor in await self.run(force: true) }
            }
            let seconds = Int(Date().timeIntervalSince(runStarted))
            switch phase {
            case .finished: AppDiagnosticLog.shared.record("provisioning", "finished in \(seconds) s")
            case .failed(let failure): AppDiagnosticLog.shared.record("provisioning", "failed after \(seconds) s: \(failure)", level: "warning")
            default: AppDiagnosticLog.shared.record("provisioning", "stopped after \(seconds) s")
            }
        }
        phase = .checking
        progress = 0
        currentItem = ""

        // `node` must run before npm/yarn are touched; the crashing Alpine 3.19 build is replaced here. On Debian and
        // Ubuntu Node.js is the official tarball, independent of apt: it downloads and unpacks while the packages
        // install instead of before them.
        var nodeReady = true
        var nodeTask: Task<Bool, Never>?
        if nodeActive && system.usesApt {
            nodeTask = Task { @MainActor in await AlpineNodeCompat.shared.ensureNode(force: force) }
        } else if nodeActive {
            phase = .installing("Đang kiểm tra Node.js…")
            nodeReady = await AlpineNodeCompat.shared.ensureNode(force: force)
            if !nodeReady { appendLog("✗ node: " + AlpineNodeCompat.shared.summary) }
            phase = .checking
        }

        let missing = await missingByGroup(alpine: alpine, nodeReady: nodeReady)
        let groups = ToolchainCatalog.groups(for: system, profile: runProfile)
        let pending = groups.filter { !(missing[$0.id] ?? []).isEmpty }
        for group in groups {
            groupStates[group.id] = (missing[group.id] ?? []).isEmpty ? .ok : .pending
        }
        if nodeActive && !nodeReady {
            groupStates["node"] = .failed(AlpineNodeCompat.shared.summary)
        }
        if pending.isEmpty {
            if let nodeTask { nodeReady = await nodeTask.value }
            if nodeActive && !nodeReady { groupStates["node"] = .failed(AlpineNodeCompat.shared.summary) }
            await postSetup(alpine: alpine)
            phase = nodeReady ? .finished : .failed(AlpineNodeCompat.shared.summary)
            lastCheck = Date()
            if nodeReady {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastOKKey)
                UserDefaults.standard.set(runProfile.rawValue, forKey: Keys.lastProfile)
            }
            progress = 1
            return
        }

        if !hasNetwork {
            nodeTask?.cancel()
            phase = .failed("Không có mạng để cài gói")
            return
        }

        var missingCount = 0
        for group in pending { missingCount += (missing[group.id] ?? []).count }
        appendLog("Thiếu \(missingCount) gói trong \(pending.count) nhóm — bắt đầu cài.")
        var anyFailure: String?
        var newlyUnavailable: [String] = []

        // One transaction for everything missing: one index download and one dependency solve instead of one per
        // group (each `--no-cache` call fetched the indexes again). Falls back to per-group installs on errors.
        var combined: [String] = []
        for group in pending { for package in missing[group.id] ?? [] where !combined.contains(package) { combined.append(package) } }
        for group in pending { groupStates[group.id] = .installing }
        // Wave 1: what a terminal needs right away (the "Gọn" groups: base tools, python, a compiler, node); wave 2:
        // everything else. Each wave is one transaction; the lock is released in between, so a login or another
        // apk / apt can run.
        let essential = Set(pending.filter { $0.minProfile == .minimal }.flatMap { missing[$0.id] ?? [] })
        let firstWave = combined.filter { essential.contains($0) }
        let secondWave = combined.filter { !essential.contains($0) }
        var all = InstallOutcome()
        let waves = [firstWave, secondWave].filter { !$0.isEmpty }
        for (index, wave) in waves.enumerated() {
            let isFirst = wave == firstWave
            let step = waves.count > 1 ? "Bước \(index + 1)/\(waves.count) · " : ""
            phase = .installing(step + (isFirst ? "Công cụ chính (git, python, trình biên dịch…)" : "Công cụ bổ sung"))
            progress = Double(index) / Double(waves.count)
            let waveStarted = Date()
            let outcome = await install(wave, alpine: alpine, groupIndex: index, groupCount: waves.count)
            // Which wave costs the time (Debug.txt had only the total): packages asked for, seconds, result.
            AppDiagnosticLog.shared.record("provisioning", String(format: "wave %d/%d (%@): %d packages in %.0f s%@",
                                                                  index + 1, waves.count, isFirst ? "main" : "extra", wave.count,
                                                                  Date().timeIntervalSince(waveStarted),
                                                                  outcome.error == nil ? "" : ", failed"))
            all.unavailable += outcome.unavailable
            if let error = outcome.error {
                all.error = error
                all.networkProblem = outcome.networkProblem
                break
            }
            // Groups whose packages all went in with this step are done now, not at the very end.
            for group in pending where (missing[group.id] ?? []).allSatisfy({ firstWave.contains($0) }) {
                groupStates[group.id] = .ok
            }
            if isFirst { await alpine.refreshEnvironmentSummary(force: true) }
        }
        if all.error == nil {
            newlyUnavailable += all.unavailable
            for group in pending {
                let skipped = (missing[group.id] ?? []).filter { all.unavailable.contains($0) }
                groupStates[group.id] = skipped.isEmpty ? .ok : .partial(skipped)
                appendLog(skipped.isEmpty ? "✓ \(group.id)" : "✓ \(group.id) (bỏ qua: \(skipped.joined(separator: ", ")))")
            }
        } else if all.networkProblem {
            for group in pending { groupStates[group.id] = .failed(all.error ?? "") }
            anyFailure = all.error
            appendLog("✗ " + (all.error ?? ""))
        } else {
            appendLog("Cài gộp lỗi (\(all.error ?? "")) — cài lại từng nhóm.")
            for (index, group) in pending.enumerated() {
                let packages = missing[group.id] ?? []
                groupStates[group.id] = .installing
                phase = .installing("Đang cài \(group.viTitle) (\(index + 1)/\(pending.count))")
                progress = Double(index) / Double(pending.count)
                let outcome = await install(packages, alpine: alpine, groupIndex: index, groupCount: pending.count)
                newlyUnavailable += outcome.unavailable
                if let error = outcome.error {
                    groupStates[group.id] = .failed(error)
                    anyFailure = error
                    appendLog("✗ \(group.id): \(error)")
                    if outcome.networkProblem { break }
                } else if outcome.unavailable.isEmpty {
                    groupStates[group.id] = .ok
                    appendLog("✓ \(group.id)")
                } else {
                    groupStates[group.id] = .partial(outcome.unavailable)
                    appendLog("✓ \(group.id) (bỏ qua: \(outcome.unavailable.joined(separator: ", ")))")
                }
            }
        }

        if !newlyUnavailable.isEmpty { rememberUnavailable(newlyUnavailable, alpine: alpine) }
        if let nodeTask {
            nodeReady = await nodeTask.value
            if !nodeReady { groupStates["node"] = .failed(AlpineNodeCompat.shared.summary) }
        }
        await postSetup(alpine: alpine)
        lastCheck = Date()
        progress = 1
        if anyFailure == nil && !nodeReady { anyFailure = AlpineNodeCompat.shared.summary }
        if let failure = anyFailure {
            phase = .failed(failure)
        } else {
            phase = .finished
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastOKKey)
            UserDefaults.standard.set(runProfile.rawValue, forKey: Keys.lastProfile)
        }
        await alpine.refreshEnvironmentSummary(force: true)
    }

    /// Forgets which packages were reported "no such package" (use after upgrading Alpine) and re-checks.
    public func resetAndRun() async {
        UserDefaults.standard.removeObject(forKey: Keys.unavailable)
        unavailablePackages = []
        await run(force: true)
    }

    // MARK: - Steps

    private func missingByGroup(alpine: AlpineRuntimeService, nodeReady: Bool) async -> [String: [String]] {
        let release = await alpineRelease(alpine: alpine)
        let skip = Set(loadUnavailable(release: release))
        unavailablePackages = Array(skip).sorted()
        let groups = activeGroups
        let wanted = Array(Set(groups.flatMap { $0.packages })).filter { !skip.contains($0) }.sorted()
        let installed = await installedSet(of: wanted, alpine: alpine)
        var result: [String: [String]] = [:]
        for group in groups {
            result[group.id] = group.packages.filter { !skip.contains($0) && !installed.contains($0) }
        }
        if !nodeReady {
            // Installing these would drag Alpine's crashing `nodejs` back in; wait until Node itself runs.
            result["node"] = []
            result["devtools"] = (result["devtools"] ?? []).filter { !ToolchainCatalog.nodeDependentPackages.contains($0) }
        }
        return result
    }

    private var checkedMachine = ""

    /// The VM stopped or another one is in use: what was found on it says nothing about the next.
    public func forgetMachine() {
        guard !isRunning else { return }
        checkedMachine = ""
        lastCheck = nil
        phase = .idle
        groupStates = [:]
        unavailablePackages = []
        log = []
        progress = 0
        currentItem = ""
    }

    /// The toolchain changed behind the provisioner's back (Node repair): look again soon.
    public func invalidate() {
        lastCheck = nil
        if phase == .finished { phase = .idle }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await self.runIfNeeded()
        }
    }

    /// Which of `packages` are installed, asked of the system's own package database.
    private func installedSet(of packages: [String], alpine: AlpineRuntimeService) async -> Set<String> {
        var found = Set<String>()
        var index = 0
        let chunk = 60
        let manager = system
        while index < packages.count {
            let slice = Array(packages[index..<min(index + chunk, packages.count)]).joined(separator: " ")
            index += chunk
            let query: String
            if manager.usesApt {
                query = "dpkg-query -W -f='${Package} ${db:Status-Status}\\n' \(slice) 2>/dev/null | awk '$2 == \"installed\" { print $1 }'; true"
            } else if manager == .void {
                query = "for p in \(slice); do xbps-query \"$p\" >/dev/null 2>&1 && echo \"$p\"; done; true"
            } else {
                query = "apk info -e \(slice) 2>/dev/null; true"
            }
            let r = await alpine.exec(query, cwd: "/", timeout: 90, maxBytes: 16 * 1024)
            for line in r.output.split(separator: "\n") {
                let name = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { found.insert(name) }
            }
        }
        return found
    }

    private struct InstallOutcome {
        var unavailable: [String] = []
        var error: String?
        var networkProblem = false
    }

    /// One transaction for `packages`, run as a job inside the guest (`ToolchainJob`): in the VM it is detached from
    /// the SSH connection, so a dropped connection or the app going to the background no longer kills apt halfway
    /// (the cause of "apk add lỗi (mã 255)"), and only the package manager's own error lines decide whether the
    /// mirrors were unreachable (progress lines such as "Setting up bind9-dnsutils" read as "network lost" before).
    private func install(_ packages: [String], alpine: AlpineRuntimeService, groupIndex: Int, groupCount: Int) async -> InstallOutcome {
        let slow = alpine.usesVM && VirtualMachineService.shared.runningWithoutJIT
        let job = ToolchainJob.script(system: system, packages: packages, lowPriority: slow)
        packageProgress = PackageProgress()
        parsing = PackageProgress()
        trailingPublish?.cancel()
        trailingPublish = nil
        let result: ToolchainJob.Outcome
        if alpine.usesVM {
            result = await runDetached(job, groupIndex: groupIndex, groupCount: groupCount)
        } else {
            result = await runAttached(job, alpine: alpine, groupIndex: groupIndex, groupCount: groupCount)
        }
        flushLog()
        var outcome = InstallOutcome(unavailable: result.unavailable.filter { packages.contains($0) })
        switch result.status {
        case .ok:
            break
        case .network:
            outcome.networkProblem = true
            outcome.error = "Không tải được gói từ kho phần mềm: " + (result.error.isEmpty ? "xem log" : result.error)
        case .failed:
            outcome.error = result.error.isEmpty ? "Cài gói lỗi (mã \(result.exitCode.map(String.init) ?? "?"))" : result.error
        }
        return outcome
    }

    private static func jobFailure(_ message: String) -> ToolchainJob.Outcome {
        ToolchainJob.Outcome(status: .failed, unavailable: [], error: message, exitCode: nil)
    }

    /// iSH runs inside the app, with no connection to lose: the job runs attached and its result follows its log.
    private func runAttached(_ job: String, alpine: AlpineRuntimeService, groupIndex: Int, groupCount: Int) async -> ToolchainJob.Outcome {
        let dir = ToolchainJob.directory
        let command = "mkdir -p \(dir) && printf %s '\(Data(job.utf8).base64EncodedString())' | base64 -d > \(dir)/job.sh && "
            + "rm -f \(dir)/result && sh \(dir)/job.sh; echo \"__TC_RC:$?\"; echo __RESULT; cat \(dir)/result 2>/dev/null"
        var tail = ""
        let result = await alpine.exec(command, cwd: "/", timeout: 3 * 3600, maxBytes: 4096) { [weak self] bytes in
            let text = String(decoding: bytes, as: UTF8.self)
            tail = String((tail + text).suffix(8000))
            self?.consume(text, groupIndex: groupIndex, groupCount: groupCount)
        }
        if result.timedOut { return Self.jobFailure("Cài gói quá lâu (quá giờ cho phép)") }
        guard let marker = tail.range(of: "__RESULT\n", options: .backwards) else {
            return Self.jobFailure("Cài gói lỗi (mã \(result.exitCode)): " + ToolchainJob.lastLine(of: tail))
        }
        return ToolchainJob.parseResult(String(tail[marker.upperBound...]), exitCode: Int(result.exitCode),
                                        logTail: String(tail[..<marker.lowerBound]))
    }

    /// Starts the job detached in the VM and follows it. A job still running from before (the app was closed while it
    /// worked) is waited for first instead of being started twice.
    private func runDetached(_ job: String, groupIndex: Int, groupCount: Int) async -> ToolchainJob.Outcome {
        let ssh = VMGuestSSH.shared
        let launch = ToolchainJob.launchScript(job: job)
        for _ in 0..<2 {
            var started = await ssh.run(launch, timeout: 90)
            if started.code == -1, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                started = await ssh.run(launch, timeout: 120)
            }
            let joined = started.output.contains("tc-joined")
            guard joined || started.output.contains("tc-started") else {
                let detail = ToolchainJob.lastLine(of: started.output)
                return Self.jobFailure("Không khởi chạy được lệnh cài gói trong máy ảo (mã \(started.code))" + (detail.isEmpty ? "" : ": " + detail))
            }
            if joined { appendLog("Cityiscoding: đợi lần cài trước trong máy ảo xong / waiting for the earlier install") }
            let outcome = await follow(ssh: ssh, groupIndex: groupIndex, groupCount: groupCount)
            if !joined || outcome.exitCode == nil { return outcome }
        }
        return Self.jobFailure("Máy ảo vẫn đang chạy một lần cài gói khác; thử lại sau.")
    }

    /// Polls the detached job until it writes its exit code. Time the app spends suspended is not counted, and a
    /// connection that cannot be reached only pauses the polling: the install itself keeps running in the guest.
    private func follow(ssh: VMGuestSSH, groupIndex: Int, groupCount: Int) async -> ToolchainJob.Outcome {
        let vms = VirtualMachineService.shared
        var offset = 0
        var tail = ""
        var active: TimeInterval = 0
        var unreachable: TimeInterval = 0
        var last = Date()
        while active < 3 * 3600 {
            if Task.isCancelled { return Self.jobFailure("Đã huỷ") }
            guard vms.runState.isActive else {
                return Self.jobFailure("Máy ảo đã dừng khi đang cài gói; bật lại máy ảo để cài tiếp.")
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let now = Date()
            let step = min(now.timeIntervalSince(last), 10)
            last = now
            active += step
            let answer = await ssh.run(ToolchainJob.pollScript(offset: offset), timeout: 45)
            guard answer.code == 0, let poll = ToolchainJob.parsePoll(answer.output) else {
                unreachable += step
                if unreachable >= 15 * 60 {
                    return Self.jobFailure("Mất kết nối SSH tới máy ảo hơn 15 phút; việc cài có thể vẫn đang chạy trong máy ảo.")
                }
                if unreachable >= 6 { currentItem = "Đang kết nối lại máy ảo — việc cài vẫn tiếp tục trong máy ảo…" }
                continue
            }
            unreachable = 0
            offset = poll.next
            if !poll.log.isEmpty {
                tail = String((tail + poll.log).suffix(8000))
                consume(poll.log, groupIndex: groupIndex, groupCount: groupCount)
            }
            if let code = poll.exitCode {
                return ToolchainJob.parseResult(poll.result, exitCode: code, logTail: tail)
            }
            if !poll.alive {
                return Self.jobFailure("Tiến trình cài gói trong máy ảo bị dừng đột ngột (thiếu RAM hoặc máy ảo khởi động lại): "
                                       + ToolchainJob.lastLine(of: tail))
            }
        }
        return Self.jobFailure("Cài gói quá lâu (quá 3 giờ)")
    }

    private func postSetup(alpine: AlpineRuntimeService) async {
        let script = """
        [ -e /usr/bin/php ] || { [ -e /usr/bin/php83 ] && ln -sf /usr/bin/php83 /usr/bin/php; }; \
        [ -e /usr/bin/lua ] || { [ -e /usr/bin/lua5.4 ] && ln -sf /usr/bin/lua5.4 /usr/bin/lua; }; \
        [ -e /etc/pip.conf ] || printf '[global]\\nbreak-system-packages = true\\n' > /etc/pip.conf; \
        [ -x /usr/local/sbin/cityiscoding-node-setup ] && /usr/local/sbin/cityiscoding-node-setup >/dev/null 2>&1; \
        command -v fd >/dev/null 2>&1 || { command -v fdfind >/dev/null 2>&1 && ln -sf "$(command -v fdfind)" /usr/local/bin/fd; }; \
        command -v yarn >/dev/null 2>&1 || { command -v yarnpkg >/dev/null 2>&1 && ln -sf "$(command -v yarnpkg)" /usr/local/bin/yarn; }; \
        command -v git >/dev/null 2>&1 && { git config --global --get-all safe.directory >/dev/null 2>&1 || git config --global --add safe.directory '*'; }; \
        true
        """
        _ = await alpine.exec(script, cwd: "/", timeout: 60, maxBytes: 2048)
    }

    private func alpineRelease(alpine: AlpineRuntimeService) async -> String {
        let r = await alpine.exec("if [ -f /etc/alpine-release ]; then cat /etc/alpine-release; else . /etc/os-release; echo \"$ID-$VERSION_ID\"; fi", cwd: "/", timeout: 20, maxBytes: 256)
        let value = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "unknown" : value
    }

    // MARK: - Progress / log parsing

    /// Parser state between two publications.
    private var parsing = PackageProgress()
    private var pendingLog: [String] = []
    private var lastPublish = Date.distantPast

    /// Output arrives many times a second and the whole terminal view observes this object: publish at most four
    /// times a second so typing stays smooth.
    private func consume(_ text: String, groupIndex: Int, groupCount: Int) {
        pendingLog += parsing.consume(text).filter(Self.isProgressLine)
        guard Date().timeIntervalSince(lastPublish) >= 0.25 else {
            // The end of a burst (apt's "Hit:" lines, then minutes of silent list parsing on an emulated CPU) was
            // throttled away and the banner kept "Đang tính danh sách gói…": publish it shortly after instead.
            guard trailingPublish == nil else { return }
            trailingPublish = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard let self, !Task.isCancelled else { return }
                self.publish(groupIndex: groupIndex, groupCount: groupCount)
            }
            return
        }
        publish(groupIndex: groupIndex, groupCount: groupCount)
    }

    private var trailingPublish: Task<Void, Never>?

    private func publish(groupIndex: Int, groupCount: Int) {
        trailingPublish?.cancel()
        trailingPublish = nil
        lastPublish = Date()
        flushLog()
        packageProgress = parsing
        currentItem = parsing.summary
        if let within = parsing.fraction {
            progress = (Double(groupIndex) + within) / Double(max(groupCount, 1))
        }
    }

    private func flushLog() {
        guard !pendingLog.isEmpty else { return }
        log.append(contentsOf: pendingLog)
        pendingLog = []
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    /// apk and apt lines worth showing while packages install.
    nonisolated static func isProgressLine(_ line: String) -> Bool {
        ["(", "ERROR", "WARNING", "fetch", "Get:", "Setting up ", "Unpacking ", "E:", "Err:", "Cityiscoding:"].contains { line.hasPrefix($0) }
    }

    private func appendLog(_ line: String) {
        log.append(line)
        if log.count > 200 { log.removeFirst(log.count - 200) }
    }

    // MARK: - Remembered "no such package" names (per Alpine release)

    private func loadUnavailable(release: String) -> [String] {
        let dict = UserDefaults.standard.dictionary(forKey: Keys.unavailable) as? [String: [String]]
        return dict?[release] ?? []
    }

    private func rememberUnavailable(_ names: [String], alpine: AlpineRuntimeService) {
        Task { @MainActor in
            let release = await self.alpineRelease(alpine: alpine)
            var dict = (UserDefaults.standard.dictionary(forKey: Keys.unavailable) as? [String: [String]]) ?? [:]
            dict[release] = Array(Set((dict[release] ?? []) + names)).sorted()
            UserDefaults.standard.set(dict, forKey: Keys.unavailable)
            self.unavailablePackages = dict[release] ?? []
        }
    }
}
