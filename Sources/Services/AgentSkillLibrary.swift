import Foundation

/// Small BM25 ranker shared by the skill library and the project map (no embeddings: works offline, costs no tokens).
enum AgentTextRanker {
    static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        var current = ""
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else {
                if current.count >= 2 { out.append(current) }
                current = ""
            }
        }
        if current.count >= 2 { out.append(current) }
        // camelCase / snake_case parts help match "userProfile" against "user profile".
        return out
    }

    static func splitIdentifiers(_ text: String) -> String {
        var result = ""
        var previousLower = false
        for ch in text {
            if ch.isUppercase && previousLower { result.append(" ") }
            result.append(ch == "_" || ch == "-" || ch == "." || ch == "/" ? " " : ch)
            previousLower = ch.isLowercase || ch.isNumber
        }
        return result
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "with", "this", "that", "from", "into", "you", "your", "are", "was", "will", "can", "use",
        "của", "và", "cho", "các", "những", "này", "một", "là", "có", "không", "được", "trong", "với", "để", "khi",
        "hãy", "giúp", "tôi", "mình", "bạn", "thì", "nào", "như", "làm", "sửa", "file"
    ]

    /// BM25 scores of `documents` (already tokenised) for `query`.
    static func bm25(query: [String], documents: [[String]], k1: Double = 1.2, b: Double = 0.75) -> [Double] {
        let terms = Set(query.filter { !stopWords.contains($0) })
        guard !terms.isEmpty, !documents.isEmpty else { return Array(repeating: 0, count: documents.count) }
        let n = Double(documents.count)
        let avg = max(1, Double(documents.reduce(0) { $0 + $1.count }) / n)
        var df: [String: Double] = [:]
        let counts: [[String: Int]] = documents.map { doc in
            var c: [String: Int] = [:]
            for t in doc where terms.contains(t) { c[t, default: 0] += 1 }
            for t in c.keys { df[t, default: 0] += 1 }
            return c
        }
        return documents.indices.map { i in
            let len = Double(documents[i].count)
            var score = 0.0
            for (t, f) in counts[i] {
                let idf = log(1 + (n - (df[t] ?? 0) + 0.5) / ((df[t] ?? 0) + 0.5))
                let tf = Double(f)
                score += idf * tf * (k1 + 1) / (tf + k1 * (1 - b + b * len / avg))
            }
            return score
        }
    }
}

/// A reusable skill in the open SKILL.md format (Claude Code / Agent Skills, autoskills, AutoSkill):
/// a folder with `SKILL.md` = YAML front matter (`name`, `description`) + Markdown instructions.
public struct LibrarySkill: Identifiable, Hashable {
    public let id: String
    public let name: String
    public let description: String
    public let body: String
    public let source: String
    public let path: URL
    /// `disable-model-invocation: true` → only used when the user types it.
    public let modelInvocable: Bool
    /// A Claude-style custom command (`.claude/commands/*.md`): the body is a prompt template with `$ARGUMENTS`.
    public let isCommand: Bool
    /// This project, every project (the app's and each agent's personal folders), or built into the app.
    public var scope: LibrarySkillScope = .project
    /// Where it was found, for display (".agents/skills", "~/.cityiscoding/skills").
    public var folder: String = ""
    /// Agent CLIs that find it by themselves, all its folders together (AgentSkillBridge). Personal skills reach
    /// every agent in the terminal VM once `AgentSkillLibrary.syncAgents` has linked them.
    public var readers: [SkillAgent] = []

    public var slash: String { "/" + name }
}

public enum LibrarySkillScope: String, Hashable {
    case project, global, builtIn
}

/// Folders the library reads, with what the UI and the agent rules need to know about each.
struct SkillFolder {
    let url: URL
    let source: String
    let commands: Bool
    let scope: LibrarySkillScope
    let label: String
    let readers: [SkillAgent]
}

/// Skills every model can use (AutoSkill-style): found in the project and the user's skill folders, the relevant ones
/// are picked for each request by BM25 and only those are put into the prompt (an index of names costs a few tokens,
/// full instructions only for the top matches). The project's stack is detected from its manifests (`ProjectStack`):
/// it raises the skills about that stack, the curated official skill of each technology is installed into
/// `.cityiscoding/auto-skills` (`autoInstall`), and other well-used skills.sh matches become suggestions.
/// `/learn` writes a new skill from a finished conversation; `/autoskills` runs `npx autoskills` in the terminal VM.
@MainActor
public final class AgentSkillLibrary: ObservableObject {
    public static let shared = AgentSkillLibrary()

    @Published public private(set) var skills: [LibrarySkill] = []
    @Published public private(set) var note = ""
    @Published public var autoUse: Bool = UserDefaults.standard.object(forKey: "3012.skills.autoUse") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoUse, forKey: "3012.skills.autoUse") }
    }
    /// Installs the curated skill of each detected technology (`ProjectStack.curated`) without asking.
    @Published public var autoInstall: Bool = UserDefaults.standard.object(forKey: "3012.skills.autoInstall") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoInstall, forKey: "3012.skills.autoInstall") }
    }
    /// The open project's technologies, frameworks first (`ProjectStack.detect`).
    @Published public private(set) var stack: [String] = []
    /// Well-used skills.sh skills for the stack that are not installed.
    @Published public private(set) var suggestions: [SkillRegistry.Hit] = []
    /// What the last link of the skills into the VM's agent folders did (`syncAgents`).
    @Published public private(set) var bridgeNote = ""
    @Published public private(set) var bridgedAt: Date?
    /// VM and personal skills the links were made for; empty after the VM was seen stopped.
    private var bridgedKey = ""
    private var bridging = false
    private var stackRoot: URL?
    private var stackAt = Date.distantPast
    /// Project + stack → when skills.sh was searched and what it suggested (searched again after a day).
    private var lookups: [String: (at: Date, hits: [SkillRegistry.Hit])] = [:]
    private var lookingUp = false
    private var loadedRoot: URL?
    /// The project the library was last loaded for.
    public var projectRoot: URL? { loadedRoot }
    private var loadedAt = Date.distantPast
    private var tokenCache: [String: [String]] = [:]

    private init() {}

    /// The VM's home: Files › Cityiscoding › root on the iPhone, /root in the terminal VM.
    nonisolated static var homeFolder: URL {
        LinuxStorageLayout.home(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
    }

    /// Global skills: ~/.cityiscoding/skills (Files › Cityiscoding › root › .cityiscoding › skills, /root/... in the VM).
    nonisolated public static var globalSkillsFolder: URL {
        homeFolder.appendingPathComponent(".cityiscoding/skills", isDirectory: true)
    }

    /// Skills installed for the detected stack: app-managed, ignored by git, read by every agent through the prompt.
    nonisolated static func autoSkillsFolder(projectRoot: URL) -> URL {
        projectRoot.appendingPathComponent(".cityiscoding/auto-skills", isDirectory: true)
    }

    /// Every folder the library reads, first match of a name wins: the project's (each agent's folder, the app's,
    /// the stack's auto skills, Claude commands), then the personal ones in the VM home (the app's global library,
    /// then each agent's).
    nonisolated static func folders(projectRoot: URL, home: URL?) -> [SkillFolder] {
        var list = AgentSkillBridge.projectFolders.map {
            SkillFolder(url: projectRoot.appendingPathComponent($0.path, isDirectory: true), source: "project",
                        commands: false, scope: .project, label: $0.path, readers: $0.readers)
        }
        list.append(SkillFolder(url: projectRoot.appendingPathComponent(".cityiscoding/skills", isDirectory: true), source: "project",
                                commands: false, scope: .project, label: ".cityiscoding/skills", readers: []))
        list.append(SkillFolder(url: autoSkillsFolder(projectRoot: projectRoot), source: "auto (stack)",
                                commands: false, scope: .project, label: ".cityiscoding/auto-skills", readers: []))
        list.append(SkillFolder(url: projectRoot.appendingPathComponent(".claude/commands", isDirectory: true), source: "project command",
                                commands: true, scope: .project, label: ".claude/commands", readers: [.claudeCode]))
        list.append(SkillFolder(url: globalSkillsFolder, source: "global", commands: false, scope: .global,
                                label: "~/.cityiscoding/skills", readers: []))
        if let home {
            for (path, readers) in AgentSkillBridge.homeFolders {
                list.append(SkillFolder(url: home.appendingPathComponent(path, isDirectory: true),
                                        source: "~/" + (path.split(separator: "/").first.map(String.init) ?? path),
                                        commands: false, scope: .global, label: "~/" + path, readers: readers))
            }
            list.append(SkillFolder(url: home.appendingPathComponent(".claude/commands", isDirectory: true), source: "~/.claude command",
                                    commands: true, scope: .global, label: "~/.claude/commands", readers: [.claudeCode]))
        }
        return list
    }

    /// Scans every folder; a name found again in the same scope (often a link to the same skill) only adds the
    /// agents that read that folder.
    nonisolated static func collect(projectRoot: URL, home: URL?) -> [LibrarySkill] {
        var result: [LibrarySkill] = []
        var index: [String: Int] = [:]
        for folder in folders(projectRoot: projectRoot, home: home) {
            for var skill in scan(folder: folder.url, source: folder.source, commands: folder.commands) {
                if let i = index[skill.name] {
                    if result[i].scope == folder.scope {
                        let known = result[i].readers
                        result[i].readers = SkillAgent.allCases.filter { known.contains($0) || folder.readers.contains($0) }
                    }
                    continue
                }
                skill.scope = folder.scope
                skill.folder = folder.label
                skill.readers = folder.readers
                index[skill.name] = result.count
                result.append(skill)
            }
        }
        return result
    }

    /// Re-reads the skill folders (cheap; at most every 15 s unless forced).
    public func reload(projectRoot: URL, force: Bool = false) async {
        guard force || loadedRoot != projectRoot || Date().timeIntervalSince(loadedAt) > 15 else { return }
        loadedRoot = projectRoot
        loadedAt = Date()
        let home = Self.homeFolder
        let found = await Task.detached(priority: .utility) { Self.collect(projectRoot: projectRoot, home: home) }.value
        // A find-skills installed from skills.sh replaces the built-in one.
        skills = found + (found.contains { $0.name == Self.findSkillsBuiltIn.name } ? [] : [Self.findSkillsBuiltIn])
        tokenCache = [:]
        // Personal skills reach the VM's agent CLIs through links (once per VM, again when they change).
        if VMGuestSSH.shared.isConnected {
            Task { await self.syncAgents() }
        } else {
            bridgedKey = ""
        }
        if stackRoot != projectRoot || Date().timeIntervalSince(stackAt) > 600 {
            stackRoot = projectRoot
            stackAt = Date()
            stack = await Task.detached(priority: .utility) { ProjectStack.detect(root: projectRoot) }.value
            suggestions = lookups[Self.lookupKey(projectRoot, stack)]?.hits ?? []
            Task { await self.lookUpStackSkills(projectRoot: projectRoot) }
        }
    }

    /// After a memory warning: the ranking tokens are made again on the next request.
    public func releaseMemory() {
        tokenCache = [:]
    }

    // MARK: - Skills for the detected stack

    nonisolated static func lookupKey(_ root: URL, _ stack: [String]) -> String {
        root.standardizedFileURL.path + "|" + stack.joined(separator: ",")
    }

    /// An installed skill named after the technology (`swiftui-pro` covers swiftui).
    func covers(_ tag: String) -> Bool {
        let words = (ProjectStack.searchQueries[tag] ?? tag).split(separator: " ").map(String.init)
        return skills.contains { skill in skill.source != "built-in" && words.allSatisfy { skill.name.contains($0) } }
    }

    /// Once a day per project and stack: installs the curated skill of each technology no installed skill covers
    /// (`autoInstall`), and keeps up to 6 other skills.sh skills named after the stack, with 1K+ installs, as suggestions.
    func lookUpStackSkills(projectRoot: URL) async {
        let key = Self.lookupKey(projectRoot, stack)
        guard autoUse, !lookingUp, !stack.isEmpty, Date().timeIntervalSince(lookups[key]?.at ?? .distantPast) > 86_400 else { return }
        lookingUp = true
        defer { lookingUp = false }
        lookups[key] = (Date(), lookups[key]?.hits ?? [])
        var hits: [SkillRegistry.Hit] = []
        var installed: Set<String> = []
        for tag in stack.prefix(5) {
            guard let query = ProjectStack.searchQueries[tag], !covers(tag) else { continue }
            // Next.js and React share Vercel's skill: install it once.
            if let curated = ProjectStack.curated[tag], installed.contains(curated) { continue }
            if autoInstall, let spec = ProjectStack.curated[tag].flatMap(SkillRegistry.parseSpec),
               !skills.contains(where: { $0.name == spec.skill }) {
                let folder = Self.autoSkillsFolder(projectRoot: projectRoot)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try? "*\n".write(to: folder.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
                note = "Đang cài skill \(spec.skill) cho \(tag)…"
                if (try? await SkillRegistry.install(spec, into: folder)) != nil {
                    installed.insert(ProjectStack.curated[tag] ?? "")
                    continue
                }
            }
            guard let found = try? await SkillRegistry.find(query) else { continue }
            let words = query.split(separator: " ").map(String.init)
            // A skill named after another technology this project does not use (react-native, expo) is left out.
            let others = ProjectStack.searchQueries.filter { !stack.contains($0.key) }.values.map { $0.split(separator: " ").map(String.init) }
            hits += found.filter { hit in
                let name = hit.skill.lowercased()
                return hit.installs >= 1000 && words.allSatisfy { name.contains($0) } && !skills.contains { $0.name == name }
                    && !hits.contains { $0.id == hit.id } && !others.contains { other in other.allSatisfy { name.contains($0) } }
            }.prefix(2)
        }
        note = ""
        lookups[key] = (Date(), Array(hits.prefix(6)))
        if stackRoot == projectRoot { suggestions = Array(hits.prefix(6)) }
        if !installed.isEmpty { await reload(projectRoot: projectRoot, force: true) }
    }

    /// Installs a suggestion into the project's `.claude/skills` (the UI's one-tap install).
    public func installSuggestion(_ hit: SkillRegistry.Hit, projectRoot: URL) async throws {
        guard let spec = SkillRegistry.parseSpec(hit.spec) else { throw SkillRegistry.Failure.badSpec(hit.spec) }
        _ = try await installSkill(spec, projectRoot: projectRoot, global: false)
        suggestions.removeAll { $0.id == hit.id }
        lookups[Self.lookupKey(projectRoot, stack)]?.hits.removeAll { $0.id == hit.id }
    }

    /// First words of `promptSection`: the system prompt gives this section more room than other shared context.
    public nonisolated static let sectionTitle = "Skill library"

    // MARK: - find-skills (skills.sh)

    /// Built-in find-skills, so every model knows it can extend itself with `/find-skills` and `/add-skill`.
    static let findSkillsBuiltIn = LibrarySkill(
        id: "builtin:find-skills", name: "find-skills",
        description: "Discover and install agent skills when the user asks \"how do I do X\", \"is there a skill for X\", \"find a skill for X\", or wants the agent to get better at a domain.",
        body: """
        # Find skills (built in)
        Adapted for Cityiscoding from vercel-labs/skills `find-skills` (MIT License, Copyright (c) 2026 Vercel, Inc.).

        ## When to use
        The user asks "how do I do X", "is there a skill for X", "find a skill for X", wants the agent to get better at a
        domain (a framework, testing, deployment, design, docs…), or the task needs specialised know-how that no skill in
        the library covers.

        ## Steps
        1. Check the skill library index first: when a listed skill fits, follow it.
        2. Otherwise choose 1–3 specific keywords ("swiftui performance", "playwright e2e", "changelog") and ask the user
           to run `/find-skills <keywords>`: it searches skills.sh with the same ranking as `npx skills find` (in the
           terminal VM, `npx skills find <keywords>` lists the same skills).
        3. Recommend only well-used skills from reputable sources: prefer 1K+ installs, be careful under 100, and put
           official sources (vercel-labs, anthropics, microsoft, the framework's own organisation) first.
        4. Present each one with its name, what it does, installs, source, the install line `/add-skill owner/repo@skill`
           (`--global` installs it for every project) and its page https://skills.sh/owner/repo/skill.
        5. Once installed it lives in .claude/skills and is picked automatically for matching requests.
        6. When nothing fits, say so and do the task directly; afterwards `/learn` can save the approach as a skill.
        """,
        source: "built-in", path: URL(fileURLWithPath: "/cityiscoding/built-in/find-skills/SKILL.md"),
        modelInvocable: true, isCommand: false, scope: .builtIn, folder: "Cityiscoding")

    /// `/find-skills`: skills.sh search, best match first.
    public func findSkills(_ query: String) async throws -> [SkillRegistry.Hit] {
        note = "Đang tìm skill trên skills.sh…"
        defer { note = "" }
        return try await SkillRegistry.find(query)
    }

    /// `/add-skill`: copies the skill from GitHub into the project, laid out like `npx skills add` (the folder in
    /// `.agents/skills`, a link in `.claude/skills`: Claude Code, Codex, Copilot and Cursor all read it), or into the
    /// global folder, which `syncAgents` links into every agent's personal folders in the VM. A skill already in
    /// `.claude/skills` is updated there. The library reloads, so every model can use it right away.
    public func installSkill(_ spec: SkillRegistry.Spec, projectRoot: URL, global: Bool) async throws -> LibrarySkill? {
        let claudeFolder = projectRoot.appendingPathComponent(".claude/skills", isDirectory: true)
        let base = global ? Self.globalSkillsFolder
            : Self.isRealFolder(claudeFolder.appendingPathComponent(spec.skill)) ? claudeFolder
            : projectRoot.appendingPathComponent(".agents/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        note = "Đang cài \(spec.owner)/\(spec.repo)@\(spec.skill)…"
        defer { note = "" }
        let folder = try await SkillRegistry.install(spec, into: base)
        if !global { AgentSkillBridge.linkProjectSkill(folder, projectRoot: projectRoot) }
        await reload(projectRoot: projectRoot, force: true)
        if global { await syncAgents(force: true) }
        return skills.first { Self.realFolder(of: $0).path == folder.resolvingSymlinksInPath().standardizedFileURL.path }
    }

    // MARK: - Managing skills (AgentSkillsSheet)

    public enum ManageError: LocalizedError {
        case exists(String)
        case notInLibrary

        public var errorDescription: String? {
            switch self {
            case .exists(let name): return "Đã có skill tên \(name) ở đó."
            case .notInLibrary: return "Skill này không nằm trong thư mục skill nào mà app quản lý."
            }
        }
    }

    /// A folder itself, not a link to one.
    nonisolated static func isRealFolder(_ url: URL) -> Bool {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType) == .typeDirectory
    }

    /// The skill's own folder, links resolved.
    nonisolated static func realFolder(of skill: LibrarySkill) -> URL {
        skill.path.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
    }

    /// Claude Code finds this skill by itself: the project's `.claude` folders, or a personal skill once
    /// `syncAgents` linked them in this VM. On an SSH server the iPhone's personal skills are not there.
    public func claudeCodeReads(_ skill: LibrarySkill, vm: Bool) -> Bool {
        switch skill.scope {
        case .project: return skill.readers.contains(.claudeCode)
        case .global: return vm && !bridgedKey.isEmpty
        case .builtIn: return false
        }
    }

    /// Agent CLIs that see the skill by themselves now: personal skills reach all of them once linked in the VM.
    public func agentsSeeing(_ skill: LibrarySkill) -> [SkillAgent] {
        skill.scope == .global && !bridgedKey.isEmpty ? SkillAgent.allCases : skill.readers
    }

    /// Links every personal skill into the folders Claude Code, Codex, Copilot and Cursor read in the terminal VM,
    /// for every account (AgentSkillBridge.script): once per VM and again when the personal skills change.
    /// Never starts the VM. Returns whether the links are in place.
    @discardableResult
    public func syncAgents(force: Bool = false) async -> Bool {
        let ssh = VMGuestSSH.shared
        guard ssh.isConnected else {
            bridgedKey = ""
            if force { bridgeNote = "Máy ảo terminal chưa chạy: skill được nối cho các agent khi máy ảo chạy." }
            return false
        }
        let key = VirtualMachineService.shared.terminalDistro.name + "|"
            + skills.filter { $0.scope == .global }.map(\.name).sorted().joined(separator: ",")
        guard !bridging else { return !bridgedKey.isEmpty }
        guard force || key != bridgedKey else { return true }
        bridging = true
        defer { bridging = false }
        let result = await ssh.run(AgentSkillBridge.script(), timeout: 90)
        guard let counts = AgentSkillBridge.parse(result.output) else {
            bridgeNote = "Chưa nối được skill cho các agent trong máy ảo (mã \(result.code))."
            return false
        }
        bridgedKey = key
        bridgedAt = Date()
        bridgeNote = "\(counts.total) skill dùng chung: Claude Code, Codex, Copilot, Cursor trong máy ảo đều thấy"
            + (counts.adopted > 0 ? "; \(counts.adopted) skill agent tạo trong máy ảo đã vào thư viện chung" : "")
        // Skills that moved out of the VM disk are new personal skills for the library.
        if counts.adopted > 0, let root = loadedRoot { await reload(projectRoot: root, force: true) }
        return true
    }

    /// Removes a skill: its folder (or command file), and the links to it in the skill folders. Built-in ones stay.
    public func delete(_ skill: LibrarySkill, projectRoot: URL) async throws {
        guard skill.scope != .builtIn else { return }
        let fm = FileManager.default
        let folders = Self.folders(projectRoot: projectRoot, home: Self.homeFolder)
        if skill.isCommand {
            try fm.removeItem(at: skill.path)
        } else {
            let real = Self.realFolder(of: skill)
            let bases = folders.filter { !$0.commands }.map { $0.url.resolvingSymlinksInPath().standardizedFileURL.path }
            guard bases.contains(real.deletingLastPathComponent().path) else { throw ManageError.notInLibrary }
            for folder in folders where !folder.commands {
                for entry in (try? fm.contentsOfDirectory(at: folder.url, includingPropertiesForKeys: nil)) ?? []
                where (try? fm.destinationOfSymbolicLink(atPath: entry.path)) != nil
                    && entry.resolvingSymlinksInPath().standardizedFileURL.path == real.path {
                    try? fm.removeItem(at: entry)
                }
            }
            try fm.removeItem(at: real)
        }
        await reload(projectRoot: projectRoot, force: true)
        // The VM's links to it are removed too.
        if skill.scope == .global { await syncAgents(force: true) }
    }

    /// Copies a project skill into the global folder, for every project and every agent.
    public func copyToGlobal(_ skill: LibrarySkill, projectRoot: URL) async throws {
        let fm = FileManager.default
        let source = Self.realFolder(of: skill)
        let target = Self.globalSkillsFolder.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        guard !skills.contains(where: { $0.scope == .global && $0.name == skill.name }),
              (try? fm.attributesOfItem(atPath: target.path)) == nil else { throw ManageError.exists(skill.name) }
        try fm.createDirectory(at: Self.globalSkillsFolder, withIntermediateDirectories: true)
        try fm.copyItem(at: source, to: target)
        await reload(projectRoot: projectRoot, force: true)
        await syncAgents(force: true)
    }

    /// Saves an edited SKILL.md (or command file); the previous text stays as `.bak`.
    public func update(_ skill: LibrarySkill, text: String, projectRoot: URL) async throws {
        let file = skill.path.resolvingSymlinksInPath()
        let backup = file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".bak")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.copyItem(at: file, to: backup)
        try text.write(to: file, atomically: true, encoding: .utf8)
        await reload(projectRoot: projectRoot, force: true)
    }

    /// An app quick command (`/fix`, or one the user made) saved as a SKILL.md, so the agent CLIs can use it too.
    public func saveQuickCommand(_ command: AgentSkill, projectRoot: URL, global: Bool) async throws -> LibrarySkill? {
        let name = String(command.slashCommand.drop { $0 == "/" })
        let summary = command.title.isEmpty || command.title == command.slashCommand ? command.summary : command.title
        let description = summary.replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\n", with: " ")
        let markdown = "---\nname: \(name)\ndescription: \"\(description)\"\n---\n# \(command.title)\n\n\(command.instruction)\n"
        let saved = try save(markdown: markdown, projectRoot: projectRoot, global: global)
        await reload(projectRoot: projectRoot, force: true)
        if global { await syncAgents(force: true) }
        return saved
    }

    nonisolated static func scan(folder: URL, source: String, commands: Bool) -> [LibrarySkill] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: folder.path) else { return [] }
        var files: [(URL, String)] = []
        if commands {
            // .claude/commands/x.md → /x, sub/y.md → /sub:y
            let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            while let url = enumerator?.nextObject() as? URL, files.count < 200 {
                guard url.pathExtension.lowercased() == "md" else { continue }
                let rel = url.path.replacingOccurrences(of: folder.path + "/", with: "")
                let name = String(rel.dropLast(3)).replacingOccurrences(of: "/", with: ":")
                files.append((url, name))
            }
        } else {
            // Hidden folders are an install in progress or the previous copy of a skill (/add-skill).
            for dir in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] {
                let file = dir.appendingPathComponent("SKILL.md")
                if fm.fileExists(atPath: file.path) { files.append((file, dir.lastPathComponent)) }
            }
        }
        return files.prefix(200).compactMap { entry in
            let (url, fallback) = entry
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count < 512 * 1024,
                  let text = String(data: data, encoding: .utf8) else { return nil }
            let (meta, body) = parseFrontMatter(text)
            let name = (meta["name"] ?? fallback).trimmingCharacters(in: .whitespaces).lowercased()
                .replacingOccurrences(of: " ", with: "-")
            guard !name.isEmpty else { return nil }
            let firstLine = body.split(separator: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty && !$0.hasPrefix("#") }
            let description = meta["description"] ?? firstLine.map(String.init) ?? ""
            return LibrarySkill(id: url.path, name: name, description: String(description.prefix(400)),
                                body: String(body.prefix(16_000)), source: source, path: url,
                                modelInvocable: (meta["disable-model-invocation"] ?? "false").lowercased() != "true",
                                isCommand: commands)
        }
    }

    /// Minimal YAML front matter: `key: value` lines between `---` fences (quotes stripped).
    nonisolated static func parseFrontMatter(_ text: String) -> ([String: String], String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        guard normalized.hasPrefix("---\n"), let end = normalized.range(of: "\n---", range: normalized.index(normalized.startIndex, offsetBy: 4)..<normalized.endIndex) else {
            return ([:], normalized)
        }
        let header = normalized[normalized.index(normalized.startIndex, offsetBy: 4)..<end.lowerBound]
        var meta: [String: String] = [:]
        for line in header.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let first = value.first, first == "\"" || first == "'", value.last == first {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty { meta[key] = value }
        }
        var bodyStart = end.upperBound
        if let newline = normalized[bodyStart...].firstIndex(of: "\n") { bodyStart = normalized.index(after: newline) }
        return (meta, String(normalized[bodyStart...]))
    }

    // MARK: - Retrieval

    public func skill(named slash: String) -> LibrarySkill? {
        let name = slash.hasPrefix("/") ? String(slash.dropFirst()) : slash
        return skills.first { $0.name == name.lowercased() }
    }

    /// Top matches for a request (only skills the model may pick itself). A skill about the project's stack ranks
    /// higher, but only when the request itself matches it a little.
    public func relevant(for prompt: String, limit: Int = 2) -> [LibrarySkill] {
        ranked(prompt).filter { $0.prompt > 0 && $0.prompt + 0.6 * $0.stack >= 2.2 }.prefix(limit).map { $0.skill }
    }

    /// The skill most about the project's stack among those the request did not pick (a request in Vietnamese
    /// rarely shares words with an English skill, the stack does).
    public func stackSkill(for prompt: String, excluding picked: [LibrarySkill]) -> LibrarySkill? {
        ranked(prompt).filter { $0.stack >= 2.2 && !picked.contains($0.skill) }.max { $0.stack < $1.stack }?.skill
    }

    /// BM25 of each skill for the request and for the stack words, best combined score first.
    private func ranked(_ prompt: String) -> [(skill: LibrarySkill, prompt: Double, stack: Double)] {
        let candidates = skills.filter { $0.modelInvocable && !$0.isCommand }
        guard autoUse, !candidates.isEmpty else { return [] }
        let docs = candidates.map { skill -> [String] in
            if let cached = tokenCache[skill.id] { return cached }
            let text = [String](repeating: AgentTextRanker.splitIdentifiers(skill.name), count: 3).joined(separator: " ")
                + " " + skill.description + " " + skill.description + " " + String(skill.body.prefix(1500))
            let tokens = AgentTextRanker.tokens(text)
            tokenCache[skill.id] = tokens
            return tokens
        }
        let scores = AgentTextRanker.bm25(query: AgentTextRanker.tokens(prompt), documents: docs)
        let stackWords = AgentTextRanker.tokens(stack.joined(separator: " ").replacingOccurrences(of: "-", with: " "))
        let stackScores = stackWords.isEmpty ? scores.map { _ in 0 } : AgentTextRanker.bm25(query: stackWords, documents: docs)
        return candidates.indices.map { (candidates[$0], scores[$0], stackScores[$0]) }
            .sorted { $0.1 + 0.6 * $0.2 > $1.1 + 0.6 * $1.2 }
    }

    /// "skill", "kỹ năng": the user is asking about the skills themselves (what is installed, which to use).
    public nonisolated static func asksAboutSkills(_ prompt: String) -> Bool {
        let lowered = prompt.lowercased()
        return ["skill", "kỹ năng", "kĩ năng", "ky nang", "plugin"].contains { lowered.contains($0) }
    }

    /// Every skill by name, in a few hundred bytes: the system prompt puts it next to the rules, so even a small
    /// endpoint (a free model's 5 KB prompt, where the full library section is cut away) knows what is installed.
    /// `quickCommands` are the app's own slash commands (/fix, /ui…). Empty when nothing is installed.
    public func compactIndex(quickCommands: [String], bytes: Int = 900) -> String {
        guard !skills.isEmpty || !quickCommands.isEmpty else { return "" }
        let grouped = Dictionary(grouping: skills, by: \.scope)
        var lines = ["Skills in Cityiscoding (the system's complete skill list; when asked what skills exist, list every group below with its count, the quick commands included, and never say none are provided). The user calls one with /name, matching ones are applied automatically:"]
        let scopes: [(LibrarySkillScope, String)] = [(.project, "project"), (.global, "personal, every project"), (.builtIn, "built in")]
        for (scope, label) in scopes {
            let names = (grouped[scope] ?? []).map { "/" + $0.name }
            if !names.isEmpty { lines.append("- \(label) (\(names.count)): " + names.joined(separator: " ")) }
        }
        if !quickCommands.isEmpty {
            lines.append("- app quick commands, built into Cityiscoding (\(quickCommands.count), count them as skills): " + quickCommands.joined(separator: ", "))
        }
        if !stack.isEmpty { lines.append("- project stack: " + stack.joined(separator: ", ")) }
        // What the user calls the app's "skills" beyond SKILL.md folders (asked on 2026-12-07: graphify, auto skills
        // and rules were missing from every model's answer).
        lines.append("- Cityiscoding features (also count them when asked about skills): graphify knowledge graph of the project (`graphify query \"<question>\"`, `graphify path A B`, `graphify explain X`; summary in .cityiscoding/PROJECT_MAP.md); auto skills (the stack's official skills, installed into .cityiscoding/auto-skills; /autoskills runs npx autoskills); /learn saves a finished conversation as a new skill; rules and roles applied automatically (AGENTS.md, CLAUDE.md, .cursor/rules, .claude/rules, .github/instructions, .cityiscoding/rules, .cityiscoding/roles, global rules from the Rules screen); project memory .cityiscoding/agent-memory.md.")
        lines.append("Search and install more: /find-skills <keywords>, /add-skill owner/repo@skill.")
        let text = lines.joined(separator: "\n")
        guard text.utf8.count > bytes else { return text }
        return String(decoding: text.utf8.prefix(bytes), as: UTF8.self) + "…"
    }

    /// Prompt section: a one-line index of every skill + the full text of the ones that match (or were typed).
    public func promptSection(for prompt: String, explicit: [LibrarySkill]) -> String {
        guard !skills.isEmpty else { return "" }
        // BM25 scores stay low while the library is small, so a request that talks about skills also gets find-skills.
        let asksForSkills = autoUse && Self.asksAboutSkills(prompt)
        let finder = asksForSkills ? skills.filter { $0.name == Self.findSkillsBuiltIn.name } : []
        let picked = (explicit + relevant(for: prompt) + finder).reduce(into: [LibrarySkill]()) { list, skill in
            if !list.contains(where: { $0.id == skill.id }) { list.append(skill) }
        }
        var parts: [String] = []
        // A question about the skills lists all of them; otherwise the first 40 (the compact index names the rest).
        let index = skills.prefix(Self.asksAboutSkills(prompt) ? 200 : 40).map { "- /\($0.name): \($0.description.prefix(110))" }.joined(separator: "\n")
        let stackLine = stack.isEmpty ? "" : "Project stack (detected from its manifests): \(stack.joined(separator: ", ")).\n"
        parts.append(Self.sectionTitle + " (SKILL.md, \(skills.count)). \(stackLine)Follow a skill's steps instead of improvising when it fits the task; the user can call one with /name:\n" + index)
        for skill in picked.prefix(3) {
            var body = skill.body
            if body.count > 5000 { body = String(body.prefix(5000)) + "\n…" }
            parts.append("=== Skill /\(skill.name) (\(skill.source), \(skill.path.lastPathComponent)) ===\n\(body)")
        }
        if let extra = stackSkill(for: prompt, excluding: picked) {
            let excerpt: String = extra.body.count > 1500 ? String(extra.body.prefix(1500)) + "\n…" : extra.body
            parts.append("=== Skill /\(extra.name) — about this project's stack (excerpt; follow it for code in that stack) ===\n" + excerpt)
        }
        if !suggestions.isEmpty {
            parts.append("Not installed, on skills.sh for this stack (when one would clearly help, suggest `/add-skill <spec>` to the user):\n"
                         + suggestions.prefix(4).map { "- \($0.spec) (\($0.installs) installs)" }.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    /// A custom command typed by the user (`/name args`): its template with `$ARGUMENTS`, `$1`… filled in.
    public static func expand(command: LibrarySkill, arguments: String) -> String {
        var text = command.body
        let args = arguments.split(separator: " ").map(String.init)
        text = text.replacingOccurrences(of: "$ARGUMENTS", with: arguments)
        for (i, arg) in args.enumerated().reversed() { text = text.replacingOccurrences(of: "$\(i + 1)", with: arg) }
        return text
    }

    // MARK: - Writing skills (/learn)

    /// Saves (or merges into) the skill's SKILL.md. A skill of that name is updated where it is; a new project skill
    /// goes to `.agents/skills/<name>` with a link in `.claude/skills` (every agent CLI reads one of them), a new
    /// global one to the global folder. An existing skill keeps a `.bak` of its previous text.
    @discardableResult
    public func save(markdown: String, projectRoot: URL, global: Bool) throws -> LibrarySkill? {
        let (meta, _) = Self.parseFrontMatter(markdown)
        let raw = (meta["name"] ?? "skill-\(Int(Date().timeIntervalSince1970))").lowercased()
        let name = String(raw.map { $0.isLetter || $0.isNumber ? $0 : "-" }).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard !name.isEmpty else { return nil }
        let scope: LibrarySkillScope = global ? .global : .project
        let existing = skills.first { $0.name == name && $0.scope == scope && !$0.isCommand && $0.source != "auto (stack)" }
        let folder = existing.map(Self.realFolder(of:))
            ?? (global ? Self.globalSkillsFolder : projectRoot.appendingPathComponent(".agents/skills", isDirectory: true))
                .appendingPathComponent(name, isDirectory: true)
        let base = folder.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("SKILL.md")
        if FileManager.default.fileExists(atPath: file.path) {
            let backup = folder.appendingPathComponent("SKILL.md.bak")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: file, to: backup)
        }
        try markdown.write(to: file, atomically: true, encoding: .utf8)
        if !global { AgentSkillBridge.linkProjectSkill(folder, projectRoot: projectRoot) }
        loadedAt = .distantPast
        if global { bridgedKey = "" }
        return Self.scan(folder: base, source: global ? "global" : "project", commands: false).first { $0.name == name }
    }

    /// Prompt asking the current model to distil one reusable skill from the conversation (AutoSkill's extract step:
    /// add / merge / discard, in the SKILL.md format).
    public func learnPrompt(conversation: String, focus: String) -> String {
        let existing = skills.prefix(40).map { "- \($0.name): \($0.description.prefix(100))" }.joined(separator: "\n")
        return """
        Extract ONE reusable skill from the conversation below, so any coding model can repeat this kind of task later without rediscovering it.
        \(focus.isEmpty ? "" : "Focus: \(focus)\n")Existing skills (if the new one overlaps, MERGE: reuse that exact name and write the improved full skill):
        \(existing.isEmpty ? "(none)" : existing)

        Reply with ONLY a SKILL.md document, no code fences:
        ---
        name: short-kebab-case-name
        description: one sentence saying when to use it (this is what retrieval matches)
        ---
        # Title
        ## When to use
        ## Steps
        (numbered, concrete: files, commands, checks; no project-specific secrets)
        ## Pitfalls

        If nothing in the conversation is reusable, reply exactly DISCARD.

        Conversation:
        \(conversation.suffix(24_000))
        """
    }

    // MARK: - autoskills (curated skills for the detected stack, run in the terminal VM)

    public func runAutoskills(projectGuestPath: String) async -> String {
        guard await AlpineRuntimeService.shared.prepare(), VMGuestSSH.shared.isConnected else {
            return "Máy ảo terminal chưa sẵn sàng."
        }
        note = "Đang chạy npx autoskills…"
        let quoted = SSHWorkspaceService.shellQuote(projectGuestPath)
        let result = await VMGuestSSH.shared.run("""
        command -v npx >/dev/null 2>&1 || apk --wait 600 add --no-cache nodejs npm >/dev/null 2>&1
        cd \(quoted) || exit 2
        npx --yes autoskills -y --agent claude-code 2>&1 | tail -n 40
        """, timeout: 15 * 60)
        note = result.code == 0 ? "autoskills xong." : "autoskills lỗi (mã \(result.code))."
        loadedAt = .distantPast
        return ClaudeCodeSSHService.stripANSI(result.output)
    }
}
