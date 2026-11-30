import Foundation

/// A rule file every agent has to follow, in whatever format the project already uses: `CLAUDE.md`, `AGENTS.md`,
/// Cursor's `.cursor/rules/*.mdc`, Claude's `.claude/rules`, Copilot instructions, or Cityiscoding's own folders.
public struct AgentRule: Identifiable, Equatable {
    /// Cursor's four kinds of rule.
    public enum Mode: String, Equatable, CaseIterable {
        /// Part of every request.
        case always
        /// Attached when a file in play matches one of the globs.
        case globs
        /// Listed by its description; attached when the request is about it.
        case onDemand
        /// Only when typed as `@rule:name`.
        case manual
    }

    public enum Scope: String, Equatable { case project, global }

    public var id: String
    public var name: String
    /// Project-relative path, or `~/…` for a global rule.
    public var source: String
    public var summary: String
    public var body: String
    public var mode: Mode
    public var globs: [String]
    public var scope: Scope
    /// Claude Code reads this file by itself.
    public var readByClaude: Bool
    /// Invisible characters removed from the file (a known way to hide instructions in a rule file).
    public var hiddenCharacters: Int
    public var path: URL?

    public init(id: String, name: String, source: String, summary: String = "", body: String, mode: Mode = .always,
                globs: [String] = [], scope: Scope = .project, readByClaude: Bool = false, hiddenCharacters: Int = 0,
                path: URL? = nil) {
        self.id = id
        self.name = name
        self.source = source
        self.summary = summary
        self.body = body
        self.mode = mode
        self.globs = globs
        self.scope = scope
        self.readByClaude = readByClaude
        self.hiddenCharacters = hiddenCharacters
        self.path = path
    }
}

/// How the agent should behave for this chat (reviewer, debugger, or the user's own).
public struct AgentRole: Identifiable, Equatable {
    public var id: String { name }
    public var name: String
    public var summary: String
    public var body: String
    public var source: String
    public var path: URL?

    public init(name: String, summary: String, body: String, source: String, path: URL? = nil) {
        self.name = name
        self.summary = summary
        self.body = body
        self.source = source
        self.path = path
    }
}

/// The rules of one request.
public struct AgentRuleSelection: Equatable {
    public struct Item: Equatable {
        public var rule: AgentRule
        public var reason: String
    }

    public var role: AgentRole?
    /// Lowest precedence first.
    public var applied: [Item] = []
    /// On-demand rules not attached, listed so the model can read one.
    public var available: [AgentRule] = []

    public init() {}

    public var isEmpty: Bool { role == nil && applied.isEmpty && available.isEmpty }

    /// Names shown on the reply.
    public var labels: [String] {
        (role.map { ["vai trò " + $0.name] } ?? []) + applied.map(\.rule.source)
    }
}

public enum AgentRules {
    // MARK: - Where rules live

    /// Single instruction files at the project root: always applied.
    static let rootFiles = ["AGENTS.md", "CLAUDE.md", "CLAUDE.local.md", ".claude/CLAUDE.md", "GEMINI.md",
                            ".github/copilot-instructions.md", ".cursorrules", ".windsurfrules", ".clinerules"]
    static let ruleFolders = [".cursor/rules", ".claude/rules", ".github/instructions", ".cityiscoding/rules",
                              ".agents/rules", ".clinerules", ".windsurf/rules"]
    static let roleFolders = [".cityiscoding/roles", ".claude/agents", ".github/chatmodes"]
    private static let maxFileBytes = 256 * 1024
    private static let maxFiles = 200

    /// Every rule and role of the project and of the user's home folders. `homes` are folders that hold
    /// `.cityiscoding/` and `.claude/` (global rules).
    public static func scan(project: URL?, homes: [URL]) -> (rules: [AgentRule], roles: [AgentRole]) {
        var rules: [AgentRule] = []
        var roles: [AgentRole] = []
        var seen: Set<String> = []

        var visitedHomes: Set<String> = []
        for home in homes where visitedHomes.insert(home.resolvingSymlinksInPath().path).inserted {
            for file in [".claude/CLAUDE.md", ".cityiscoding/AGENTS.md"] {
                if let rule = load(file: home.appendingPathComponent(file), relative: file, root: home, scope: .global) {
                    if seen.insert(rule.id).inserted { rules.append(rule) }
                }
            }
            for folder in [".cityiscoding/rules", ".claude/rules"] {
                for (url, relative) in files(in: home.appendingPathComponent(folder), prefix: folder) {
                    if let rule = load(file: url, relative: relative, root: home, scope: .global), seen.insert(rule.id).inserted {
                        rules.append(rule)
                    }
                }
            }
            for folder in [".cityiscoding/roles", ".claude/agents"] {
                for (url, relative) in files(in: home.appendingPathComponent(folder), prefix: folder) {
                    if let role = loadRole(file: url, source: "~/" + relative, root: home),
                       !roles.contains(where: { $0.name == role.name }) {
                        roles.append(role)
                    }
                }
            }
        }

        if let project {
            for file in rootFiles {
                if let rule = load(file: project.appendingPathComponent(file), relative: file, root: project, scope: .project),
                   seen.insert(rule.id).inserted {
                    rules.append(rule)
                }
            }
            for folder in ruleFolders {
                for (url, relative) in files(in: project.appendingPathComponent(folder), prefix: folder) {
                    if let rule = load(file: url, relative: relative, root: project, scope: .project), seen.insert(rule.id).inserted {
                        rules.append(rule)
                    }
                }
            }
            for folder in roleFolders {
                for (url, relative) in files(in: project.appendingPathComponent(folder), prefix: folder) {
                    // A project's role replaces a global one of the same name.
                    if let role = loadRole(file: url, source: relative, root: project) {
                        roles.removeAll { $0.name == role.name }
                        roles.append(role)
                    }
                }
            }
        }
        return (rules, roles)
    }

    /// `AGENTS.md` / `CLAUDE.md` of the sub-folders that hold one of `files`: they apply to that folder only.
    public static func nested(project: URL, files: [String]) -> [AgentRule] {
        var folders: [String] = []
        for file in files {
            var parts = file.split(separator: "/").map(String.init)
            guard !parts.contains(".."), parts.count > 1 else { continue }
            parts.removeLast()
            while !parts.isEmpty {
                let folder = parts.joined(separator: "/")
                if !folders.contains(folder) { folders.append(folder) }
                parts.removeLast()
            }
        }
        var result: [AgentRule] = []
        for folder in folders.prefix(40) {
            for name in ["AGENTS.md", "CLAUDE.md"] {
                let relative = folder + "/" + name
                if var rule = load(file: project.appendingPathComponent(relative), relative: relative, root: project, scope: .project) {
                    rule.mode = .globs
                    rule.globs = [folder + "/**"]
                    result.append(rule)
                }
            }
        }
        return result
    }

    private static func files(in folder: URL, prefix: String) -> [(URL, String)] {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue,
              let names = try? FileManager.default.subpathsOfDirectory(atPath: folder.path) else { return [] }
        return names.sorted()
            .filter { ["md", "mdc"].contains(($0 as NSString).pathExtension.lowercased()) }
            .prefix(maxFiles)
            .map { (folder.appendingPathComponent($0), prefix + "/" + $0) }
    }

    /// The file's text, only if it really is inside `root` (a cloned project must not link to the user's secrets).
    private static func read(_ url: URL, inside root: URL) -> String? {
        let target = url.resolvingSymlinksInPath().standardizedFileURL.path
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard target.hasPrefix(base.hasSuffix("/") ? base : base + "/") else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target, isDirectory: &isDirectory), !isDirectory.boolValue,
              let size = (try? FileManager.default.attributesOfItem(atPath: target))?[.size] as? NSNumber,
              size.intValue <= maxFileBytes, let text = try? String(contentsOfFile: target, encoding: .utf8) else { return nil }
        return text
    }

    private static func load(file: URL, relative: String, root: URL, scope: AgentRule.Scope) -> AgentRule? {
        guard let raw = read(file, inside: root) else { return nil }
        let clean = sanitize(raw)
        var rule = parse(clean.text, relative: relative, scope: scope)
        rule.hiddenCharacters = clean.removed
        rule.path = file
        rule.body = expandImports(rule.body, from: file.deletingLastPathComponent(), root: root, depth: 0)
        return rule.body.isEmpty ? nil : rule
    }

    /// `@path/to/file.md` on its own line pulls that file in (CLAUDE.md imports).
    private static func expandImports(_ text: String, from folder: URL, root: URL, depth: Int) -> String {
        guard depth < 3, text.contains("@") else { return text }
        var inFence = false
        return text.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inFence.toggle() }
            guard !inFence, trimmed.hasPrefix("@"), !trimmed.contains(" "), trimmed.contains(".") else { return line }
            let path = String(trimmed.dropFirst())
            guard !path.hasPrefix("/"), !path.hasPrefix("~") else { return line }
            let url = folder.appendingPathComponent(path)
            guard let raw = read(url, inside: root) else { return line }
            return expandImports(sanitize(raw).text, from: url.deletingLastPathComponent(), root: root, depth: depth + 1)
        }.joined(separator: "\n")
    }

    // MARK: - Parsing

    /// Drops characters that are invisible in an editor but readable by a model.
    public static func sanitize(_ text: String) -> (text: String, removed: Int) {
        var scalars = String.UnicodeScalarView()
        var removed = 0
        for (index, scalar) in text.unicodeScalars.enumerated() {
            switch scalar.value {
            case 0xFEFF where index == 0:
                continue // byte order mark
            case 0x200B, 0x200E, 0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF, 0xE0000...0xE007F:
                removed += 1
            default:
                scalars.append(scalar)
            }
        }
        return (String(scalars), removed)
    }

    /// `---` front matter (keys lower-cased; lists given as `- x`, `[a, b]` or `a, b`) and the Markdown after it.
    public static func frontMatter(_ text: String) -> (meta: [String: String], body: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return ([:], normalized.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var meta: [String: String] = [:]
        var key = ""
        for line in lines[1..<end] {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("- "), !key.isEmpty {
                let item = unquote(String(trimmed.dropFirst(2)))
                meta[key] = (meta[key] ?? "").isEmpty ? item : meta[key]! + "," + item
                continue
            }
            guard let colon = trimmed.firstIndex(of: ":"), !trimmed.hasPrefix("#") else { continue }
            key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            var value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("["), value.hasSuffix("]") {
                value = splitList(String(value.dropFirst().dropLast())).joined(separator: ",")
            } else {
                value = unquote(value)
            }
            if value == "|" || value == ">" { value = "" }
            meta[key] = value
        }
        lines.removeSubrange(0...end)
        return (meta, lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.count >= 2, let first = trimmed.first, "\"'".contains(first), trimmed.last == first {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    /// Splits on commas that are not inside `{a,b}`.
    public static func splitList(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        for character in value {
            if character == "{" { depth += 1 }
            if character == "}" { depth -= 1 }
            if character == ",", depth <= 0 {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)
        return parts.map { unquote($0) }.filter { !$0.isEmpty }
    }

    public static func parse(_ text: String, relative: String, scope: AgentRule.Scope) -> AgentRule {
        let (meta, body) = frontMatter(text)
        let file = (relative as NSString).lastPathComponent
        let stem = file.replacingOccurrences(of: ".instructions.md", with: "").replacingOccurrences(of: ".mdc", with: "")
            .replacingOccurrences(of: ".md", with: "")
        let globs = splitList(meta["globs"] ?? meta["paths"] ?? meta["applyto"] ?? "")
        let summary = meta["description"] ?? ""
        let always = meta["alwaysapply"].map { $0.lowercased() == "true" }
        // Cursor's rules (`.mdc`) without `alwaysApply` or globs are not applied by themselves; neither is a Copilot
        // instruction file without `applyTo`. Any other plain file is meant to be followed.
        let selective = file.hasSuffix(".mdc") || relative.hasPrefix(".github/instructions/")
        let mode: AgentRule.Mode
        if always == true || globs.contains("**") || globs.contains("**/*") {
            mode = .always
        } else if !globs.isEmpty {
            mode = .globs
        } else if selective || always == false {
            mode = summary.isEmpty ? .manual : .onDemand
        } else {
            mode = .always
        }
        let readByClaude = relative.hasPrefix(".claude/") || relative == "CLAUDE.md" || relative == "CLAUDE.local.md"
            || relative.hasSuffix("/CLAUDE.md")
        let name = stem.lowercased().replacingOccurrences(of: " ", with: "-")
        return AgentRule(id: scope.rawValue + ":" + relative, name: name.hasPrefix(".") ? String(name.dropFirst()) : name,
                         source: scope == .global ? "~/" + relative : relative, summary: summary, body: body, mode: mode,
                         globs: globs, scope: scope, readByClaude: readByClaude)
    }

    private static func loadRole(file: URL, source: String, root: URL) -> AgentRole? {
        guard let raw = read(file, inside: root) else { return nil }
        let (meta, body) = frontMatter(sanitize(raw).text)
        guard !body.isEmpty else { return nil }
        let fallback = (file.lastPathComponent as NSString).deletingPathExtension.replacingOccurrences(of: ".chatmode", with: "")
        let name = (meta["name"] ?? fallback).trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: " ", with: "-")
        return AgentRole(name: name, summary: String((meta["description"] ?? "").prefix(200)), body: body, source: source, path: file)
    }

    // MARK: - Globs

    public static func regex(forGlob glob: String) -> String {
        var pattern = glob
        while pattern.hasPrefix("./") { pattern.removeFirst(2) }
        while pattern.hasPrefix("/") { pattern.removeFirst() }
        var out = "^"
        // A pattern without a folder matches the file name anywhere.
        if !pattern.contains("/") { out += "(?:.*/)?" }
        let characters = Array(pattern)
        var index = 0
        var braces = 0
        while index < characters.count {
            let character = characters[index]
            if character == "*" {
                if index + 1 < characters.count, characters[index + 1] == "*" {
                    index += 1
                    if index + 1 < characters.count, characters[index + 1] == "/" {
                        index += 1
                        out += "(?:.*/)?"
                    } else {
                        out += ".*"
                    }
                } else {
                    out += "[^/]*"
                }
            } else if character == "?" {
                out += "[^/]"
            } else if character == "{" {
                braces += 1
                out += "(?:"
            } else if character == "}", braces > 0 {
                braces -= 1
                out += ")"
            } else if character == ",", braces > 0 {
                out += "|"
            } else {
                out += NSRegularExpression.escapedPattern(for: String(character))
            }
            index += 1
        }
        return out + "$"
    }

    public static func matches(glob: String, path: String) -> Bool {
        path.range(of: regex(forGlob: glob), options: .regularExpression) != nil
    }

    /// File paths named in a request: `@src/a.ts`, `lib/util.py`, `index.html`.
    public static func paths(in text: String) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: #"(?<![\w/:.])@?((?:[\w.\-]+/)*[\w\-][\w.\-]*\.[A-Za-z][A-Za-z0-9]{0,7})(?![\w/])"#) else { return [] }
        let ns = text as NSString
        var result: [String] = []
        for match in expression.matches(in: text, range: NSRange(location: 0, length: min(ns.length, 20_000))) {
            let path = ns.substring(with: match.range(at: 1))
            if !result.contains(path) { result.append(path) }
            if result.count >= 40 { break }
        }
        return result
    }

    /// `@rule:name` typed in the request.
    public static func mentions(in text: String) -> Set<String> {
        guard let expression = try? NSRegularExpression(pattern: #"@rule:([\w.\-]+)"#) else { return [] }
        let ns = text as NSString
        return Set(expression.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range(at: 1)).lowercased() })
    }

    // MARK: - Selection

    /// `scores` ranks the on-demand rules against the request (same order as it is given); higher is more relevant.
    public static func select(rules: [AgentRule], role: AgentRole?, files: [String], request: String, disabled: Set<String> = [],
                              scores: (([AgentRule]) -> [Double])? = nil) -> AgentRuleSelection {
        let named = mentions(in: request)
        var selection = AgentRuleSelection()
        selection.role = role
        var applied: [(rank: Int, item: AgentRuleSelection.Item)] = []
        var waiting: [AgentRule] = []
        let lowered = request.lowercased()

        for rule in rules {
            if named.contains(rule.name) {
                applied.append((3, .init(rule: rule, reason: "bạn gọi @rule:\(rule.name)")))
                continue
            }
            if disabled.contains(rule.id) { continue }
            switch rule.mode {
            case .always:
                applied.append((rule.scope == .global ? 0 : 1, .init(rule: rule, reason: "luôn áp dụng")))
            case .globs:
                if let glob = rule.globs.first(where: { glob in files.contains { matches(glob: glob, path: $0) } }) {
                    applied.append((2, .init(rule: rule, reason: "khớp \(glob)")))
                }
            case .onDemand:
                if rule.name.count >= 4, lowered.contains(rule.name) {
                    applied.append((3, .init(rule: rule, reason: "được nhắc tên")))
                } else {
                    waiting.append(rule)
                }
            case .manual:
                break
            }
        }

        let ranks = scores?(waiting) ?? []
        let best = ranks.enumerated().filter { $0.element > 1.5 }.sorted { $0.element > $1.element }.prefix(2).map(\.offset)
        for (index, rule) in waiting.enumerated() {
            if best.contains(index) {
                applied.append((3, .init(rule: rule, reason: "liên quan tới yêu cầu")))
            } else {
                selection.available.append(rule)
            }
        }

        // The same text under two names (CLAUDE.md linking AGENTS.md) is sent once.
        var texts: Set<String> = []
        selection.applied = applied.enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element.item)
            .filter { texts.insert($0.rule.body.trimmingCharacters(in: .whitespacesAndNewlines)).inserted }
        return selection
    }

    // MARK: - Prompt text

    public static let header = "## Rules set by the user (binding)"

    private static func clip(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var cut = String(decoding: text.utf8.prefix(max(0, bytes - 40)), as: UTF8.self)
        while cut.hasSuffix("\u{FFFD}") { cut.removeLast() }
        return cut + "\n…(cut for size)"
    }

    /// Shares `room` between texts of the given sizes: small ones are kept whole, large ones split what is left.
    private static func shares(_ sizes: [Int], room: Int) -> [Int] {
        var result = Array(repeating: 0, count: sizes.count)
        var left = max(0, room)
        var remaining = sizes.count
        for index in sizes.indices.sorted(by: { sizes[$0] < sizes[$1] }) {
            result[index] = min(sizes[index], left / max(1, remaining))
            left -= result[index]
            remaining -= 1
        }
        return result
    }

    /// The block every model gets, at most about `bytes` long. The role and the always-on rules are served first.
    public static func render(_ selection: AgentRuleSelection, bytes: Int) -> String {
        guard !selection.isEmpty, bytes > 200 else { return "" }
        let intro = header + "\nFollow these while reasoning, while using tools and editing files, and in your answer. "
            + "If two disagree: the user's latest message wins, then the role, then rules for specific paths, then project rules, then global rules."

        struct Block { let title: String; let body: String; let path: String; let first: Bool }
        var blocks: [Block] = []
        if let role = selection.role {
            blocks.append(Block(title: "### Role: " + role.name, body: role.body, path: role.source, first: true))
        }
        for item in selection.applied {
            blocks.append(Block(title: "### " + item.rule.source + (item.rule.mode == .globs ? " (for \(item.rule.globs.joined(separator: ", ")))" : ""),
                                body: item.rule.body, path: item.rule.source,
                                first: item.rule.mode == .always || item.reason.hasPrefix("bạn gọi")))
        }
        var room = bytes - intro.utf8.count - blocks.reduce(0) { $0 + $1.title.utf8.count + 2 }

        var allowed = Array(repeating: 0, count: blocks.count)
        for important in [true, false] {
            let indices = blocks.indices.filter { blocks[$0].first == important }
            let given = shares(indices.map { blocks[$0].body.utf8.count }, room: room)
            for (position, index) in indices.enumerated() { allowed[index] = given[position] }
            room -= given.reduce(0, +)
        }

        var parts = [intro]
        for (index, block) in blocks.enumerated() {
            let whole = allowed[index] >= block.body.utf8.count
            if whole {
                parts.append(block.title + "\n" + block.body)
            } else if allowed[index] >= 200 {
                parts.append(block.title + "\n" + clip(block.body, bytes: allowed[index]) + "\nRead the rest with <read_file path=\"\(block.path)\"/>.")
            } else {
                parts.append(block.title + " — too large to include here; read it with <read_file path=\"\(block.path)\"/> before acting.")
            }
        }
        if !selection.available.isEmpty, room > 200 {
            let list = selection.available.prefix(30).map { "- \($0.source): \($0.summary.prefix(120))" }.joined(separator: "\n")
            parts.append(clip("### Other rules (read one with <read_file> when the task is about it)\n" + list, bytes: room))
        }
        parts.append("## End of rules")
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Writing

    /// A file name from what the user typed.
    public static func fileName(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
            .replacingOccurrences(of: "đ", with: "d")
        let mapped = folded.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }
        return String(String(mapped).split(separator: "-").joined(separator: "-").prefix(48))
    }

    /// The file name as typed (some tools pick rules by name), or nil when it cannot be one. Without a Markdown
    /// extension, `defaultExtension` is added.
    public static func validFileName(_ typed: String, defaultExtension: String) -> String? {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 100, !name.contains("/"), !name.contains("\\"), name != ".", name != "..",
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        if [".cursorrules", ".windsurfrules", ".clinerules"].contains(name) { return name }
        if ["md", "mdc", "txt"].contains((name as NSString).pathExtension.lowercased()) { return name }
        return name + "." + defaultExtension
    }

    /// The text of a new rule file, in Cursor's front-matter format (also read by Cursor itself).
    public static func fileText(mode: AgentRule.Mode, description: String, globs: String, body: String) -> String {
        let summary = description.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        var meta = ["---"]
        if !summary.isEmpty { meta.append("description: " + summary) }
        if mode == .globs { meta.append("globs: " + globs.trimmingCharacters(in: .whitespaces)) }
        meta.append("alwaysApply: " + (mode == .always ? "true" : "false"))
        meta.append("---")
        // A manual rule is told apart from an on-demand one by having no description.
        if mode == .manual { meta.removeAll { $0.hasPrefix("description:") } }
        return meta.joined(separator: "\n") + "\n\n" + body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }
}
