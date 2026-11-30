import Foundation

/// The rules and roles of the open project and of the user, for every agent (see `AgentRules`).
@MainActor
public final class AgentRuleLibrary: ObservableObject {
    public static let shared = AgentRuleLibrary()

    @Published public private(set) var rules: [AgentRule] = []
    @Published public private(set) var roles: [AgentRole] = []
    /// Rules the user switched off (per project for project rules).
    @Published private var disabled: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "3012.rules.disabled") ?? []) {
        didSet { UserDefaults.standard.set(Array(disabled), forKey: "3012.rules.disabled") }
    }
    public private(set) var projectRoot: URL?
    private var loadedAt = Date.distantPast

    private init() {}

    public static let builtInRoles: [AgentRole] = [
        AgentRole(name: "reviewer", summary: "Soát mã: lỗi thật trước, không tự sửa", body: """
        You are a strict code reviewer. Look for real bugs, security holes, data loss and missing error handling first, \
        and name the file and line for each. Do not rewrite code unless asked. Say plainly when you found nothing.
        """, source: "có sẵn"),
        AgentRole(name: "debugger", summary: "Tìm nguyên nhân gốc rồi mới sửa", body: """
        You are debugging. Reproduce or read the actual error first, state the root cause with the evidence for it, \
        then make the smallest fix and verify it. Do not guess-and-patch.
        """, source: "có sẵn"),
        AgentRole(name: "architect", summary: "Thiết kế và lập kế hoạch trước khi viết", body: """
        You are the architect. Before changing code, lay out the approach, the files involved, the trade-offs and the \
        risks. Prefer the simplest design that fits what the project already does.
        """, source: "có sẵn")
    ]

    /// The user's own folder: Files › Cityiscoding › root › .cityiscoding (~/.cityiscoding in the VM).
    nonisolated public static var globalHome: URL {
        LinuxStorageLayout.home(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
    }

    public var allRoles: [AgentRole] {
        roles + Self.builtInRoles.filter { builtIn in !roles.contains { $0.name == builtIn.name } }
    }

    public func role(named name: String?) -> AgentRole? {
        guard let name, !name.isEmpty else { return nil }
        return allRoles.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Re-reads the folders (at most every 10 s unless forced).
    public func reload(projectRoot root: URL?, force: Bool = false) async {
        guard force || projectRoot != root || Date().timeIntervalSince(loadedAt) > 10 else { return }
        projectRoot = root
        loadedAt = Date()
        var homes = [Self.globalHome]
        if VirtualMachineService.shared.primary != nil { homes.append(VirtualMachineService.shared.linuxHomeDirectory) }
        let found = await Task.detached(priority: .userInitiated) { AgentRules.scan(project: root, homes: homes) }.value
        guard projectRoot == root else { return }
        rules = found.rules
        roles = found.roles
    }

    // MARK: - On / off

    private func key(_ rule: AgentRule) -> String {
        rule.scope == .global ? rule.id : (projectRoot?.lastPathComponent ?? "") + "|" + rule.id
    }

    public func isEnabled(_ rule: AgentRule) -> Bool { !disabled.contains(key(rule)) }

    public func setEnabled(_ rule: AgentRule, _ on: Bool) {
        if on { disabled.remove(key(rule)) } else { disabled.insert(key(rule)) }
    }

    // MARK: - Selection

    /// The rules of one request. `files` are the project-relative paths in play (open, mentioned, edited, read).
    public func selection(files: [String], request: String, role roleName: String?) -> AgentRuleSelection {
        let paths = Array(Set(files + AgentRules.paths(in: request)))
        let nested = projectRoot.map { AgentRules.nested(project: $0, files: paths) } ?? []
        let all = rules + nested.filter { extra in !rules.contains { $0.id == extra.id } }
        let off = Set(all.filter { !isEnabled($0) }.map(\.id))
        return AgentRules.select(rules: all, role: role(named: roleName), files: paths, request: request, disabled: off) { waiting in
            AgentTextRanker.bm25(query: AgentTextRanker.tokens(request),
                                 documents: waiting.map { AgentTextRanker.tokens($0.name + " " + $0.summary) })
        }
    }

    // MARK: - Create, edit, import, delete

    /// Where a new file can go.
    public struct Place: Identifiable, Hashable {
        public var id: String { (global ? "~/" : "") + folder }
        public let folder: String
        public let global: Bool
        public let ext: String
        public let title: String
    }

    public static let rulePlaces: [Place] = [
        Place(folder: ".cursor/rules", global: false, ext: "mdc", title: "Dự án · .cursor/rules"),
        Place(folder: ".claude/rules", global: false, ext: "md", title: "Dự án · .claude/rules"),
        Place(folder: ".cityiscoding/rules", global: false, ext: "mdc", title: "Dự án · .cityiscoding/rules"),
        Place(folder: ".github/instructions", global: false, ext: "instructions.md", title: "Dự án · .github/instructions"),
        Place(folder: "", global: false, ext: "md", title: "Dự án · gốc (CLAUDE.md, AGENTS.md…)"),
        Place(folder: ".cityiscoding/rules", global: true, ext: "mdc", title: "Mọi dự án · ~/.cityiscoding/rules"),
        Place(folder: ".claude/rules", global: true, ext: "md", title: "Mọi dự án · ~/.claude/rules")
    ]

    public static let rolePlaces: [Place] = [
        Place(folder: ".cityiscoding/roles", global: true, ext: "md", title: "Mọi dự án · ~/.cityiscoding/roles"),
        Place(folder: ".cityiscoding/roles", global: false, ext: "md", title: "Dự án · .cityiscoding/roles"),
        Place(folder: ".claude/agents", global: false, ext: "md", title: "Dự án · .claude/agents")
    ]

    private var writableRoots: [URL] {
        var roots = [Self.globalHome]
        if VirtualMachineService.shared.primary != nil { roots.append(VirtualMachineService.shared.linuxHomeDirectory) }
        if let projectRoot { roots.append(projectRoot) }
        return roots
    }

    /// A file of the project or of the user's own folders (never git's internals, never outside through a link).
    public func canModify(_ url: URL?) -> Bool {
        guard let url else { return false }
        // Resolve the folder: a file that does not exist yet has nothing to resolve.
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let leaf = folder.appendingPathComponent(url.lastPathComponent)
        let target = (FileManager.default.fileExists(atPath: leaf.path) ? leaf.resolvingSymlinksInPath() : leaf).standardizedFileURL.path
        guard !target.contains("/.git/") else { return false }
        return writableRoots.contains { target.hasPrefix($0.resolvingSymlinksInPath().standardizedFileURL.path + "/") }
    }

    public func url(in place: Place, fileName: String) -> URL? {
        guard let base = place.global ? Self.globalHome : projectRoot else { return nil }
        return (place.folder.isEmpty ? base : base.appendingPathComponent(place.folder, isDirectory: true))
            .appendingPathComponent(fileName)
    }

    /// Writes `text` to `url`; with `old` set to another file this is a rename. Returns what went wrong.
    public func save(_ text: String, to url: URL, replacing old: URL?) async -> String? {
        let manager = FileManager.default
        let renaming = old != nil && old?.standardizedFileURL != url.standardizedFileURL
        if (old == nil || renaming) && manager.fileExists(atPath: url.path) && url.path.lowercased() != old?.path.lowercased() {
            return "Đã có tệp “\(url.lastPathComponent)” ở đó."
        }
        let folder = url.deletingLastPathComponent()
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return "Không tạo được thư mục: \(error.localizedDescription)"
        }
        guard canModify(url) else { return "Chỉ được ghi trong dự án hoặc thư mục ~/ của bạn." }
        do {
            if renaming, let old, canModify(old) { try manager.moveItem(at: old, to: url) }
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return "Không ghi được: \(error.localizedDescription)"
        }
        await reload(projectRoot: projectRoot, force: true)
        return nil
    }

    public func delete(_ url: URL?) async {
        guard let url, canModify(url) else { return }
        try? FileManager.default.removeItem(at: url)
        await reload(projectRoot: projectRoot, force: true)
    }

    /// Copies a file picked in Files into the rules (or roles) folder, keeping its name.
    public func importFile(_ source: URL, asRole: Bool, global: Bool) async -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: source, encoding: .utf8), text.utf8.count <= 256 * 1024 else {
            return "Không đọc được tệp (cần tệp văn bản UTF-8 dưới 256 KB)."
        }
        let place = Place(folder: asRole ? ".cityiscoding/roles" : ".cityiscoding/rules", global: global, ext: "md", title: "")
        guard let name = AgentRules.validFileName(source.lastPathComponent, defaultExtension: "md"),
              let target = url(in: place, fileName: name) else {
            return "Hãy mở một dự án trước khi nhập quy tắc của dự án."
        }
        return await save(text, to: target, replacing: nil) ?? "Đã nhập \(name)."
    }
}
