import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// find-skills for every model: search skills.sh (the open agent skills directory) and install a skill from GitHub into
/// the project's `.claude/skills`, natively — no Node, no terminal VM. Mirrors `npx skills find` / `npx skills add`
/// (vercel-labs/skills 1.10): same search endpoint and ranking, same SKILL.md folder layout.
public enum SkillRegistry {
    /// One search hit: `id` is `owner/repo/skill`, `source` is `owner/repo`.
    public struct Hit: Equatable {
        public let id: String
        public let name: String
        public let source: String
        public let installs: Int

        /// The skill's folder name (last part of the id).
        public var skill: String { String(id.split(separator: "/").last ?? Substring(name)) }
        /// What `/add-skill` (and `npx skills add`) takes.
        public var spec: String { "\(source)@\(skill)" }
        public var url: String { "https://skills.sh/\(id)" }
    }

    public enum Failure: LocalizedError, Equatable {
        case badSpec(String)
        case http(String, Int)
        case notFound(String)
        case tooLarge(String)
        case badResponse(String)

        public var errorDescription: String? {
            switch self {
            case .badSpec(let spec): return "Không hiểu \"\(spec)\": dùng owner/repo@skill (ví dụ vercel-labs/skills@find-skills)."
            case .http(let url, let code): return "HTTP \(code): \(url)"
            case .notFound(let what): return "Không thấy \(what)."
            case .tooLarge(let what): return "Skill quá lớn để cài (\(what))."
            case .badResponse(let url): return "Phản hồi không đọc được: \(url)"
            }
        }
    }

    /// GET returning the body; injected so the logic is testable offline.
    public typealias Fetch = (URL) async throws -> Data

    public static let defaultFetch: Fetch = { url in
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("cityiscoding-skills", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.http(url.absoluteString, http.statusCode)
        }
        return data
    }

    // MARK: - Search

    static let searchBase = "https://skills.sh/api/search"

    /// The search API needs every term to match, so a multi-word query with few exact hits is retried with each word
    /// left out, and those partial hits (ranked by how many sub-queries found them) follow the exact ones.
    public static func find(_ query: String, fetch: Fetch = defaultFetch) async throws -> [Hit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let exact = try await search(trimmed, fetch: fetch)
        var terms: [String] = []
        for term in trimmed.split(whereSeparator: \.isWhitespace).map(String.init) where !terms.contains(term) { terms.append(term) }
        guard exact.count < 10, (2...6).contains(terms.count) else { return exact }
        var partials: [[Hit]] = []
        for index in terms.indices {
            let sub = terms.enumerated().filter { $0.offset != index }.map(\.element).joined(separator: " ")
            partials.append((try? await search(sub, fetch: fetch)) ?? [])
        }
        return merge(exact: exact, partials: partials)
    }

    static func search(_ query: String, fetch: Fetch) async throws -> [Hit] {
        var components = URLComponents(string: searchBase)!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        let url = components.url!
        guard let hits = parseSearch(try await fetch(url)) else { throw Failure.badResponse(url.absoluteString) }
        return hits
    }

    /// `{"skills": [{"id", "name", "installs", "source"}]}`.
    public static func parseSearch(_ data: Data) -> [Hit]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let skills = object["skills"] as? [[String: Any]] else { return nil }
        return skills.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty else { return nil }
            let installs = (item["installs"] as? Int) ?? (item["installs"] as? Double).map { Int($0) } ?? 0
            return Hit(id: clean(id), name: clean(item["name"] as? String ?? id), source: clean(item["source"] as? String ?? ""),
                       installs: installs)
        }
    }

    static func merge(exact: [Hit], partials: [[Hit]], limit: Int = 25) -> [Hit] {
        let seen = Set(exact.map(\.id))
        var candidates: [String: (hit: Hit, hits: Int, best: Int)] = [:]
        for list in partials {
            for (rank, hit) in list.enumerated() where !seen.contains(hit.id) {
                if let entry = candidates[hit.id] {
                    candidates[hit.id] = (entry.hit, entry.hits + 1, min(entry.best, rank))
                } else {
                    candidates[hit.id] = (hit, 1, rank)
                }
            }
        }
        let partial = candidates.values.sorted {
            $0.hits != $1.hits ? $0.hits > $1.hits : ($0.best != $1.best ? $0.best < $1.best : $0.hit.installs > $1.hit.installs)
        }.prefix(max(0, limit - exact.count)).map(\.hit)
        return exact + partial
    }

    /// Search results are shown to the model and the user: no control characters, bounded length.
    static func clean(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.map(Character.init).prefix(200))
    }

    /// "185.2K", "1.2M".
    public static func installsLabel(_ count: Int) -> String {
        switch count {
        case 1_000_000...: return String(format: "%.1fM", Double(count) / 1_000_000)
        case 1_000...: return String(format: "%.1fK", Double(count) / 1_000)
        default: return "\(count)"
        }
    }

    // MARK: - Install

    public struct Spec: Equatable {
        public let owner: String
        public let repo: String
        public let skill: String
    }

    /// `owner/repo@skill`, `owner/repo/skill`, `https://skills.sh/owner/repo/skill` or
    /// `https://github.com/owner/repo` + `@skill`.
    public static func parseSpec(_ raw: String) -> Spec? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://skills.sh/", "https://www.skills.sh/", "https://github.com/", "github.com/"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        var skill: String?
        if let at = text.lastIndex(of: "@") {
            skill = String(text[text.index(after: at)...])
            text = String(text[..<at])
        }
        if text.hasSuffix(".git") { text = String(text.dropLast(4)) }
        let parts = text.split(separator: "/").map(String.init)
        guard parts.count == 2 || (parts.count == 3 && skill == nil) else { return nil }
        let name = skill ?? (parts.count == 3 ? parts[2] : nil)
        let valid = { (part: String) in !part.isEmpty && part != "." && part != ".." && part.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } }
        guard let name, valid(parts[0]), valid(parts[1]), valid(name) else { return nil }
        return Spec(owner: parts[0], repo: parts[1], skill: name)
    }

    struct TreeEntry: Equatable {
        let path: String
        let size: Int
    }

    /// The blobs of a `git/trees/<ref>?recursive=1` answer.
    static func parseTree(_ data: Data) -> [TreeEntry]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tree = object["tree"] as? [[String: Any]] else { return nil }
        return tree.compactMap { item in
            guard item["type"] as? String == "blob", let path = item["path"] as? String else { return nil }
            return TreeEntry(path: path, size: item["size"] as? Int ?? 0)
        }
    }

    /// The folder of `skill` in a repository: a `SKILL.md` whose folder has the skill's name (the shortest such path:
    /// `skills/x` before `.claude/skills/x`), or the repository root when it is a single-skill repository named so.
    static func skillFolder(_ skill: String, in tree: [TreeEntry], repo: String) -> String? {
        let manifests = tree.map(\.path).filter { $0 == "SKILL.md" || $0.hasSuffix("/SKILL.md") }
        let named = manifests.filter { path in
            let folder = (path as NSString).deletingLastPathComponent
            return (folder as NSString).lastPathComponent.lowercased() == skill.lowercased()
        }
        if let best = named.min(by: { $0.count < $1.count }) { return (best as NSString).deletingLastPathComponent }
        if manifests.contains("SKILL.md"), repo.lowercased() == skill.lowercased() || manifests.count == 1 { return "" }
        return nil
    }

    /// SKILL.md files whose `name:` may be `skill` when no folder is named so, most likely first: folders whose name
    /// is part of the skill's name, then the shortest paths; at most 12 (each costs one download).
    static func nameCandidates(_ skill: String, in tree: [TreeEntry]) -> [String] {
        let wanted = skill.lowercased()
        let manifests = tree.map(\.path).filter { $0 == "SKILL.md" || $0.hasSuffix("/SKILL.md") }
        func partOfName(_ path: String) -> Bool {
            let folder = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent.lowercased()
            return !folder.isEmpty && wanted.contains(folder)
        }
        return manifests.sorted { a, b in
            partOfName(a) != partOfName(b) ? partOfName(a) : (a.count != b.count ? a.count < b.count : a < b)
        }.prefix(12).map { $0 }
    }

    /// `name:` of a SKILL.md front matter.
    static func frontMatterName(_ text: String) -> String? {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "---" else { return nil }
        for line in lines.dropFirst() {
            if line == "---" { break }
            guard line.hasPrefix("name:") else { continue }
            var value = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let q = value.first, q == "\"" || q == "'", value.last == q { value = String(value.dropFirst().dropLast()) }
            return value
        }
        return nil
    }

    /// What one skill folder may hold when installed (instructions, scripts, references; not a whole repository).
    static let maxFiles = 80
    static let maxBytes = 4 * 1024 * 1024

    /// Copies the skill's folder into `<destination>/<skill>`; the previous copy, if any, is kept as the hidden
    /// `.<skill>.bak` (hidden folders are not read as skills). Returns the folder written.
    @discardableResult
    public static func install(_ spec: Spec, into destination: URL, fetch: Fetch = defaultFetch) async throws -> URL {
        let api = "https://api.github.com/repos/\(spec.owner)/\(spec.repo)"
        // A name with a non-ASCII letter passes `parseSpec` but is no URL on iOS 15 / 16 (nil there, not a crash).
        guard let apiURL = URL(string: api) else { throw Failure.badResponse(api) }
        guard let repoInfo = try JSONSerialization.jsonObject(with: try await fetch(apiURL)) as? [String: Any],
              let branch = repoInfo["default_branch"] as? String, !branch.isEmpty else {
            throw Failure.badResponse(api)
        }
        let ref = branch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? branch
        let treeURL = URL(string: "\(api)/git/trees/\(ref)?recursive=1")!
        guard let tree = parseTree(try await fetch(treeURL)) else { throw Failure.badResponse(treeURL.absoluteString) }
        func raw(_ path: String) -> URL {
            URL(string: "https://raw.githubusercontent.com/\(spec.owner)/\(spec.repo)/\(ref)/" +
                (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path))!
        }
        var found = skillFolder(spec.skill, in: tree, repo: spec.repo)
        // skills.sh names a skill by its SKILL.md `name:`, which can differ from its folder
        // (vercel-labs/agent-skills: skills/react-best-practices is "vercel-react-best-practices").
        if found == nil {
            for path in nameCandidates(spec.skill, in: tree) {
                guard let text = String(data: try await fetch(raw(path)), encoding: .utf8),
                      frontMatterName(text)?.lowercased() == spec.skill.lowercased() else { continue }
                found = (path as NSString).deletingLastPathComponent
                break
            }
        }
        guard let folder = found else {
            throw Failure.notFound("skill \"\(spec.skill)\" trong \(spec.owner)/\(spec.repo)")
        }
        let prefix = folder.isEmpty ? "" : folder + "/"
        // A skill at the repository root takes only its own files, not the repository's other folders.
        let files = tree.filter { $0.path.hasPrefix(prefix) && (folder.isEmpty ? !$0.path.contains("/") : true) }
            .filter { entry in !entry.path.split(separator: "/").contains { $0 == ".." || $0 == ".git" } }
        guard files.count <= maxFiles else { throw Failure.tooLarge("\(files.count) file") }
        guard files.reduce(0, { $0 + $1.size }) <= maxBytes else { throw Failure.tooLarge("trên \(maxBytes / 1024 / 1024) MB") }

        let fm = FileManager.default
        let target = destination.appendingPathComponent(spec.skill, isDirectory: true)
        let staging = destination.appendingPathComponent(".\(spec.skill).installing", isDirectory: true)
        try? fm.removeItem(at: staging)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            for entry in files {
                let relative = String(entry.path.dropFirst(prefix.count))
                let data = try await fetch(raw(entry.path))
                let file = staging.appendingPathComponent(relative)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file)
            }
            guard fm.fileExists(atPath: staging.appendingPathComponent("SKILL.md").path) else {
                throw Failure.notFound("SKILL.md của \(spec.skill)")
            }
            let source = "source: https://github.com/\(spec.owner)/\(spec.repo)/tree/\(branch)/\(folder)\ninstalled: \(ISO8601DateFormatter().string(from: Date()))\n"
            try source.write(to: staging.appendingPathComponent(".cityiscoding-source"), atomically: true, encoding: .utf8)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
        let backup = destination.appendingPathComponent(".\(spec.skill).bak", isDirectory: true)
        if fm.fileExists(atPath: target.path) {
            try? fm.removeItem(at: backup)
            try fm.moveItem(at: target, to: backup)
        }
        try fm.moveItem(at: staging, to: target)
        return target
    }
}
