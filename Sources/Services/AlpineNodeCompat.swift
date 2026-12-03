import Foundation

/// Keeps a working `node` inside the Alpine (iSH) emulator.
///
/// Alpine 3.19 / 3.20 ship Node 20.15+, which dies with "Illegal instruction" (SIGILL, exit code 132) under the iSH
/// x86 emulator (iSH wiki, "iSH Alpine Release Issues"). Node 20.8.1 from Alpine 3.18 together with ICU 73 runs there,
/// so when the smoke test fails Cityiscoding replaces the crashing build with exactly that pinned set and tests again.
/// Everything that needs Node (extension host, npm, yarn) goes through `ensureNode()` first.
@MainActor
public final class AlpineNodeCompat: ObservableObject {
    public static let shared = AlpineNodeCompat()

    public enum State: Equatable {
        case unknown
        case checking
        case installing
        /// Node is missing or crashes and the repair has not been allowed yet (for example: waiting for Wi-Fi).
        case needsRepair(String)
        case ready(String)
        case broken(String)
    }

    @Published public private(set) var state: State = .unknown
    /// Progress line shown while installing.
    @Published public private(set) var detail: String = ""

    private var running: Task<Bool, Never>?
    private var lastFailure: Date?
    private static let verifiedKey = "3012.alpine.node.verified"
    private static let failedAtKey = "3012.alpine.node.failedAt"
    private static let failReasonKey = "3012.alpine.node.failReason"
    /// After a failed repair the automatic attempts (app launch) wait this long; explicit user actions never wait.
    private static let cooldown: TimeInterval = 1800

    private init() {
        lastFailure = UserDefaults.standard.object(forKey: Self.failedAtKey) as? Date
    }

    public var isReady: Bool {
        if case .ready = state { return true }
        return false
    }

    public var isWorking: Bool {
        switch state {
        case .checking, .installing: return true
        default: return false
        }
    }

    public var needsRepair: Bool {
        if case .needsRepair = state { return true }
        return false
    }

    public var isBroken: Bool {
        if case .broken = state { return true }
        return false
    }

    /// One line for the UI.
    public var summary: String {
        switch state {
        case .unknown: return ""
        case .checking: return "Đang kiểm tra Node.js trong Alpine…"
        case .installing: return detail.isEmpty ? "Đang cài Node.js tương thích với iSH…" : detail
        case .needsRepair(let reason): return reason
        case .ready(let version): return "Node.js \(version) hoạt động"
        case .broken(let reason): return reason
        }
    }

    // MARK: - Entry points

    /// True when `node` runs inside Alpine. Concurrent callers share one run.
    /// - `force`: test again even if these exact packages passed before.
    /// - `userInitiated`: the user asked for this (extension start, repair button), so a recent failure does not block it.
    /// - `allowInstall == false`: only the (local) test is done, nothing is downloaded.
    @discardableResult
    public func ensureNode(force: Bool = false, userInitiated: Bool = false, allowInstall: Bool = true) async -> Bool {
        if let current = running {
            let ok = await current.value
            if ok || !allowInstall { return ok }
            guard case .needsRepair = state else { return false }
        }
        if !force {
            if isReady { return true }
            if !userInitiated, let last = lastFailure, Date().timeIntervalSince(last) < Self.cooldown {
                if !isBroken {
                    state = .broken(UserDefaults.standard.string(forKey: Self.failReasonKey) ?? "Lần sửa Node.js trước đó thất bại.")
                }
                return false
            }
        }
        let task = Task { @MainActor in await self.perform(force: force, allowInstall: allowInstall) }
        running = task
        let ok = await task.value
        running = nil
        return ok
    }

    /// Another machine: its Node has not been looked at.
    public func forgetMachine() {
        guard !isWorking else { return }
        state = .unknown
        detail = ""
        lastFailure = nil
        UserDefaults.standard.removeObject(forKey: Self.verifiedKey)
    }

    /// Forget the "verified" mark (for example after the extension host died with SIGILL) so the next start tests again.
    public func invalidate() {
        UserDefaults.standard.removeObject(forKey: Self.verifiedKey)
        if !isWorking { state = .unknown }
    }

    // MARK: - Work

    private func perform(force: Bool, allowInstall: Bool) async -> Bool {
        let alpine = AlpineRuntimeService.shared
        guard alpine.isAvailable else { return fail("Bản build này không kèm Alpine nên không chạy được Node.js.") }
        state = .checking
        detail = ""
        guard await alpine.prepare() else { return fail("Không khởi động được Alpine.") }
        let family = VirtualMachineService.shared.terminalDistro.family
        if alpine.usesVM, family == .openwrt {
            return fail("OpenWrt không có gói Node.js: extension và agent cần Node không chạy trên máy ảo này.")
        }

        // Debian 11 only ships Node 12: put the official Node.js 22 in place before testing what is there.
        if alpine.usesVM, allowInstall, VirtualMachineService.shared.terminalDistro.family != .alpine {
            detail = "Đang kiểm tra phiên bản Node.js…"
            _ = await runApk("[ ! -x /usr/local/sbin/cityiscoding-node-lts ] || /usr/local/sbin/cityiscoding-node-lts 2>&1", alpine: alpine)
        }

        let before = await installedFingerprint(alpine)
        let defaults = UserDefaults.standard
        if !force, !before.isEmpty, defaults.string(forKey: Self.verifiedKey) == before {
            // The very same packages passed the smoke test before.
            state = .ready(Self.versionLabel(from: before))
            return true
        }

        let first = await probe(alpine)
        if case .ok(let version) = first {
            markReady(version: version, fingerprint: before)
            return true
        }
        guard allowInstall else {
            state = .needsRepair("Node.js cần được sửa (\(first.shortReason)).")
            return false
        }

        let release = await alpineRelease(alpine)
        state = .installing

        if alpine.usesVM || !Self.needsPinnedBuild(release: release) {
            // Real Alpine in the VM, or older Alpine on iSH: the stock package runs fine, it is only missing.
            guard case .missing = first else {
                return fail("Node.js lỗi trên Alpine \(release) (\(first.shortReason)).")
            }
            detail = "Đang cài Node.js…"
            let install: String
            if !alpine.usesVM {
                install = "apk add --no-cache --no-progress nodejs 2>&1"
            } else if family == .void {
                install = "xbps-install -Sy nodejs 2>&1"
            } else {
                install = "apk add --no-cache --no-progress nodejs npm 2>&1"
            }
            _ = await runApk(install, alpine: alpine)
            let again = await probe(alpine)
            if case .ok(let version) = again {
                markReady(version: version, fingerprint: await installedFingerprint(alpine))
                AlpineProvisioner.shared.invalidate()
                return true
            }
            return fail("Không cài được Node.js (\(again.shortReason)).")
        }

        // Already on the pinned build and it still fails: installing the same files again cannot help.
        if before.contains("nodejs-current-20.8.1") {
            return fail("Node.js 20.8.1 vẫn không chạy được trong emulator (\(first.shortReason)).")
        }

        if !before.isEmpty {
            detail = "Đang gỡ bản Node.js gây lỗi…"
            _ = await runApk(Self.removeScript, alpine: alpine)
        }

        var failure = "Không cài được Node.js tương thích."
        for withAda in [true, false] {
            detail = "Đang cài Node.js 20.8.1 (bản tương thích iSH)…"
            let output = await runApk(Self.pinnedInstallScript(withAda: withAda), alpine: alpine)
            let exitCode = Self.apkExitCode(in: output)
            let result = await probe(alpine)
            if case .ok(let version) = result {
                markReady(version: version, fingerprint: await installedFingerprint(alpine))
                AlpineProvisioner.shared.invalidate()
                return true
            }
            if exitCode == 0 {
                failure = "Đã cài Node.js 20.8.1 nhưng vẫn không chạy được (\(result.shortReason))."
                break
            }
            failure = Self.apkFailureSummary(output)
        }
        return fail(failure)
    }

    private func markReady(version: String, fingerprint: String) {
        state = .ready(version.hasPrefix("v") ? String(version.dropFirst()) : version)
        detail = ""
        lastFailure = nil
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.failedAtKey)
        defaults.removeObject(forKey: Self.failReasonKey)
        if !fingerprint.isEmpty {
            defaults.set(fingerprint, forKey: Self.verifiedKey)
        }
    }

    private func fail(_ reason: String) -> Bool {
        state = .broken(reason)
        detail = reason
        let now = Date()
        lastFailure = now
        UserDefaults.standard.set(now, forKey: Self.failedAtKey)
        UserDefaults.standard.set(reason, forKey: Self.failReasonKey)
        return false
    }

    private func runApk(_ script: String, alpine: AlpineRuntimeService) async -> String {
        let result = await alpine.exec(script, cwd: "/", timeout: 1800, maxBytes: 16 * 1024) { [weak self] bytes in
            let text = String(decoding: bytes, as: UTF8.self)
            let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            if let line = lines.last(where: { line in
                ["(", "fetch", "Cityiscoding:", "Get:", "Setting up ", "Unpacking "].contains { line.hasPrefix($0) }
            }) {
                self?.detail = line.hasPrefix("Cityiscoding:") ? line : "Node.js: " + line
            }
        }
        return result.output
    }

    private func installedFingerprint(_ alpine: AlpineRuntimeService) async -> String {
        let command = #"apk info -v 2>/dev/null | grep -E '^(nodejs|nodejs-current|icu-libs|ada-libs)-[0-9]' | sort | tr '\n' ' '"#
        let result = await alpine.exec(command, cwd: "/", timeout: 60, maxBytes: 2048)
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func alpineRelease(_ alpine: AlpineRuntimeService) async -> String {
        let result = await alpine.exec("cat /etc/alpine-release 2>/dev/null", cwd: "/", timeout: 20, maxBytes: 256)
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func probe(_ alpine: AlpineRuntimeService) async -> Probe {
        let result = await alpine.exec(Self.probeScript, cwd: "/", timeout: 240, maxBytes: 8 * 1024)
        if result.timedOut { return .failed("node không phản hồi (quá thời gian)") }
        return Self.parseProbe(result.output)
    }

    // MARK: - Scripts and parsing

    enum Probe: Equatable {
        case ok(String)
        case missing
        case crashed(Int)
        case failed(String)

        var shortReason: String {
            switch self {
            case .ok: return "ổn"
            case .missing: return "chưa cài"
            case .crashed(let code):
                return code == 132 ? "SIGILL / Illegal instruction, exit 132" : "tiến trình bị dừng, exit \(code)"
            case .failed(let text):
                let cleaned = text.replacingOccurrences(of: "\n", with: " ")
                return String(cleaned.prefix(120))
            }
        }
    }

    /// Exercises the pieces the extension host relies on (fs/path/os, ICU, regex, JSON), then OpenSSL separately.
    private static let probeScript = #"""
    if ! command -v node >/dev/null 2>&1; then echo "__NODE_MISSING__"; exit 0; fi
    OUT=$(node -e "const fs=require('fs'),p=require('path'),o=require('os');const d=new Intl.DateTimeFormat('en-US').format(new Date(0));const r=JSON.stringify([1,2,3].map(x=>x*2)).length+/a+b/.exec('caab')[0].length+p.join('a','b').length+o.platform().length+String(fs.existsSync('/')).length;process.stdout.write('3012-node-ok '+process.version+' '+d+' '+r)" 2>&1)
    RC=$?
    echo "__NODE_RC__:$RC"
    printf '%s\n' "$OUT" | tail -n 4
    """#

    private static let removeScript = #"""
    apk del -r nodejs nodejs-lts nodejs-current >/dev/null 2>&1 || apk del nodejs nodejs-current >/dev/null 2>&1
    true
    """#

    /// Node 20.8.1 + ICU 73 (+ the matching ada-libs) from the Alpine 3.18 repositories (the workaround from the iSH wiki).
    private static func pinnedInstallScript(withAda: Bool) -> String {
        let ada = withAda ? " ada-libs=2.5.1-r0" : ""
        return #"""
        R="$(sed -nE 's#^(https?://[^/]+/alpine)/.*#\1#p' /etc/apk/repositories | head -n 1)"
        [ -n "$R" ] || R=https://dl-cdn.alpinelinux.org/alpine
        R="$R/v3.18"
        apk add --no-cache --no-progress icu-libs=73.2-r2 icu-data-en=73.2-r2\#(ada) nodejs-current=20.8.1-r0 --repository="$R/community" --repository="$R/main" 2>&1
        echo "__APK_RC__:$?"
        """#
    }

    nonisolated static func parseProbe(_ text: String) -> Probe {
        if text.contains("__NODE_MISSING__") { return .missing }
        var code = -1
        if let range = text.range(of: "__NODE_RC__:") {
            let digits = text[range.upperBound...].prefix { $0.isNumber }
            code = Int(digits) ?? -1
        }
        if code == 0, let marker = text.range(of: "3012-node-ok ") {
            let version = text[marker.upperBound...].prefix { !$0.isWhitespace }
            return .ok(String(version))
        }
        if code >= 128 { return .crashed(code) }
        let tail = text.components(separatedBy: "__NODE_RC__:").last ?? text
        return .failed(tail.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    nonisolated static func apkExitCode(in output: String) -> Int {
        guard let range = output.range(of: "__APK_RC__:", options: .backwards) else { return -1 }
        let digits = output[range.upperBound...].prefix { $0.isNumber }
        return Int(digits) ?? -1
    }

    nonisolated static func apkFailureSummary(_ output: String) -> String {
        let lines = output.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("__APK_RC__") }
        if let error = lines.first(where: { $0.hasPrefix("ERROR") }) { return String(error.prefix(160)) }
        return String((lines.last ?? "apk add lỗi").prefix(160))
    }

    /// Alpine 3.19 and newer need the pinned build; 3.18 and older run the stock package.
    nonisolated static func needsPinnedBuild(release: String) -> Bool {
        let parts = release.split(separator: ".")
        guard parts.count >= 2, parts[0] == "3", let minor = Int(parts[1]) else { return true }
        return minor >= 19
    }

    /// "nodejs-current-20.8.1-r0 icu-libs-73.2-r2" -> "20.8.1"
    nonisolated static func versionLabel(from fingerprint: String) -> String {
        for token in fingerprint.split(separator: " ") {
            for prefix in ["nodejs-current-", "nodejs-"] where token.hasPrefix(prefix) {
                let rest = token.dropFirst(prefix.count)
                if let first = rest.first, first.isNumber {
                    return String(rest.split(separator: "-").first ?? rest)
                }
            }
        }
        return ""
    }
}
