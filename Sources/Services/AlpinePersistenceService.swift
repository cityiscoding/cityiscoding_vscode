import Darwin
import Foundation
import SQLite3
import UIKit

// MARK: - Durable storage for the Alpine terminal

/// Makes sure everything the Alpine terminal wrote is really on the device's flash, and that the terminal tabs come
/// back after iOS kills the app. The approach follows UTM (`VMSessionState.didEnterBackground`): when the app is about
/// to be suspended, take a background task, commit everything, then let iOS freeze the process.
///
/// What lives where (checked against the iSH sources this runtime is built from):
///  • Files: the emulator writes straight into `<Alpine folder>/data/…` (a plain host folder). Nothing is cached in RAM
///    and no tmpfs is mounted, so `/root`, `/usr`, `/tmp`… are all on disk.
///  • Metadata (owners / modes): SQLite `meta.db` next to `data/` in WAL mode; SQLite fsyncs every commit.
///  • RAM only: running processes, `/proc`, `/dev` (virtual). A process cannot outlive the app — that is why the tabs,
///    their folders and their output are saved and re-opened instead (UTM's "suspend / resume", without a VM image).
///  • Gaps in the emulator that this service closes: the guest `sync` syscall is a stub (dirty pages wait in the iOS
///    page cache), and the SQLite write-ahead log is only folded into `meta.db` when it grows, so `meta.db` alone can be
///    stale when the folder is copied, backed up or moved to a re-signed copy of the app.
@MainActor
public final class AlpinePersistenceService: ObservableObject {
    public static let shared = AlpinePersistenceService()

    public struct Usage: Equatable {
        public var dataBytes: Int64
        public var metaBytes: Int64
        public var walBytes: Int64
        public var fileCount: Int
        public var partial: Bool
        public var volumeFree: Int64?
        public var volumeTotal: Int64?
    }

    struct FlushOutcome: Sendable {
        var ok: Bool
        var note: String
    }

    @Published public private(set) var usage: Usage?
    @Published public private(set) var isMeasuring = false
    @Published public private(set) var isSaving = false
    @Published public private(set) var lastSaved: Date?
    @Published public private(set) var lastNote: String = ""
    /// Re-open the terminal tabs (folder + previous output) after the app was closed.
    @Published public var restoreSessions: Bool {
        didSet {
            UserDefaults.standard.set(restoreSessions, forKey: Self.restoreKey)
            if !restoreSessions { AlpineTerminalStateStore.clear() }
        }
    }

    private static let restoreKey = "3012.alpine.terminal.restore"
    private var started = false
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []
    private var lastLifecycleSave = Date.distantPast
    private var inFlight = 0

    private init() {
        restoreSessions = (UserDefaults.standard.object(forKey: Self.restoreKey) as? Bool) ?? true
    }

    private var metaPath: String {
        AlpineStorage.shared.rootDirectory.appendingPathComponent("meta.db").path
    }

    // MARK: - Lifecycle hooks

    /// Called once the emulated kernel is up (the storage location cannot change after that).
    public func start() {
        guard !started else { return }
        started = true
        let center = NotificationCenter.default
        let hooks: [(Notification.Name, String)] = [
            (UIApplication.willResignActiveNotification, "resign"),
            (UIApplication.didEnterBackgroundNotification, "background"),
            (UIApplication.didReceiveMemoryWarningNotification, "memory")
        ]
        for (name, reason) in hooks {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.lifecycle(reason) }
            }
            observers.append(token)
        }
        // The process is about to die: no time to hop to another thread, flush on the spot with the path captured now.
        let path = metaPath
        let terminate = center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            _ = AlpinePersistenceService.flushToDisk(metaPath: path)
        }
        observers.append(terminate)

        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.periodicTick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func lifecycle(_ reason: String) {
        guard AlpineRuntimeService.shared.state == .ready else { return }
        // Control Center, call banners and similar trigger "resign" repeatedly; do not hammer the disk for them.
        if reason == "resign", Date().timeIntervalSince(lastLifecycleSave) < 5 { return }
        lastLifecycleSave = Date()
        Task { @MainActor in _ = await self.saveNow(reason: reason) }
    }

    private func periodicTick() {
        guard AlpineRuntimeService.shared.state == .ready else { return }
        let alpine = AlpineRuntimeService.shared
        let active = UIApplication.shared.applicationState == .active
        guard active || alpine.activeProcessCount > 0 else { return }
        Task { @MainActor in _ = await self.saveNow(reason: "periodic") }
    }

    // MARK: - Saving

    /// Saves the terminal tabs, folds the SQLite log into meta.db and asks the OS to push dirty pages to flash.
    /// Holds a background task while it works so it also finishes when the app is being suspended.
    @discardableResult
    public func saveNow(reason: String) async -> Bool {
        // Periodic / resign saves wait their turn; background, memory-warning and manual saves always run, because
        // iOS may freeze the process right after them.
        if inFlight > 0, reason == "periodic" || reason == "resign" { return false }
        inFlight += 1
        isSaving = true
        let app = UIApplication.shared
        var task: UIBackgroundTaskIdentifier = .invalid
        task = app.beginBackgroundTask(withName: "3012.alpine.save") {
            app.endBackgroundTask(task)
            task = .invalid
        }
        AlpineTerminalManager.shared.persistSessions()
        let path = metaPath
        let outcome = await Task.detached(priority: .userInitiated) {
            AlpinePersistenceService.flushToDisk(metaPath: path)
        }.value
        UserDefaults.standard.synchronize()
        lastSaved = Date()
        lastNote = outcome.note
        inFlight -= 1
        isSaving = inFlight > 0
        if task != .invalid {
            app.endBackgroundTask(task)
            task = .invalid
        }
        return outcome.ok
    }

    /// Blocking part of a save; safe from any thread. A PASSIVE checkpoint never waits for the emulator's own
    /// connection (it only copies what it can without blocking readers or writers), so it cannot stall the kernel.
    /// iSH links the system libsqlite3, the same copy used here, so opening a second connection is safe.
    nonisolated static func flushToDisk(metaPath: String) -> FlushOutcome {
        var ok = true
        var note = ""
        if FileManager.default.fileExists(atPath: metaPath) {
            var db: OpaquePointer?
            let opened = sqlite3_open_v2(metaPath, &db, SQLITE_OPEN_READWRITE, nil)
            if opened == SQLITE_OK, let handle = db {
                sqlite3_busy_timeout(handle, 120)
                var logFrames: Int32 = 0
                var doneFrames: Int32 = 0
                let rc = sqlite3_wal_checkpoint_v2(handle, nil, SQLITE_CHECKPOINT_PASSIVE, &logFrames, &doneFrames)
                if rc == SQLITE_OK {
                    note = logFrames == doneFrames ? "meta.db up to date" : "meta.db \(doneFrames)/\(logFrames)"
                } else if rc == SQLITE_BUSY {
                    note = "meta.db busy"
                } else {
                    ok = false
                    note = "checkpoint error \(rc)"
                }
            } else {
                ok = false
                note = "open meta.db error \(opened)"
            }
            if let handle = db { sqlite3_close(handle) }
        }
        Darwin.sync()
        return FlushOutcome(ok: ok, note: note)
    }

    // MARK: - Disk usage (for the storage sheet)

    public func refreshUsage() async {
        guard !isMeasuring else { return }
        isMeasuring = true
        let root = AlpineStorage.shared.rootDirectory
        let result = await Task.detached(priority: .utility) {
            AlpinePersistenceService.measure(root: root)
        }.value
        usage = result
        isMeasuring = false
    }

    nonisolated static func measure(root: URL) -> Usage {
        let fm = FileManager.default
        func fileSize(_ name: String) -> Int64 {
            let attrs = try? fm.attributesOfItem(atPath: root.appendingPathComponent(name).path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        let data = root.appendingPathComponent("data", isDirectory: true)
        let keys: [URLResourceKey] = [.fileAllocatedSizeKey, .isRegularFileKey]
        var total: Int64 = 0
        var count = 0
        var partial = false
        let started = Date()
        if let walker = fm.enumerator(at: data, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in true }) {
            while let item = walker.nextObject() as? URL {
                count += 1
                if let values = try? item.resourceValues(forKeys: Set(keys)), values.isRegularFile == true {
                    total += Int64(values.fileAllocatedSize ?? 0)
                }
                if count % 2000 == 0, Date().timeIntervalSince(started) > 12 {
                    partial = true
                    break
                }
            }
        }
        var free: Int64?
        var capacity: Int64?
        if let values = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]) {
            free = values.volumeAvailableCapacityForImportantUsage
            if let cap = values.volumeTotalCapacity { capacity = Int64(cap) }
        }
        return Usage(
            dataBytes: total,
            metaBytes: fileSize("meta.db"),
            walBytes: fileSize("meta.db-wal"),
            fileCount: count,
            partial: partial,
            volumeFree: free,
            volumeTotal: capacity
        )
    }
}

// MARK: - Saved terminal tabs ("resume" for the terminal)

struct SavedTerminalSession: Codable, Equatable {
    var title: String
    var cwd: String
    var transcript: String
}

struct SavedTerminalState: Codable {
    var savedAt: Date
    var selected: Int?
    var sessions: [SavedTerminalSession]
}

/// JSON file in Application Support (written atomically, so a kill in the middle never leaves a half file).
enum AlpineTerminalStateStore {
    static var fileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("3012", isDirectory: true)
            .appendingPathComponent("terminal-sessions.json")
    }

    static func load() -> SavedTerminalState? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(SavedTerminalState.self, from: data)
    }

    static func save(_ state: SavedTerminalState) {
        let url = fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: [.atomic])
    }

    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

// MARK: - Small guest-side fixes installed after boot (no Runtime rebuild needed)

@MainActor
enum AlpineShims {
    private static let freeMarker = "3012-shim-free v1"

    /// BusyBox `free` reads sysinfo(2); on iOS iSH leaves almost all of that struct empty ("TODO: everything else" in
    /// its sources), so `free -h` printed nonsense such as 21 / 21 / 0. /proc/meminfo is filled in from the host, so a
    /// tiny wrapper that parses it restores a meaningful table. Other options fall through to the real applet.
    static func installIfNeeded() async {
        let command = #"""
        if ! grep -q '\#(freeMarker)' /usr/local/bin/free 2>/dev/null; then
        mkdir -p /usr/local/bin
        cat > /usr/local/bin/free <<'3012_FREE_EOF'
        #!/bin/sh
        # \#(freeMarker)
        unit=k; human=0
        for a in "$@"; do
          case "$a" in
            -b) unit=b ;; -k) unit=k ;; -m) unit=m ;; -g) unit=g ;; -h) human=1 ;;
            *) exec /bin/busybox free "$@" ;;
          esac
        done
        [ -r /proc/meminfo ] || exec /bin/busybox free "$@"
        awk -v unit="$unit" -v human="$human" '
        function conv(kb) {
          if (human) {
            if (kb >= 1048576) return sprintf("%.1fG", kb / 1048576)
            if (kb >= 1024) return sprintf("%.1fM", kb / 1024)
            return sprintf("%dK", kb)
          }
          if (unit == "b") return sprintf("%.0f", kb * 1024)
          if (unit == "m") return sprintf("%.0f", kb / 1024)
          if (unit == "g") return sprintf("%.0f", kb / 1048576)
          return sprintf("%d", kb)
        }
        /^MemTotal:/ { total = $2 * 1000 / 1024 }
        /^MemFree:/ { free = $2 * 1000 / 1024 }
        END {
          used = total - free; if (used < 0) used = 0
          printf "%14s %11s %11s %11s %11s %11s\n", "total", "used", "free", "shared", "buff/cache", "available"
          printf "%-7s%7s %11s %11s %11s %11s %11s\n", "Mem:", conv(total), conv(used), conv(free), conv(0), conv(0), conv(free)
          printf "%-7s%7s %11s %11s\n", "Swap:", conv(0), conv(0), conv(0)
        }' /proc/meminfo
        3012_FREE_EOF
        chmod 755 /usr/local/bin/free
        fi
        """#
        _ = await AlpineRuntimeService.shared.exec(command, cwd: "/", timeout: 30)
        // `claude` wrapper: installs the npm package on first use, explains the iSH limit, offers `claude setup`.
        _ = await AlpineRuntimeService.shared.exec(ClaudeAlpineConfigService.shimInstallCommand, cwd: "/", timeout: 30)
    }
}
