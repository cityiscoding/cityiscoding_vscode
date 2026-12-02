import Foundation
import Network

/// How much of the toolchain is kept installed in Alpine.
public enum AlpineProvisionProfile: String, CaseIterable, Identifiable {
    case minimal
    case recommended
    case full

    public var id: String { rawValue }

    public var rank: Int {
        switch self {
        case .minimal: return 0
        case .recommended: return 1
        case .full: return 2
        }
    }

    public var viTitle: String {
        switch self {
        case .minimal: return "Gọn"
        case .recommended: return "Cân bằng"
        case .full: return "Đầy đủ"
        }
    }

    public var enTitle: String {
        switch self {
        case .minimal: return "Lean"
        case .recommended: return "Balanced"
        case .full: return "Full"
        }
    }
}

/// A set of Alpine packages that give an AI coding agent one capability (a language, a build tool...).
public struct AlpineToolGroup: Identifiable, Hashable {
    public let id: String
    public let viTitle: String
    public let enTitle: String
    public let packages: [String]
    public let minProfile: AlpineProvisionProfile
}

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

    /// Ordered so the most useful tools arrive first; heavy toolchains come last.
    public static let allGroups: [AlpineToolGroup] = [
        AlpineToolGroup(id: "base", viTitle: "Công cụ nền (git, curl, ripgrep, jq, vim…)", enTitle: "Base tools (git, curl, ripgrep, jq, vim…)",
                        packages: ["bash", "coreutils", "findutils", "grep", "sed", "gawk", "diffutils", "patch", "less", "tar", "gzip",
                                   "bzip2", "xz", "zip", "unzip", "curl", "wget", "ca-certificates", "openssl", "git", "openssh-client",
                                   "rsync", "jq", "ripgrep", "fd", "tree", "file", "nano", "vim", "sqlite", "make", "bind-tools", "tzdata",
                                   "tmux", "socat", "util-linux-misc"],
                        minProfile: .minimal),
        AlpineToolGroup(id: "python", viTitle: "Python 3 + pip + pytest", enTitle: "Python 3 + pip + pytest",
                        packages: ["python3", "py3-pip", "python3-dev", "py3-setuptools", "py3-wheel", "py3-virtualenv",
                                   "libffi-dev", "openssl-dev", "py3-pytest", "py3-requests", "py3-yaml"],
                        minProfile: .minimal),
        AlpineToolGroup(id: "cpp", viTitle: "C / C++ (gcc, clang, cmake, gdb)", enTitle: "C / C++ (gcc, clang, cmake, gdb)",
                        packages: ["build-base", "linux-headers", "pkgconf", "cmake", "samurai", "autoconf", "automake", "libtool",
                                   "bison", "flex", "gdb", "clang", "lld"],
                        minProfile: .minimal),
        // The `node` binary itself is handled by AlpineNodeCompat (Alpine 3.19's build crashes with SIGILL in iSH);
        // only the tools that sit on top of it are listed here.
        AlpineToolGroup(id: "node", viTitle: "Node.js + npm + yarn", enTitle: "Node.js + npm + yarn",
                        // nodejs-dev: headers for native modules, so node-gyp does not download them each time.
                        packages: ["npm", "yarn", "nodejs-dev"],
                        minProfile: .minimal),
        AlpineToolGroup(id: "go", viTitle: "Go", enTitle: "Go",
                        packages: ["go"],
                        minProfile: .recommended),
        AlpineToolGroup(id: "ruby", viTitle: "Ruby + Bundler", enTitle: "Ruby + Bundler",
                        packages: ["ruby", "ruby-dev", "ruby-bundler"],
                        minProfile: .recommended),
        AlpineToolGroup(id: "php", viTitle: "PHP 8", enTitle: "PHP 8",
                        packages: ["php83", "php83-phar", "php83-mbstring", "php83-openssl", "php83-curl", "php83-tokenizer",
                                   "php83-xml", "php83-dom", "php83-iconv", "php83-ctype"],
                        minProfile: .recommended),
        AlpineToolGroup(id: "scripting", viTitle: "Lua + Perl", enTitle: "Lua + Perl",
                        packages: ["lua5.4", "perl"],
                        minProfile: .recommended),
        AlpineToolGroup(id: "devtools", viTitle: "Linter / formatter (shellcheck, shfmt, clang-format, ruff…)", enTitle: "Linters / formatters (shellcheck, shfmt, clang-format, ruff…)",
                        packages: ["shellcheck", "shfmt", "clang-extra-tools", "cppcheck", "ctags", "editorconfig", "ruff",
                                   "py3-flake8", "py3-mypy", "typescript"],
                        minProfile: .recommended),
        AlpineToolGroup(id: "rust", viTitle: "Rust + Cargo", enTitle: "Rust + Cargo",
                        packages: ["rust", "cargo"],
                        minProfile: .full),
        AlpineToolGroup(id: "java", viTitle: "Java (OpenJDK 17) + Maven", enTitle: "Java (OpenJDK 17) + Maven",
                        packages: ["openjdk17-jdk", "maven"],
                        minProfile: .full),
        AlpineToolGroup(id: "more", viTitle: "Ngôn ngữ khác (OCaml, Elixir, Nim)", enTitle: "More languages (OCaml, Elixir, Nim)",
                        packages: ["ocaml", "elixir", "nim"],
                        minProfile: .full)
    ]

    private enum Keys {
        static let auto = "3012.alpine.provision.auto"
        static let profile = "3012.alpine.provision.profile"
        static let wifiOnly = "3012.alpine.provision.wifiOnly"
        // v2: a broken apt (Debian 11) had every package recorded as "does not exist" and never asked for again.
        static let unavailable = "3012.alpine.provision.unavailable.v2"
        static let lastOK = "3012.alpine.provision.lastOK.v2"
        static let lastProfile = "3012.alpine.provision.lastOKProfile"
    }

    @Published public var autoProvision: Bool {
        didSet { UserDefaults.standard.set(autoProvision, forKey: Keys.auto) }
    }
    @Published public var profile: AlpineProvisionProfile {
        didSet { UserDefaults.standard.set(profile.rawValue, forKey: Keys.profile) }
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

    public var activeGroups: [AlpineToolGroup] {
        Self.allGroups.filter { $0.minProfile.rank <= profile.rank }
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
                self.hasNetwork = satisfied
                self.isExpensive = expensive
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
        guard autoProvision else { return }
        // Without JIT the install still runs (a fresh VM without node/python is useless), but at the lowest CPU
        // priority (`nice` in `install`), so the shell stays responsive while apk works in the background.
        await run(force: false)
    }

    /// Re-checks right now (also used by the "Install now" button).
    public func run(force: Bool) async {
        AppDiagnosticLog.shared.record("provisioning", "provisioning requested")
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

        let nodeActive = activeGroups.contains { $0.id == "node" }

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
            return
        }

        isRunning = true
        startedAt = Date()
        packageProgress = PackageProgress()
        defer {
            isRunning = false
            startedAt = nil
        }
        phase = .checking
        progress = 0
        currentItem = ""

        // `node` must run before npm/yarn are touched; the crashing Alpine 3.19 build is replaced here.
        var nodeReady = true
        if nodeActive {
            phase = .installing("Đang kiểm tra Node.js…")
            nodeReady = await AlpineNodeCompat.shared.ensureNode(force: force)
            if !nodeReady { appendLog("✗ node: " + AlpineNodeCompat.shared.summary) }
            phase = .checking
        }

        let missing = await missingByGroup(alpine: alpine, nodeReady: nodeReady)
        let groups = systemGroups
        let pending = groups.filter { !(missing[$0.id] ?? []).isEmpty }
        for group in groups {
            groupStates[group.id] = (missing[group.id] ?? []).isEmpty ? .ok : .pending
        }
        if nodeActive && !nodeReady {
            groupStates["node"] = .failed(AlpineNodeCompat.shared.summary)
        }
        if pending.isEmpty {
            await postSetup(alpine: alpine)
            phase = nodeReady ? .finished : .failed(AlpineNodeCompat.shared.summary)
            lastCheck = Date()
            if nodeReady {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastOKKey)
                UserDefaults.standard.set(profile.rawValue, forKey: Keys.lastProfile)
            }
            progress = 1
            return
        }

        if !hasNetwork {
            phase = .failed("Không có mạng để cài gói")
            return
        }

        var missingCount = 0
        for group in pending { missingCount += (missing[group.id] ?? []).count }
        appendLog("Thiếu \(missingCount) gói trong \(pending.count) nhóm — bắt đầu cài.")
        var anyFailure: String?
        var newlyUnavailable: [String] = []

        // One apk transaction for everything missing: one index download and one dependency solve instead of one
        // per group (each `--no-cache` call fetched the indexes again). Falls back to per-group installs on errors.
        var combined: [String] = []
        for group in pending { for package in missing[group.id] ?? [] where !combined.contains(package) { combined.append(package) } }
        for group in pending { groupStates[group.id] = .installing }
        // Wave 1: what a terminal needs right away (git, node, python, a compiler, tmux); wave 2: everything else.
        // Each wave is one apk transaction; the lock is released in between, so a login or another apk can run.
        let firstWave = combined.filter { Self.firstWave.contains($0) }
        let secondWave = combined.filter { !Self.firstWave.contains($0) }
        var all = InstallOutcome()
        let waves = [firstWave, secondWave].filter { !$0.isEmpty }
        for (index, wave) in waves.enumerated() {
            let isFirst = wave == firstWave
            let step = waves.count > 1 ? "Bước \(index + 1)/\(waves.count) · " : ""
            phase = .installing(step + (isFirst ? "Công cụ chính (git, python, trình biên dịch…)" : "Công cụ bổ sung"))
            progress = Double(index) / Double(waves.count)
            let outcome = await install(wave, alpine: alpine, groupIndex: index, groupCount: waves.count)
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
        await postSetup(alpine: alpine)
        lastCheck = Date()
        progress = 1
        if anyFailure == nil && !nodeReady { anyFailure = AlpineNodeCompat.shared.summary }
        if let failure = anyFailure {
            phase = .failed(failure)
        } else {
            phase = .finished
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastOKKey)
            UserDefaults.standard.set(profile.rawValue, forKey: Keys.lastProfile)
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

    /// Debian / Ubuntu extras of the base group: what an agent reaches for and a cloud image may not have.
    nonisolated static let aptExtras = ["sudo", "procps", "psmisc", "lsof", "iproute2", "iputils-ping"]

    private var usesApt: Bool { VirtualMachineService.shared.terminalDistro.family != .alpine && AlpineRuntimeService.shared.usesVM }

    /// The groups of the chosen profile, with the packages this system's package manager needs.
    private var systemGroups: [AlpineToolGroup] {
        guard usesApt else { return activeGroups }
        return activeGroups.map { group in
            guard group.id == "base" else { return group }
            return AlpineToolGroup(id: group.id, viTitle: group.viTitle, enTitle: group.enTitle,
                                   packages: group.packages + Self.aptExtras, minProfile: group.minProfile)
        }
    }

    /// Installed first, in their own transaction.
    static let firstWave: Set<String> = [
        "sudo",
        "bash", "curl", "ca-certificates", "git", "openssh-client", "ripgrep", "jq", "make", "tmux", "socat",
        "util-linux-misc", "python3", "py3-pip", "npm", "build-base", "nano", "less", "tar", "unzip",
    ]

    /// Packages that pull in `nodejs` as a dependency.
    private static let nodeDependentPackages: Set<String> = ["npm", "yarn", "nodejs-dev", "typescript"]

    private func missingByGroup(alpine: AlpineRuntimeService, nodeReady: Bool) async -> [String: [String]] {
        let release = await alpineRelease(alpine: alpine)
        let skip = Set(loadUnavailable(release: release))
        unavailablePackages = Array(skip).sorted()
        let groups = systemGroups
        let wanted = Array(Set(groups.flatMap { $0.packages })).filter { !skip.contains($0) }.sorted()
        let installed = await installedSet(of: wanted, alpine: alpine)
        var result: [String: [String]] = [:]
        for group in groups {
            result[group.id] = group.packages.filter { !skip.contains($0) && !installed.contains($0) }
        }
        if !nodeReady {
            // Installing these would drag Alpine's crashing `nodejs` back in; wait until Node itself runs.
            result["node"] = []
            result["devtools"] = (result["devtools"] ?? []).filter { !Self.nodeDependentPackages.contains($0) }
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

    private func installedSet(of packages: [String], alpine: AlpineRuntimeService) async -> Set<String> {
        var found = Set<String>()
        var index = 0
        let chunk = 60
        while index < packages.count {
            let slice = Array(packages[index..<min(index + chunk, packages.count)])
            index += chunk
            let r = await alpine.exec("apk info -e " + slice.joined(separator: " ") + " 2>/dev/null; true",
                                      cwd: "/", timeout: 90, maxBytes: 16 * 1024)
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

    private func install(_ packages: [String], alpine: AlpineRuntimeService, groupIndex: Int, groupCount: Int) async -> InstallOutcome {
        var remaining = packages
        var outcome = InstallOutcome()
        for _ in 0..<6 {
            if remaining.isEmpty { break }
            var tail = ""
            let slow = AlpineRuntimeService.shared.usesVM && VirtualMachineService.shared.runningWithoutJIT
            let command = (slow ? "nice -n 19 " : "") + "apk --wait 300 add --no-cache --no-progress " + remaining.joined(separator: " ")
            packageProgress = PackageProgress()
            parsing = PackageProgress()
            let result = await alpine.exec(command, cwd: "/", timeout: 3 * 3600, maxBytes: 4096) { [weak self] bytes in
                let text = String(decoding: bytes, as: UTF8.self)
                tail = String((tail + text).suffix(8000))
                self?.consume(text, groupIndex: groupIndex, groupCount: groupCount)
            }
            flushLog()
            if result.exitCode == 0 { return outcome }

            let missing = Self.parseUnavailable(in: tail).filter { remaining.contains($0) }
            if !missing.isEmpty {
                outcome.unavailable += missing
                remaining.removeAll { missing.contains($0) }
                continue
            }
            let lowered = tail.lowercased()
            if lowered.contains("apt update failed") {
                outcome.error = "apt update lỗi: " + (Self.firstErrorLine(in: tail) ?? "xem nhật ký cài đặt")
                outcome.networkProblem = true
            } else if lowered.contains("network error") || lowered.contains("temporary error") || lowered.contains("could not resolve")
                || lowered.contains("dns") || lowered.contains("operation timed out") {
                outcome.error = "Mất kết nối mạng khi cài gói"
                outcome.networkProblem = true
            } else if result.timedOut {
                outcome.error = "Cài gói quá lâu (quá giờ cho phép)"
            } else {
                outcome.error = Self.firstErrorLine(in: tail) ?? "apk add lỗi (mã \(result.exitCode))"
            }
            return outcome
        }
        return outcome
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
        guard Date().timeIntervalSince(lastPublish) >= 0.25 else { return }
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

    /// "  foo (no such package):" lines of an apk error.
    nonisolated static func parseUnavailable(in text: String) -> [String] {
        var result: [String] = []
        for line in text.components(separatedBy: .newlines) {
            guard let range = line.range(of: " (no such package)") else { continue }
            let name = line[line.startIndex..<range.lowerBound].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { result.append(name) }
        }
        return result
    }

    nonisolated static func firstErrorLine(in text: String) -> String? {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("E:") || $0.hasPrefix("ERROR") }
            .map { String($0.prefix(160)) }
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
