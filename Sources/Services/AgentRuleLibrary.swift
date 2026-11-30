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

    // MARK: - Create, import, delete

    private func folder(_ kind: String, global: Bool) -> URL? {
        let base = global ? Self.globalHome : projectRoot
        return base?.appendingPathComponent(".cityiscoding/" + kind, isDirectory: true)
    }

    private func freeURL(in folder: URL, name: String, ext: String) -> URL {
        var url = folder.appendingPathComponent(name + "." + ext)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name)-\(number).\(ext)")
            number += 1
        }
        return url
    }

    @discardableResult
    private func write(_ text: String, kind: String, name: String, ext: String, global: Bool) async -> URL? {
        guard let folder = folder(kind, global: global) else { return nil }
        let stem = AgentRules.fileName(name)
        let url = freeURL(in: folder, name: stem.isEmpty ? "rule" : stem, ext: ext)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        await reload(projectRoot: projectRoot, force: true)
        return url
    }

    public func createRule(name: String, description: String, mode: AgentRule.Mode, globs: String, body: String, global: Bool) async -> Bool {
        let text = AgentRules.fileText(mode: mode, description: description, globs: globs, body: body)
        return await write(text, kind: "rules", name: name, ext: "mdc", global: global) != nil
    }

    public func createRole(name: String, description: String, body: String, global: Bool) async -> Bool {
        let text = "---\nname: \(AgentRules.fileName(name))\ndescription: \(description.replacingOccurrences(of: "\n", with: " "))\n---\n\n\(body)\n"
        return await write(text, kind: "roles", name: name, ext: "md", global: global) != nil
    }

    /// Copies a file picked in Files into the rules (or roles) folder.
    public func importFile(_ source: URL, asRole: Bool, global: Bool) async -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard let text = try? String(contentsOf: source, encoding: .utf8), text.utf8.count <= 256 * 1024 else {
            return "Không đọc được tệp (cần tệp văn bản UTF-8 dưới 256 KB)."
        }
        let isMDC = source.pathExtension.lowercased() == "mdc"
        let name = source.deletingPathExtension().lastPathComponent
        let url = await write(text, kind: asRole ? "roles" : "rules", name: name, ext: isMDC ? "mdc" : "md", global: global)
        guard url != nil else { return global ? "Không ghi được tệp." : "Hãy mở một dự án trước khi nhập quy tắc của dự án." }
        return "Đã nhập \(source.lastPathComponent)."
    }

    /// Only files in Cityiscoding's own folders are deleted from the app; the project's other files are the user's code.
    public func canDelete(_ path: URL?) -> Bool {
        guard let path else { return false }
        return path.path.contains("/.cityiscoding/rules/") || path.path.contains("/.cityiscoding/roles/")
    }

    public func delete(_ path: URL?) async {
        guard let path, canDelete(path) else { return }
        try? FileManager.default.removeItem(at: path)
        await reload(projectRoot: projectRoot, force: true)
    }
}
