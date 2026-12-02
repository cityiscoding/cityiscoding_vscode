// Checks SkillRegistry (/find-skills, /add-skill) against canned skills.sh and GitHub answers.
// Built with: swiftc -parse-as-library Sources/Services/SkillRegistry.swift Tools/ci/skills-regression/main.swift
// `skills-test --live` also searches skills.sh and installs vercel-labs/skills@find-skills from GitHub.
import Foundation

func check(_ condition: Bool, _ message: String) {
    if !condition {
        print("FAIL: \(message)")
        exit(1)
    }
}

func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }

func searchAnswer(_ ids: [(String, Int)]) -> Data {
    json(["query": "q", "skills": ids.map { ["id": $0.0, "name": String($0.0.split(separator: "/").last!), "installs": $0.1,
                                            "source": $0.0.split(separator: "/").prefix(2).joined(separator: "/")] }])
}

@main
struct SkillsRegression {
    static func main() async throws {
        // MARK: Search: parse, exact hits first, partial hits ranked by how many sub-queries found them.
        let hits = SkillRegistry.parseSearch(searchAnswer([("twostraws/swiftui-agent-skill/swiftui-pro", 40187)]))!
        check(hits.count == 1 && hits[0].spec == "twostraws/swiftui-agent-skill@swiftui-pro"
              && hits[0].url == "https://skills.sh/twostraws/swiftui-agent-skill/swiftui-pro", "search hit fields: \(hits)")
        check(SkillRegistry.parseSearch(Data("<html>".utf8)) == nil, "an HTML error page is not a search answer")
        check(SkillRegistry.parseSearch(json(["skills": [["id": "a/b/c\u{1B}[31m", "installs": 5]]]))?.first?.id == "a/b/c[31m",
              "control characters are removed")

        var asked: [String] = []
        let fake: SkillRegistry.Fetch = { url in
            let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value ?? ""
            asked.append(q)
            switch q {
            case "swiftui performance audit": return searchAnswer([("dimillian/skills/swiftui-performance-audit", 10967)])
            case "performance audit": return searchAnswer([("x/y/perf-audit", 50), ("dimillian/skills/swiftui-performance-audit", 10967)])
            case "swiftui audit": return searchAnswer([("x/y/perf-audit", 50), ("z/w/ui-audit", 900)])
            case "swiftui performance": return searchAnswer([("z/w/ui-audit", 900)])
            default: return searchAnswer([])
            }
        }
        let found = try await SkillRegistry.find("swiftui performance audit", fetch: fake)
        check(asked.count == 4, "a short multi-word result asks once per left-out word: \(asked)")
        // Both partial hits were found twice, each at best rank 0: installs decide (900 before 50).
        check(found.map(\.id) == ["dimillian/skills/swiftui-performance-audit", "z/w/ui-audit", "x/y/perf-audit"],
              "exact first, then partial by hits, rank and installs: \(found.map(\.id))")
        asked = []
        _ = try await SkillRegistry.find("swift", fetch: fake)
        check(asked == ["swift"], "a one-word query is asked once")
        check(SkillRegistry.installsLabel(198926) == "198.9K" && SkillRegistry.installsLabel(1_250_000) == "1.2M"
              && SkillRegistry.installsLabel(42) == "42", "installs label")

        // MARK: Spec parsing
        let specs: [(String, SkillRegistry.Spec?)] = [
            ("vercel-labs/skills@find-skills", .init(owner: "vercel-labs", repo: "skills", skill: "find-skills")),
            ("twostraws/swiftui-agent-skill/swiftui-pro", .init(owner: "twostraws", repo: "swiftui-agent-skill", skill: "swiftui-pro")),
            ("https://skills.sh/dimillian/skills/swiftui-liquid-glass", .init(owner: "dimillian", repo: "skills", skill: "swiftui-liquid-glass")),
            ("https://github.com/owner/repo.git@thing", .init(owner: "owner", repo: "repo", skill: "thing")),
            ("owner/repo", nil), ("owner/../x@y", nil), ("a/b@c d", nil), ("a/b/c/d", nil), ("", nil),
        ]
        for (raw, expected) in specs {
            check(SkillRegistry.parseSpec(raw) == expected, "spec \(raw) → \(String(describing: SkillRegistry.parseSpec(raw)))")
        }

        // MARK: Picking the skill folder in a repository tree
        let tree = SkillRegistry.parseTree(json(["sha": "1", "tree": [
            ["path": "README.md", "type": "blob", "size": 10],
            ["path": "skills", "type": "tree"],
            ["path": "skills/find-skills/SKILL.md", "type": "blob", "size": 5472],
            ["path": "skills/find-skills/scripts/x.sh", "type": "blob", "size": 20],
            ["path": ".claude/skills/find-skills/SKILL.md", "type": "blob", "size": 1],
            ["path": "skills/other/SKILL.md", "type": "blob", "size": 1],
        ]]))!
        check(tree.count == 5, "only blobs are kept")
        check(SkillRegistry.skillFolder("find-skills", in: tree, repo: "skills") == "skills/find-skills", "shortest matching folder")
        check(SkillRegistry.skillFolder("missing", in: tree, repo: "skills") == nil, "unknown skill")
        let single = SkillRegistry.parseTree(json(["tree": [["path": "SKILL.md", "type": "blob", "size": 9],
                                                            ["path": "docs/a.md", "type": "blob", "size": 9]]]))!
        check(SkillRegistry.skillFolder("my-skill", in: single, repo: "my-skill") == "", "single-skill repository at the root")

        // MARK: Install into a folder: staging, the previous copy kept hidden, only the skill's own files
        let work = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("skills-test-\(UUID().uuidString)")
        let destination = work.appendingPathComponent(".claude/skills", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var raw: [String] = []
        let github: SkillRegistry.Fetch = { url in
            let text = url.absoluteString
            if text == "https://api.github.com/repos/vercel-labs/skills" { return json(["default_branch": "main"]) }
            if text.hasPrefix("https://api.github.com/repos/vercel-labs/skills/git/trees/main") {
                return json(["tree": [["path": "skills/find-skills/SKILL.md", "type": "blob", "size": 40],
                                      ["path": "skills/find-skills/scripts/x.sh", "type": "blob", "size": 20],
                                      ["path": "skills/other/SKILL.md", "type": "blob", "size": 1],
                                      ["path": "README.md", "type": "blob", "size": 5]]])
            }
            if text.hasPrefix("https://raw.githubusercontent.com/vercel-labs/skills/main/") {
                raw.append(String(text.dropFirst("https://raw.githubusercontent.com/vercel-labs/skills/main/".count)))
                return Data((text.hasSuffix("SKILL.md") ? "---\nname: find-skills\ndescription: d\n---\nbody\n" : "echo hi\n").utf8)
            }
            throw SkillRegistry.Failure.http(text, 404)
        }
        let spec = SkillRegistry.parseSpec("vercel-labs/skills@find-skills")!
        let target = try await SkillRegistry.install(spec, into: destination, fetch: github)
        check(raw.sorted() == ["skills/find-skills/SKILL.md", "skills/find-skills/scripts/x.sh"], "only the skill's files are downloaded: \(raw)")
        check(FileManager.default.fileExists(atPath: target.appendingPathComponent("scripts/x.sh").path), "subfolders kept")
        check(FileManager.default.fileExists(atPath: target.appendingPathComponent(".cityiscoding-source").path), "origin recorded")
        try "local edit".write(to: target.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        _ = try await SkillRegistry.install(spec, into: destination, fetch: github)
        let backup = destination.appendingPathComponent(".find-skills.bak/SKILL.md")
        check((try? String(contentsOf: backup, encoding: .utf8)) == "local edit", "the previous copy is kept as .find-skills.bak")
        let visible = try FileManager.default.contentsOfDirectory(atPath: destination.path).filter { !$0.hasPrefix(".") }
        check(visible == ["find-skills"], "no staging or backup folder visible to the skill scanner: \(visible)")

        let evil: SkillRegistry.Fetch = { url in
            if url.absoluteString.hasSuffix("/repos/a/b") { return json(["default_branch": "main"]) }
            if url.absoluteString.contains("/git/trees/") {
                return json(["tree": [["path": "s/x/SKILL.md", "type": "blob", "size": 1], ["path": "s/x/../../../escape", "type": "blob", "size": 1]]])
            }
            return Data("---\nname: x\n---\n".utf8)
        }
        _ = try await SkillRegistry.install(SkillRegistry.parseSpec("a/b@x")!, into: destination, fetch: evil)
        check(!FileManager.default.fileExists(atPath: work.appendingPathComponent("escape").path)
              && !FileManager.default.fileExists(atPath: destination.appendingPathComponent("escape").path), "a path with .. is never written")
        do {
            _ = try await SkillRegistry.install(SkillRegistry.parseSpec("vercel-labs/skills@nope")!, into: destination, fetch: github)
            check(false, "a missing skill must fail")
        } catch SkillRegistry.Failure.notFound {}

        if CommandLine.arguments.contains("--live") {
            let live = try await SkillRegistry.find("swiftui")
            check(!live.isEmpty, "live skills.sh search returns hits")
            print("live search: \(live.prefix(3).map { "\($0.spec) \(SkillRegistry.installsLabel($0.installs))" })")
            let installed = try await SkillRegistry.install(SkillRegistry.parseSpec("vercel-labs/skills@find-skills")!,
                                                           into: work.appendingPathComponent("live"))
            let text = try String(contentsOf: installed.appendingPathComponent("SKILL.md"), encoding: .utf8)
            check(text.contains("name: find-skills"), "live install wrote the real SKILL.md")
            print("live install: \(installed.path)")
        }
        try? FileManager.default.removeItem(at: work)
        print("skills regression passed")
    }
}
