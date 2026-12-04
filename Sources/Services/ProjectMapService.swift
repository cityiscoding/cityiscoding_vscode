import Foundation

/// A compact, always-current map of the open project for the agent (graphify-style, built natively on the device):
/// every source file with its top-level symbols (types, functions, classes…), so a model can find where to edit
/// without being sent whole files or guessing.
///
/// Large projects stay responsive: the scan runs off the main thread, skips dependency/build folders, caps the file
/// count and size, has a time budget per pass and is incremental (only files whose size/date changed are re-read).
/// It refreshes before an agent request (at most every 20 s) and after agent edits. The map is also written to
/// `.cityiscoding/PROJECT_MAP.md` for CLI agents (Claude Code, Copilot CLI).
/// With the terminal VM running, graphify keeps `graphify-out/graph.json` current without the user: it is installed
/// and built the first time, and `graphify update` (AST only, no LLM) runs once edits by any agent or the editor have
/// settled. Each request then gets the graph's nodes that match it, with file and line (`GraphContext`).
@MainActor
public final class ProjectMapService: ObservableObject {
    public static let shared = ProjectMapService()

    public struct Entry: Codable {
        var size: Int
        var mtime: Double
        var symbols: [String]
    }

    @Published public private(set) var building = false
    @Published public private(set) var fileCount = 0
    @Published public private(set) var lastBuilt: Date?
    @Published public private(set) var note = ""
    @Published public var autoGraphify: Bool = UserDefaults.standard.object(forKey: "3012.map.autoGraphify") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoGraphify, forKey: "3012.map.autoGraphify") }
    }

    private var root: URL?
    private var entries: [String: Entry] = [:]
    private var lastCheck = Date.distantPast
    private var graphifyWork: Task<Void, Never>?
    private var graphifyRunning = false
    /// The run going on is `installGraphifyIfNeeded` installing graphify (minutes on a new VM).
    private var graphifyInstalling = false
    /// Last failed automatic graphify run: automatic runs wait 6 h after it (the /graphify command does not).
    private var graphifyFailedAt = Date.distantPast
    private var graph: GraphContext.Graph?
    private var graphStamp: Date?
    /// Device time the last successful run started: files older than that are in the graph even if the VM clock differs.
    private var graphRunStartedAt = Date.distantPast

    nonisolated static let maxFiles = 6000
    nonisolated static let skippedFolders: Set<String> = [
        ".git", "node_modules", ".build", "build", "dist", "out", "DerivedData", "Pods", "Carthage", ".next", ".nuxt",
        "vendor", "venv", ".venv", "__pycache__", ".gradle", "target", ".idea", ".vscode", "coverage", ".cache",
        ".cityiscoding", "graphify-out", ".swiftpm", "bin", "obj"
    ]

    private init() {}

    private var cacheURL: URL? {
        guard let root else { return nil }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("3012/project-maps", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = String(root.standardizedFileURL.path.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }, radix: 16)
        return dir.appendingPathComponent(key + ".json")
    }

    /// After a memory warning (iOS ends background apps for memory first): the parsed graph is dropped and read
    /// again from graph.json by the next `ensureFresh`, before a request needs it.
    public func releaseMemory() {
        graph = nil
        graphStamp = nil
    }

    /// Brings the map up to date (cheap when nothing changed). `force` skips the 20 s throttle.
    public func ensureFresh(root newRoot: URL, force: Bool = false) async {
        if root != newRoot {
            root = newRoot
            entries = [:]
            graph = nil
            graphStamp = nil
            graphRunStartedAt = .distantPast
            if let url = cacheURL, let data = try? Data(contentsOf: url),
               let cached = try? JSONDecoder().decode([String: Entry].self, from: data) {
                entries = cached
            }
            lastCheck = .distantPast
        }
        await refreshGraph()
        guard !building, force || Date().timeIntervalSince(lastCheck) > 20 else { return }
        lastCheck = Date()
        building = true
        let previous = entries
        let scanRoot = newRoot
        let result = await Task.detached(priority: .utility) { () -> ([String: Entry], Bool) in
            Self.scan(root: scanRoot, previous: previous, budget: 4.0)
        }.value
        building = false
        guard root == scanRoot else { return }
        let changed = result.1 || result.0.count != previous.count
        entries = result.0
        fileCount = entries.count
        lastBuilt = Date()
        if changed {
            if let url = cacheURL, let data = try? JSONEncoder().encode(entries) { try? data.write(to: url, options: .atomic) }
            writeMarkdown()
        }
        // No graph yet, or the code changed outside an agent turn (the user's terminal, git pull…).
        if graphIsStale, graphifyWork == nil { scheduleGraphify(after: 5) }
    }

    /// Marks the map stale after edits (any agent, the editor) and updates graphify's graph once the edits settle.
    public func noteEdited() {
        lastCheck = .distantPast
        scheduleGraphify(after: 12)
    }

    private func scheduleGraphify(after seconds: UInt64) {
        guard autoGraphify, root != nil else { return }
        graphifyWork?.cancel()
        graphifyWork = Task { @MainActor in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await self.updateGraphIfStale()
            if !Task.isCancelled { self.graphifyWork = nil }
        }
    }

    /// Source files graphify reads as code (its AST pass); notes and config edits do not make the graph stale.
    nonisolated static let graphIgnoredExtensions: Set<String> = ["md", "json", "yml", "yaml", "toml", "html", "htm", "css", "scss", "sql"]

    /// No graph, or a code file newer than graph.json.
    private var graphIsStale: Bool {
        guard autoGraphify, !entries.isEmpty else { return false }
        let built = max(graphStamp?.timeIntervalSince1970 ?? 0, graphRunStartedAt.timeIntervalSince1970)
        return entries.contains { path, entry in
            entry.mtime > built && !Self.graphIgnoredExtensions.contains((path as NSString).pathExtension.lowercased())
        }
    }

    /// Runs `graphify update` in the VM when the graph is stale; only while the VM is already running (never boots it).
    private func updateGraphIfStale() async {
        guard autoGraphify, let root, VMGuestSSH.shared.isConnected,
              Date().timeIntervalSince(graphifyFailedAt) > 6 * 3600 else { return }
        // Edits made while a run is going: look again when it is done.
        if graphifyRunning { scheduleGraphify(after: 30); return }
        await ensureFresh(root: root, force: true)
        await refreshGraph()
        guard graphIsStale, self.root == root else { return }
        _ = await runGraphify(automatic: true)
    }

    /// Reloads graph.json when it changed on disk (parsed off the main thread).
    private func refreshGraph() async {
        guard let root else { return }
        let url = root.appendingPathComponent("graphify-out/graph.json")
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let stamp = attributes?[.modificationDate] as? Date, let size = attributes?[.size] as? Int, size < 80_000_000 else {
            graph = nil
            graphStamp = nil
            return
        }
        guard stamp != graphStamp else { return }
        let loaded = await Task.detached(priority: .utility) {
            (try? Data(contentsOf: url, options: .mappedIfSafe)).flatMap { GraphContext.load($0) }
        }.value
        guard self.root == root else { return }
        graph = loaded
        graphStamp = stamp
    }

    // MARK: - Scanning (off the main thread)

    nonisolated static func scan(root: URL, previous: [String: Entry], budget: TimeInterval) -> ([String: Entry], Bool) {
        let fm = FileManager.default
        let start = Date()
        var result: [String: Entry] = [:]
        var changed = false
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else {
            return (previous, false)
        }
        let rootPath = root.standardizedFileURL.path
        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isDirectory == true {
                if skippedFolders.contains(name) || (name.hasPrefix(".") && name != ".claude" && name != ".github") {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard result.count < maxFiles else { break }
            let ext = url.pathExtension.lowercased()
            guard Self.isSource(ext: ext, name: name) else { continue }
            var rel = url.standardizedFileURL.path
            if rel.hasPrefix(rootPath + "/") { rel = String(rel.dropFirst(rootPath.count + 1)) }
            let size = values?.fileSize ?? 0
            let mtime = values?.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let old = previous[rel], old.size == size, old.mtime == mtime {
                result[rel] = old
                continue
            }
            changed = true
            // Over budget: keep listing files, re-read their symbols on the next pass.
            if Date().timeIntervalSince(start) > budget || size > 1_500_000 {
                result[rel] = Entry(size: -1, mtime: 0, symbols: previous[rel]?.symbols ?? [])
                continue
            }
            result[rel] = Entry(size: size, mtime: mtime, symbols: symbols(of: url, ext: ext))
        }
        if previous.keys.contains(where: { result[$0] == nil }) { changed = true }
        return (result, changed)
    }

    nonisolated static let sourceExtensions: Set<String> = [
        "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "cxx", "x", "xm", "py", "js", "jsx", "ts", "tsx", "mjs", "cjs",
        "vue", "svelte", "go", "rs", "java", "kt", "kts", "cs", "php", "rb", "lua", "dart", "scala", "sh", "bash", "zsh",
        "html", "htm", "css", "scss", "sql", "md", "json", "yml", "yaml", "toml", "gradle", "ex", "exs", "zig", "r"
    ]

    nonisolated static func isSource(ext: String, name: String) -> Bool {
        if ["Makefile", "Dockerfile", "Package.swift", "package.json", "Podfile", "Gemfile", "control"].contains(name) { return true }
        return sourceExtensions.contains(ext)
    }


    nonisolated static func symbols(of url: URL, ext: String) -> [String] {
        guard let list = ProjectMapPatterns.all[ext], !list.isEmpty,
              let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let data = handle.readData(ofLength: 200_000)
        guard !data.contains(0), let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return [] }
        let ns = text as NSString
        var found: [String] = []
        var seen: Set<String> = []
        let reserved: Set<String> = ["if", "for", "while", "switch", "return", "else", "catch", "sizeof", "main"]
        for regex in list {
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) where found.count < 40 {
                guard match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound else { continue }
                let symbol = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
                guard !symbol.isEmpty, !reserved.contains(symbol), !seen.contains(symbol) else { continue }
                seen.insert(symbol)
                found.append(symbol)
            }
        }
        return found
    }

    // MARK: - Prompt sections

    /// Folder overview: each top folder with its file count and a few file names (bounded).
    public func overview(maxChars: Int = 1800) -> String {
        guard !entries.isEmpty else { return "" }
        var folders: [String: [String]] = [:]
        for path in entries.keys {
            let parts = path.split(separator: "/")
            let key = parts.count > 2 ? parts.prefix(2).joined(separator: "/") : (parts.count > 1 ? String(parts[0]) : ".")
            folders[key, default: []].append(String(parts.last ?? ""))
        }
        var lines: [String] = []
        var used = 0
        for key in folders.keys.sorted() {
            let files = folders[key]!.sorted()
            let line = "\(key)/ (\(files.count)): " + files.prefix(6).joined(separator: ", ") + (files.count > 6 ? ", …" : "")
            used += line.count + 1
            if used > maxChars { lines.append("…"); break }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    /// The files most related to the request (BM25 over path parts + symbols), with their symbols.
    public func relevant(for prompt: String, limit: Int = 12, maxChars: Int = 2600) -> String {
        guard !entries.isEmpty else { return "" }
        let paths = Array(entries.keys)
        let docs = paths.map { path -> [String] in
            let symbols = entries[path]?.symbols.joined(separator: " ") ?? ""
            let pathText = AgentTextRanker.splitIdentifiers(path)
            return AgentTextRanker.tokens(pathText + " " + pathText + " " + AgentTextRanker.splitIdentifiers(symbols))
        }
        let query = AgentTextRanker.tokens(AgentTextRanker.splitIdentifiers(prompt))
        let scores = AgentTextRanker.bm25(query: query, documents: docs)
        let ranked = zip(paths, scores).filter { $0.1 > 0.8 }.sorted { $0.1 > $1.1 }.prefix(limit)
        var out: [String] = []
        var used = 0
        for (path, _) in ranked {
            let symbols = entries[path]?.symbols.prefix(18).joined(separator: ", ") ?? ""
            let line = symbols.isEmpty ? path : "\(path): \(symbols)"
            used += line.count
            if used > maxChars { break }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }

    /// First words of `promptSection`: the system prompt gives this section more room than other shared context.
    public nonisolated static let sectionTitle = "Project map"

    /// Everything the agent gets about the project's structure for one request.
    public func promptSection(for prompt: String) -> String {
        guard !entries.isEmpty else { return "" }
        var parts = [Self.sectionTitle + " (Cityiscoding, \(entries.count) source files, auto-updated; full map: .cityiscoding/PROJECT_MAP.md). Use it to go straight to the right files:\n" + overview()]
        let related = relevant(for: prompt)
        if !related.isEmpty { parts.append("Files most related to this request (path: symbols):\n" + related) }
        let graphPart = graphSection(for: prompt)
        if !graphPart.isEmpty { parts.append(graphPart) }
        return parts.joined(separator: "\n\n")
    }

    /// graphify's nodes for the request with their direct links (file + line), and how a CLI agent queries the graph.
    public func graphSection(for prompt: String) -> String {
        guard let graph else { return "" }
        let age = graphStamp.map { max(0, Int(Date().timeIntervalSince($0) / 60)) } ?? 0
        let stale = graphIsStale ? ", being updated" : ""
        var text = "Code graph: graphify-out/graph.json (\(graph.nodeCount) nodes, built \(age) min ago\(stale); Cityiscoding rebuilds it after every edit). In the VM shell `graphify query \"<question>\"`, `graphify explain \"<symbol>\"` and `graphify path \"A\" \"B\"` answer where/what-calls questions in far fewer tokens than grep or reading whole files."
        let hits = GraphContext.query(graph, prompt: prompt)
        if !hits.isEmpty { text += "\nGraph nodes matching this request and their direct links [file line] — open those lines first:\n" + hits }
        return text
    }

    /// `.cityiscoding/PROJECT_MAP.md` (+ a .gitignore for the generated files) for CLI agents and the user.
    private func writeMarkdown() {
        guard let root else { return }
        let dir = root.appendingPathComponent(".cityiscoding", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ignore = dir.appendingPathComponent(".gitignore")
        if !FileManager.default.fileExists(atPath: ignore.path) {
            try? "PROJECT_MAP.md\n".write(to: ignore, atomically: true, encoding: .utf8)
        }
        var lines = ["# Project map", "", "Generated by Cityiscoding (\(entries.count) files). Each line: path — top-level symbols.", ""]
        for path in entries.keys.sorted() {
            let symbols = entries[path]?.symbols.prefix(25).joined(separator: ", ") ?? ""
            lines.append(symbols.isEmpty ? "- \(path)" : "- \(path) — \(symbols)")
        }
        try? lines.joined(separator: "\n").write(to: dir.appendingPathComponent("PROJECT_MAP.md"), atomically: true, encoding: .utf8)
    }

    // MARK: - graphify in the terminal VM

    /// Installs graphify if needed (uv + `graphifyy`) and builds / updates the project's graph (`GraphContext.vmScript`).
    /// `automatic`: started by an edit, so it only uses a VM that is already connected.
    public func runGraphify(automatic: Bool = false) async -> String {
        guard let root else { return "Chưa mở dự án." }
        guard !graphifyRunning else {
            return graphifyInstalling ? "graphify đang được cài trong máy ảo, thử lại sau ít phút." : "graphify đang chạy."
        }
        if automatic {
            guard VMGuestSSH.shared.isConnected else { return "" }
        } else {
            guard await AlpineRuntimeService.shared.prepare(), VMGuestSSH.shared.isConnected else { return "Máy ảo terminal chưa sẵn sàng." }
        }
        graphifyRunning = true
        defer { graphifyRunning = false }
        note = "graphify đang cập nhật đồ thị…"
        let started = Date()
        let script = GraphContext.vmScript(guestPath: AlpineRuntimeService.shared.guestPath(for: root))
        let result = await VMGuestSSH.shared.run(script, timeout: 40 * 60)
        if result.code == 0 {
            note = "graphify: đồ thị đã cập nhật."
            graphifyFailedAt = .distantPast
            graphRunStartedAt = started
        } else {
            note = "graphify lỗi (mã \(result.code))."
            graphifyFailedAt = Date()
        }
        await refreshGraph()
        return ClaudeCodeSSHService.stripANSI(result.output)
    }

    /// Installs graphify in the connected terminal VM when it is missing (`GraphContext.installScript`), with no project
    /// or edit needed: AlpineProvisioner calls this whenever a terminal VM is ready, so every terminal Linux has it.
    /// Off together with "auto graphify"; after a failed install, automatic tries wait 6 h, as graph updates do.
    public func installGraphifyIfNeeded() async {
        guard autoGraphify, !graphifyRunning, VMGuestSSH.shared.isConnected,
              Date().timeIntervalSince(graphifyFailedAt) > 6 * 3600 else { return }
        graphifyRunning = true
        defer {
            graphifyRunning = false
            graphifyInstalling = false
        }
        // One quick look first: installed (exit 0) is the usual answer; anything but "missing" (exit 1) is a VM problem.
        // `|| exit 1`: busybox ash and dash answer 127 for a missing command, bash 1.
        let check = await VMGuestSSH.shared.run(#"export PATH="$HOME/.local/bin:$PATH"; command -v graphify >/dev/null 2>&1 || exit 1"#, timeout: 60)
        guard check.code == 1 else { return }
        graphifyInstalling = true
        note = "graphify: đang cài trong máy ảo…"
        AppDiagnosticLog.shared.record("graphify", "missing in the VM: installing")
        let started = Date()
        let result = await VMGuestSSH.shared.run(GraphContext.installScript, timeout: 40 * 60)
        let seconds = Int(Date().timeIntervalSince(started))
        if result.code == 0 {
            note = "graphify: đã cài trong máy ảo."
            graphifyFailedAt = .distantPast
            AppDiagnosticLog.shared.record("graphify", "installed in \(seconds) s")
        } else {
            note = "graphify: cài không thành công (mã \(result.code)), sẽ thử lại sau."
            graphifyFailedAt = Date()
            let output = ClaudeCodeSSHService.stripANSI(result.output).trimmingCharacters(in: .whitespacesAndNewlines)
            AppDiagnosticLog.shared.record("graphify", "install failed (exit \(result.code)) after \(seconds) s: \(output.suffix(600))", level: "warning")
        }
    }
}

/// Symbol regexes per file extension (kept outside the main-actor class: NSRegularExpression is not Sendable).
enum ProjectMapPatterns {
    static let all: [String: [NSRegularExpression]] = {
        func rx(_ p: String) -> NSRegularExpression? { try? NSRegularExpression(pattern: p, options: [.anchorsMatchLines]) }
        let swift = [rx(#"^\s*(?:@\w+\s+)*(?:(?:public|private|internal|fileprivate|open|final|static|override|nonisolated|mutating|class)\s+)*(?:class|struct|enum|protocol|extension|actor|func|typealias)\s+([A-Za-z_][\w.]*)"#)]
        let js = [rx(#"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?(?:function\*?|class|interface|type|enum)\s+([A-Za-z_$][\w$]*)"#),
                  rx(#"^\s*(?:export\s+)?const\s+([A-Za-z_$][\w$]*)\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*=>"#)]
        let py = [rx(#"^\s*(?:async\s+)?(?:def|class)\s+([A-Za-z_]\w*)"#)]
        let go = [rx(#"^func\s+(?:\([^)]*\)\s*)?([A-Za-z_]\w*)"#), rx(#"^type\s+([A-Za-z_]\w*)"#)]
        let rust = [rx(#"^\s*(?:pub(?:\([^)]*\))?\s+)?(?:async\s+)?(?:fn|struct|enum|trait|mod|impl)\s+([A-Za-z_]\w*)"#)]
        let jvm = [rx(#"^\s*(?:(?:public|private|protected|internal|abstract|final|open|data|sealed|static)\s+)*(?:class|interface|enum|record|object|fun)\s+([A-Za-z_]\w*)"#)]
        let c = [rx(#"^(?:struct|class|enum|union|typedef\s+struct)\s+([A-Za-z_]\w*)"#),
                 rx(#"^[A-Za-z_][\w\s\*&:<>,]*?[\s\*&]([A-Za-z_]\w*)\s*\([^;]*$"#),
                 rx(#"^[-+]\s*\([^)]*\)\s*([A-Za-z_]\w*)"#), rx(#"^%hook\s+(\w+)"#), rx(#"^@(?:interface|implementation)\s+(\w+)"#)]
        let ruby = [rx(#"^\s*(?:def|class|module)\s+([\w.?!:]+)"#)]
        let php = [rx(#"^\s*(?:(?:public|private|protected|static|abstract|final)\s+)*(?:function|class|interface|trait)\s+([A-Za-z_]\w*)"#)]
        let lua = [rx(#"^\s*(?:local\s+)?function\s+([\w.:]+)"#)]
        let sh = [rx(#"^\s*(?:function\s+)?([A-Za-z_][\w-]*)\s*\(\)\s*\{"#)]
        let md = [rx(#"^#{1,3}\s+(.{1,80})$"#)]
        let dart = [rx(#"^\s*(?:abstract\s+)?(?:class|enum|mixin|extension)\s+([A-Za-z_]\w*)"#)]
        var map: [String: [NSRegularExpression?]] = [
            "swift": swift, "js": js, "jsx": js, "ts": js, "tsx": js, "mjs": js, "cjs": js, "vue": js, "svelte": js,
            "py": py, "go": go, "rs": rust, "java": jvm, "kt": jvm, "kts": jvm, "scala": jvm, "cs": jvm,
            "c": c, "h": c, "cc": c, "cpp": c, "cxx": c, "hpp": c, "m": c, "mm": c, "x": c, "xm": c,
            "rb": ruby, "php": php, "lua": lua, "sh": sh, "bash": sh, "zsh": sh, "md": md, "dart": dart
        ]
        map["ex"] = [rx(#"^\s*(?:defmodule|def|defp)\s+([\w.?!]+)"#)]
        return map.mapValues { $0.compactMap { $0 } }
    }()
}
