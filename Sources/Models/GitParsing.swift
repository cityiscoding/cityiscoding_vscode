import Foundation

/// The state of a real git repository, parsed from the output of the git commands run in the VM.
public struct GitRepoSnapshot: Equatable, Sendable {
    public struct Change: Equatable, Identifiable, Sendable {
        public var id: String { path }
        public var path: String
        /// M modified, A added, D deleted, R renamed, U untracked, ! conflicted.
        public var badge: String
        public var staged: Bool
    }

    public struct Commit: Equatable, Identifiable, Sendable {
        public var id: String { sha }
        public var sha: String
        public var author: String
        public var when: String
        public var subject: String
        /// On no remote branch yet.
        public var unpushed: Bool
    }

    public var branch = ""
    public var upstream = ""
    public var ahead = 0
    public var behind = 0
    /// `origin`, without any user name or token that was written into it.
    public var remote = ""
    public var changes: [Change] = []
    /// Every changed path git reported; `changes` keeps only the first `GitParsing.statusLineCap`.
    public var changesTotal = 0
    public var commits: [Commit] = []
    public var branches: [String] = []
    /// Branch and history are known, the list of changes is still being read.
    public var changesPending = false

    public init() {}

    /// Commits that GitHub does not have.
    public var unpushedCount: Int { max(ahead, commits.filter(\.unpushed).count) }

    /// `owner/repo` when the remote is on github.com.
    public var githubSlug: String? { GitParsing.githubSlug(remote) }

    public var webURL: URL? { githubSlug.flatMap { URL(string: "https://github.com/" + $0) } }
}

/// What a clone is doing right now, or why it failed.
public struct CloneStatus: Equatable {
    public var repo: String
    public var stage: String
    /// "1.20 MiB | 300.00 KiB/s" while downloading.
    public var detail = ""
    /// nil while the size of the work is not known yet.
    public var fraction: Double?
    public var error: String?

    public init(repo: String, stage: String, detail: String = "", fraction: Double? = nil, error: String? = nil) {
        self.repo = repo
        self.stage = stage
        self.detail = detail
        self.fraction = fraction
        self.error = error
    }
}

public enum GitParsing {
    /// The newest step of `git clone --progress` output (a running step ends its line with a carriage return),
    /// as a share of the whole clone.
    public static func cloneProgress(_ text: String) -> (stage: String, detail: String, fraction: Double)? {
        let steps: [(marker: String, stage: String, from: Double, to: Double)] = [
            ("Receiving objects:", "Đang tải dữ liệu từ GitHub", 0.05, 0.70),
            ("Resolving deltas:", "Đang ghép dữ liệu", 0.70, 0.82),
            ("Updating files:", "Đang tạo các tệp", 0.82, 0.90)
        ]
        for line in text.components(separatedBy: .newlines).reversed() {
            if line.contains("Cityiscoding: verify") { return ("Đang kiểm tra bản chép", "", 0.96) }
            if line.contains("Cityiscoding: copy") { return ("Đang chép sang thư mục dự án", "", 0.91) }
            for step in steps {
                guard let marker = line.range(of: step.marker) else { continue }
                let rest = line[marker.upperBound...]
                guard let percentSign = rest.firstIndex(of: "%"),
                      let percent = Double(rest[..<percentSign].trimmingCharacters(in: .whitespaces)) else { continue }
                var detail = ""
                if let size = rest.range(of: "), ") {
                    detail = String(rest[size.upperBound...]).replacingOccurrences(of: ", done.", with: "")
                        .trimmingCharacters(in: .whitespaces)
                }
                return (step.stage, detail, step.from + (step.to - step.from) * min(max(percent, 0), 100) / 100)
            }
        }
        return nil
    }

    /// Sections of the status script, each introduced by `__NAME__` on its own line.
    public static func sections(_ output: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        var name = ""
        for line in output.components(separatedBy: "\n") {
            if line.hasPrefix("__"), line.hasSuffix("__"), line.count > 4 {
                name = String(line.dropFirst(2).dropLast(2))
                result[name] = []
            } else if !name.isEmpty, !line.isEmpty {
                result[name, default: []].append(line)
            }
        }
        return result
    }

    public static func snapshot(from output: String) -> GitRepoSnapshot? {
        let parts = sections(output)
        guard let status = parts["STATUS"], !status.isEmpty else { return nil }
        var snapshot = GitRepoSnapshot()
        for line in status {
            if line.hasPrefix("## ") {
                header(String(line.dropFirst(3)), into: &snapshot)
            } else if let change = change(line) {
                snapshot.changes.append(change)
            }
        }
        snapshot.remote = withoutCredentials(parts["REMOTE"]?.first ?? "")
        let unpushed = Set(parts["UNPUSHED"] ?? [])
        snapshot.commits = (parts["LOG"] ?? []).compactMap { line in
            let fields = line.components(separatedBy: "\u{1F}")
            guard fields.count >= 4 else { return nil }
            return GitRepoSnapshot.Commit(sha: fields[0], author: fields[1], when: fields[2], subject: fields[3...].joined(separator: " "),
                                          unpushed: unpushed.contains(fields[0]))
        }
        snapshot.branches = parts["BRANCHES"] ?? []
        let listed = status.filter { !$0.hasPrefix("## ") }.count
        snapshot.changesTotal = max(listed, (parts["TOTAL"]?.first.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? 1) - 1)
        return snapshot
    }

    /// `main...origin/main [ahead 1, behind 2]`, `main`, `No commits yet on main`, `HEAD (no branch)`.
    static func header(_ text: String, into snapshot: inout GitRepoSnapshot) {
        var rest = text
        if let open = rest.range(of: " [") {
            let flags = rest[open.upperBound...].dropLast()
            for part in flags.components(separatedBy: ", ") {
                if part.hasPrefix("ahead ") { snapshot.ahead = Int(part.dropFirst(6)) ?? 0 }
                if part.hasPrefix("behind ") { snapshot.behind = Int(part.dropFirst(7)) ?? 0 }
            }
            rest = String(rest[..<open.lowerBound])
        }
        if rest.hasPrefix("No commits yet on ") { rest = String(rest.dropFirst(18)) }
        if let dots = rest.range(of: "...") {
            snapshot.branch = String(rest[..<dots.lowerBound])
            snapshot.upstream = String(rest[dots.upperBound...])
        } else {
            snapshot.branch = rest
        }
    }

    static func change(_ line: String) -> GitRepoSnapshot.Change? {
        guard line.count > 3 else { return nil }
        let characters = Array(line)
        let index = characters[0], work = characters[1]
        guard characters[2] == " " else { return nil }
        var path = String(characters[3...])
        if let arrow = path.range(of: " -> ") { path = String(path[arrow.upperBound...]) }
        if path.hasPrefix("\""), path.hasSuffix("\""), path.count >= 2 { path = String(path.dropFirst().dropLast()) }
        let badge: String
        if index == "?" {
            badge = "U"
        } else if index == "U" || work == "U" || (index == "A" && work == "A") || (index == "D" && work == "D") {
            badge = "!"
        } else if index == "D" || work == "D" {
            badge = "D"
        } else if index == "R" {
            badge = "R"
        } else if index == "A" {
            badge = "A"
        } else {
            badge = "M"
        }
        return GitRepoSnapshot.Change(path: path, badge: badge, staged: index != " " && index != "?")
    }

    /// `https://user:token@github.com/o/r.git` → `https://github.com/o/r.git`.
    public static func withoutCredentials(_ url: String) -> String {
        guard let scheme = url.range(of: "://") else { return url }
        let rest = url[scheme.upperBound...]
        let host = rest.prefix { $0 != "/" }
        guard let at = host.lastIndex(of: "@") else { return url }
        return String(url[..<scheme.upperBound]) + String(rest[rest.index(after: at)...])
    }

    /// Only a real github.com remote: the account token is never offered to any other host.
    public static func githubSlug(_ remote: String) -> String? {
        let url = withoutCredentials(remote)
        var path: Substring
        if url.hasPrefix("https://github.com/") {
            path = url.dropFirst("https://github.com/".count)
        } else if url.hasPrefix("git@github.com:") {
            path = url.dropFirst("git@github.com:".count)
        } else if url.hasPrefix("ssh://git@github.com/") {
            path = url.dropFirst("ssh://git@github.com/".count)
        } else {
            return nil
        }
        if path.hasSuffix(".git") { path = path.dropLast(4) }
        let parts = path.split(separator: "/")
        return parts.count == 2 ? parts.joined(separator: "/") : nil
    }

    /// A branch name that is safe to put in a command.
    public static func isSafeBranch(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && !name.hasPrefix("-") && !name.contains("..")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./".contains($0)) }
    }

    /// Turns a folder without `.git` into a clone of `slug` **without touching any file**: history is fetched and
    /// HEAD and the index are pointed at the remote branch (`reset --mixed`), so what differs shows up as local
    /// changes. Never a checkout, never a hard reset. `$G` carries the credential options of the caller.
    public static func adoptScript(slug: String, branch: String) -> String {
        let wanted = isSafeBranch(branch) ? branch : ""
        return """
        [ ! -e .git ] || { echo "Thư mục này đã có .git."; exit 2; }
        git init -q || exit 1
        undo() { rm -rf .git; exit 1; }
        \(heavyExcludeLines)
        git remote add origin https://github.com/\(slug).git || undo
        git $G fetch -q origin 2>&1 || undo
        B='\(wanted)'
        if [ -z "$B" ] || ! git rev-parse -q --verify "refs/remotes/origin/$B" >/dev/null; then
          H=$(git $G ls-remote --symref origin HEAD 2>/dev/null | sed -n 's#^ref: refs/heads/\\([^[:space:]]*\\)[[:space:]]*HEAD#\\1#p')
          [ -n "$H" ] && B="$H"
        fi
        [ -n "$B" ] || B=main
        git symbolic-ref HEAD "refs/heads/$B" || undo
        if git rev-parse -q --verify "refs/remotes/origin/$B" >/dev/null; then
          git reset -q --mixed "refs/remotes/origin/$B" || undo
          git branch -q --set-upstream-to="origin/$B" || true
          echo "Đã kết nối kho GitHub: nhánh $B. Các khác biệt so với GitHub hiện trong danh sách thay đổi."
        else
          echo "Repo trên GitHub chưa có commit: commit đầu tiên của bạn sẽ tạo nhánh $B."
        fi
        """
    }

    /// The refresh's sections without `git status`: the "## branch...upstream [ahead a, behind b]" line is built from
    /// refs, so `snapshot(from:)` reads it like status output.
    public static let quickStateScript = """
    git rev-parse --git-dir >/dev/null 2>&1 || exit 1
    export GIT_OPTIONAL_LOCKS=0
    B=$(git symbolic-ref --short -q HEAD) || B='HEAD (no branch)'
    U=$(git rev-parse --abbrev-ref '@{u}' 2>/dev/null) || U=''
    echo __REMOTE__; git remote get-url origin 2>/dev/null
    echo __STATUS__
    if [ -n "$U" ]; then
      set -- $(git rev-list --left-right --count "HEAD...$U" 2>/dev/null)
      if [ "${1:-0}" = 0 ] && [ "${2:-0}" = 0 ]; then printf '## %s...%s\n' "$B" "$U"
      else printf '## %s...%s [ahead %s, behind %s]\n' "$B" "$U" "${1:-0}" "${2:-0}"; fi
    else
      printf '## %s\n' "$B"
    fi
    echo __LOG__; git log -30 --pretty=format:'%h%x1f%an%x1f%ar%x1f%s' 2>/dev/null; echo
    echo __UNPUSHED__; git log --branches --not --remotes -100 --pretty=format:'%h' 2>/dev/null; echo
    echo __BRANCHES__; git branch --format='%(refname:short)' 2>/dev/null
    """

    /// At most this many status lines are sent back and listed; the total is still counted.
    public static let statusLineCap = 1500

    /// Caches and toolchain folders (a project kept in the Linux home has them) stay out of `git status` and
    /// `git add -A` through the repository's own exclude file, once; the user's .gitignore is not touched. Also
    /// turns on git's untracked cache, which saves most of a status on a big tree.
    public static let heavyExcludeLines = """
    X="$(git rev-parse --git-path info/exclude 2>/dev/null)"
    if [ -n "$X" ] && ! grep -qx '\(heavyExcludeMarker)' "$X" 2>/dev/null; then
      mkdir -p "$(dirname "$X")" && printf '%s\\n' '\(heavyExcludeMarker)' \(heavyExcludePatterns.joined(separator: " ")) >> "$X"
      git config core.untrackedCache true 2>/dev/null
    fi
    # What the app generates in .cityiscoding/ (the agents' project map, the agent's trash) is not part of the
    # project: it showed as a change and went into commits. Rules, roles, skills and agent memory there are the
    # user's and stay.
    if [ -n "$X" ]; then for p in /.cityiscoding/PROJECT_MAP.md /.cityiscoding/trash/; do grep -qxF "$p" "$X" 2>/dev/null || printf '%s\n' "$p" >> "$X"; done; fi
    """

    /// Before a command that writes the index. Another git (the terminal, a status) holds `.git/index.lock` for a
    /// moment: wait for it. A lock no running git owns is left by a git that was killed (an SSH timeout, the VM
    /// stopped): git never removes it itself and refuses every later commit ("Unable to create …/index.lock: File
    /// exists"), so it is removed, and that is said in the output.
    public static let indexLockGuard = """
    L="$(git rev-parse --git-path index.lock 2>/dev/null)"
    if [ -n "$L" ] && [ -e "$L" ]; then
      i=0
      while [ -e "$L" ] && [ $i -lt 30 ] && { pgrep -x git >/dev/null 2>&1 || ps -o comm= 2>/dev/null | grep -qx git; }; do sleep 0.5; i=$((i+1)); done
      if [ -e "$L" ] && ! { pgrep -x git >/dev/null 2>&1 || ps -o comm= 2>/dev/null | grep -qx git; }; then
        rm -f "$L" && echo "Cityiscoding: đã gỡ khoá .git/index.lock cũ (một lệnh git trước đó bị ngắt giữa chừng)."
      fi
    fi

    """

    /// The marker line of that block (the app's own clone writes the same block, so the script then skips it).
    public static let heavyExcludeMarker = "# cityiscoding: caches"
    public static let heavyExcludePatterns = [
        ".npm/", ".cache/", ".cargo/registry/", ".cargo/git/", ".rustup/", ".gradle/", ".m2/", ".bun/", ".yarn/cache/",
        ".pnpm-store/", ".vscode-server/", ".cursor-server/", "__pycache__/", ".pytest_cache/", ".mypy_cache/",
        ".3012-claude/", ".3012-codex/", ".3012meta/", ".ExternalMirror/"
    ]

    /// Removes token-looking strings from anything that is shown.
    public static func scrubbed(_ text: String) -> String {
        text.replacingOccurrences(of: #"(ghp|gho|ghu|ghs|github_pat)_[A-Za-z0-9_]{10,}"#, with: "•••", options: .regularExpression)
    }

    /// A short plain-language reason for a failed push or pull.
    public static func explain(_ output: String) -> String? {
        let text = output.lowercased()
        if text.contains("non-fast-forward") || text.contains("fetch first") || text.contains("rejected") && text.contains("behind") {
            return "GitHub có commit mới hơn: bấm Pull rồi Push lại."
        }
        if text.contains("authentication failed") || text.contains("could not read username") || text.contains("invalid username or password") {
            return "GitHub từ chối đăng nhập: kiểm tra tài khoản / token (cần quyền repo)."
        }
        if text.contains("403") || text.contains("permission to") { return "Tài khoản này không có quyền ghi vào repo." }
        if text.contains("repository not found") { return "Không tìm thấy repo trên GitHub (sai địa chỉ hoặc không có quyền)." }
        if text.contains("no configured push destination") || text.contains("does not appear to be a git repository") {
            return "Dự án chưa có remote origin: đặt địa chỉ repo GitHub trước."
        }
        if text.contains("could not resolve host") { return "Máy ảo không ra được mạng." }
        if text.contains("nothing to commit") { return "Không có thay đổi nào để commit." }
        if text.contains("conflict") { return "Có xung đột: mở các file đánh dấu !, sửa rồi commit." }
        if text.contains("diverged") || text.contains("not possible to fast-forward") {
            return "Máy và GitHub đã rẽ nhánh: cần merge hoặc rebase trong terminal."
        }
        return nil
    }
}
