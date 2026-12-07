import Foundation

/// Real git for a project that has a `.git` folder, run in the terminal VM: what is committed here is what the
/// terminal sees and what Push sends to GitHub.
@MainActor
public final class VMGitService: ObservableObject {
    public static let shared = VMGitService()

    public struct Outcome: Equatable {
        public var title: String
        public var ok: Bool
        public var hint: String
        public var output: String
    }

    @Published public private(set) var snapshot = GitRepoSnapshot()
    @Published public private(set) var busy = ""
    @Published public private(set) var outcome: Outcome?
    @Published public private(set) var problem = ""
    private var loadedRoot: URL?
    /// The folder `snapshot` describes.
    public var snapshotRoot: URL? { loadedRoot }

    private init() {}

    nonisolated public static func isRepository(_ root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path)
    }

    private func guestScript(_ root: URL, _ body: String) -> String {
        let directory = SSHWorkspaceService.shellQuote(AlpineRuntimeService.shared.guestPath(for: root))
        return """
        exec </dev/null
        command -v git >/dev/null 2>&1 || apk --wait 120 add --no-cache git >/dev/null 2>&1
        cd \(directory) || exit 3
        git config --global --get-all safe.directory 2>/dev/null | grep -qx '\\*' || git config --global --add safe.directory '*'
        export GIT_TERMINAL_PROMPT=0

        """ + body
    }

    private func run(_ root: URL, _ body: String, timeout: TimeInterval = 120) async -> (code: Int32, output: String) {
        guard VMGuestSSH.shared.isConnected else { return (-1, "Máy ảo terminal chưa sẵn sàng.") }
        let result = await VMGuestSSH.shared.run(guestScript(root, body), timeout: timeout)
        return (result.code, GitParsing.scrubbed(result.output))
    }

    private var refreshing: URL?
    private var refreshAgain = false

    /// Reads the repository state in the VM. The status list is capped (its total is still counted) and parsed off
    /// the main thread; a refresh asked for while one runs for the same folder becomes one more run after it.
    public func refresh(_ root: URL, quickFirst: Bool = false) async {
        if loadedRoot != root {
            loadedRoot = root
            snapshot = GitRepoSnapshot()
            outcome = nil
            problem = ""
        }
        guard FileManager.default.fileExists(atPath: root.path) else {
            snapshot = GitRepoSnapshot()
            problem = "Thư mục dự án không còn nữa."
            return
        }
        guard VMGuestSSH.shared.isConnected else {
            problem = "Dự án có kho Git. Mở tab Terminal và đợi máy ảo chạy để commit / push đúng."
            return
        }
        // A commit / push / pull refreshes when it ends; a status read beside it only slows it down.
        if refreshing == root || !busy.isEmpty {
            if refreshing == root { refreshAgain = true }
            return
        }
        refreshing = root
        defer { refreshing = nil }
        // First look at a project: branch, sync state and history come from refs alone (well under a second), the
        // list of changes follows. `git status` walks every file through the 9p share — 7 s and more for a clone
        // of 10 000 files (measured 2026-12-07: real 7.1 s+, sys 22.5 s) — and the panel showed nothing meanwhile.
        // Also after a command that changed the repository: the old list of changes would stay up for the length of
        // a status (the files just committed still listed).
        if snapshot.branch.isEmpty || quickFirst {
            let quick = await run(root, GitParsing.quickStateScript, timeout: 30)
            if quick.code == 0, loadedRoot == root, var parsed = GitParsing.snapshot(from: quick.output) {
                parsed.changesPending = true
                snapshot = parsed
            }
        }
        let started = Date()
        let result = await run(root, GitParsing.heavyExcludeLines + """

        # git status saves refreshed stat data and its untracked cache in the index; without that every status walks
        # the whole tree again. It needs .git/index.lock for a moment, so only when no other git runs (a terminal
        # command would otherwise meet the lock); then it reads without the lock.
        if pgrep -x git >/dev/null 2>&1 || [ -e "$(git rev-parse --git-path index.lock)" ]; then export GIT_OPTIONAL_LOCKS=0; fi
        S=$(mktemp 2>/dev/null || echo /tmp/cityiscoding-status.$$)
        git -c core.quotepath=off status --porcelain=v1 -b > "$S" 2>&1; RC=$?
        echo __REMOTE__; git remote get-url origin 2>/dev/null
        echo __STATUS__; head -n \(GitParsing.statusLineCap + 1) "$S"
        echo __TOTAL__; wc -l < "$S"
        rm -f "$S"
        echo __LOG__; git log -30 --pretty=format:'%h%x1f%an%x1f%ar%x1f%s' 2>/dev/null; echo
        echo __UNPUSHED__; git log --branches --not --remotes -100 --pretty=format:'%h' 2>/dev/null; echo
        echo __BRANCHES__; git branch --format='%(refname:short)' 2>/dev/null
        exit $RC
        """)
        // How long the Git panel waits for its state (Debug.txt had no git timings at all).
        let seconds = Date().timeIntervalSince(started)
        if seconds >= 2 {
            AppDiagnosticLog.shared.record("git", String(format: "status of %@ took %.1f s (exit %d)", root.lastPathComponent, seconds, result.code))
        }
        guard loadedRoot == root else { return }
        let output = result.output
        var parsed: GitRepoSnapshot?
        if result.code == 0 {
            parsed = await Task.detached(priority: .userInitiated) { GitParsing.snapshot(from: output) }.value
        }
        guard loadedRoot == root else { return }
        if let parsed {
            if parsed != snapshot { snapshot = parsed }
            problem = ""
        } else {
            snapshot.changesPending = false
            problem = "Không đọc được git: " + String(output.suffix(300))
        }
        if refreshAgain {
            refreshAgain = false
            refreshing = nil
            await refresh(root)
        }
    }

    private func perform(_ title: String, root: URL, _ body: String, timeout: TimeInterval = 300) async -> Bool {
        guard busy.isEmpty else { return false }
        busy = title
        let started = Date()
        let result = await run(root, body, timeout: timeout)
        let ok = result.code == 0
        AppDiagnosticLog.shared.record("git", String(format: "%@ in %@: %@ after %.1f s", title, root.lastPathComponent,
                                                     ok ? "ok" : "failed (exit \(result.code))", Date().timeIntervalSince(started)),
                                       level: ok ? "info" : "warning")
        outcome = Outcome(title: title, ok: ok, hint: ok ? "" : (GitParsing.explain(result.output) ?? ""),
                          output: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        // Not busy any more before the refresh: refresh() skips while a command runs.
        busy = ""
        await refresh(root, quickFirst: ok)
        return ok
    }

    /// Lets git use the GitHub account for this one command, only for a github.com remote. The token is read from a
    /// private file by a helper; it is never written into the repository's configuration or remote address. Part of
    /// the command's own script (one SSH round trip, not three); the file goes when the script ends, however it ends.
    private func authentication(forGitHub: Bool = false) -> String {
        let token = GitHubAccountService.shared.activeToken
        guard !token.isEmpty, forGitHub || (snapshot.githubSlug != nil && snapshot.remote.hasPrefix("https://")) else { return "G=''\n" }
        let secret = Data(token.utf8).base64EncodedString()
        return """
        D=/var/lib/cityiscoding-git; ( umask 077; mkdir -p "$D"; printf %s '\(secret)' | base64 -d > "$D/token" )
        trap 'rm -f /var/lib/cityiscoding-git/token' EXIT
        printf '#!/bin/sh\\ncase "$1" in Username*) echo x-access-token ;; *) cat /var/lib/cityiscoding-git/token ;; esac\\n' > "$D/askpass"
        chmod 700 "$D/askpass"
        export GIT_ASKPASS=/var/lib/cityiscoding-git/askpass
        G='-c credential.helper='

        """
    }

    private func commitLines(_ message: String) -> String {
        GitParsing.indexLockGuard + commitBody(message, paths: listedChangePaths)
    }

    /// The paths the panel lists, when the list is complete: a commit adds just these. `git add -A` and `git commit`
    /// each re-check every tracked file through the 9p share — about 20 s apiece for a 10 559-file clone
    /// (measured 2026-12-07), for a commit of two small files. nil: list still loading or capped → `git add -A`.
    private var listedChangePaths: [String]? {
        let s = snapshot
        guard !s.changesPending, !s.changes.isEmpty, s.changesTotal <= s.changes.count else { return nil }
        return s.changes.map(\.path)
    }

    private func commitBody(_ message: String, paths: [String]? = nil) -> String {
        let login = GitHubAccountService.shared.activeAccount?.login ?? "cityiscoding"
        let quoted = SSHWorkspaceService.shellQuote(message)
        let add: String
        if let paths, !paths.isEmpty {
            // NUL-separated literal pathspecs from a file: any name, any count, no argument-length limit.
            let list = Data(paths.joined(separator: "\u{0}").utf8).base64EncodedString()
            add = """
            F=$(mktemp 2>/dev/null || echo /tmp/cityiscoding-paths.$$)
            printf %s '\(list)' | base64 -d > "$F"
            git --literal-pathspecs add -A --pathspec-from-file="$F" --pathspec-file-nul || { rm -f "$F"; exit 1; }
            rm -f "$F"
            """
        } else {
            add = "git add -A || exit 1"
        }
        return """
        # Files older versions of the app kept in the project (they hold file contents) stay out of every commit,
        # without touching the user's .gitignore.
        X="$(git rev-parse --git-path info/exclude)"; mkdir -p "$(dirname "$X")"; touch "$X"
        for p in .3012git.json .3012baseline.json .3012deleted.json .3012meta/ .ExternalMirror/ /.cityiscoding/PROJECT_MAP.md /.cityiscoding/trash/; do grep -qxF "$p" "$X" || printf '%s\\n' "$p" >> "$X"; done
        \(add)
        N=""; git config user.name >/dev/null 2>&1 || N="-c user.name=\(login)"
        E=""; git config user.email >/dev/null 2>&1 || E="-c user.email=\(login)@users.noreply.github.com"
        # `git commit` refreshes the whole index first (another full pass over 9p). Without hooks and outside a
        # merge / cherry-pick / revert, the same commit is made from the index directly; otherwise git commit runs
        # them as usual.
        H=$(git rev-parse --git-path hooks); PLAIN=1
        [ -n "$(git config core.hooksPath)" ] && PLAIN=
        for h in pre-commit prepare-commit-msg commit-msg post-commit; do [ -x "$H/$h" ] && PLAIN=; done
        for m in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do [ -e "$(git rev-parse --git-path $m)" ] && PLAIN=; done
        if [ -n "$PLAIN" ]; then
          T=$(git write-tree) || exit 1
          P=$(git rev-parse -q --verify HEAD)
          if [ -n "$P" ] && [ "$T" = "$(git rev-parse "$P^{tree}")" ]; then echo "Không có thay đổi nào để commit."; exit 1; fi
          C=$(git $N $E commit-tree "$T" ${P:+-p "$P"} -m \(quoted)) || exit 1
          git update-ref -m "commit: Cityiscoding" HEAD "$C" $P || exit 1
          git --no-pager log -1 --format='[%h] %s' --shortstat
        else
          git $N $E commit -m \(quoted) || exit 1
        fi

        """
    }

    /// Pushes the current branch, creating its upstream the first time.
    private let pushLines = """
    B=$(git symbolic-ref --short HEAD) || { echo "Đang ở detached HEAD, chưa có nhánh để push."; exit 1; }
    if git rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then git $G push --porcelain 2>&1; else git $G push --porcelain -u origin "$B" 2>&1; fi
    RC=$?; [ $RC = 0 ] && echo "Đã đẩy nhánh $B lên $(git remote get-url origin | sed 's#//[^/@]*@#//#')"
    exit $RC
    """

    public func commit(_ message: String, root: URL) async -> Bool {
        await perform("Commit", root: root, commitLines(message))
    }

    public func commitAndPush(_ message: String, root: URL) async -> Bool {
        await perform("Commit & Push", root: root, authentication() + commitLines(message) + pushLines)
    }

    public func push(root: URL) async -> Bool {
        await perform("Push", root: root, authentication() + pushLines)
    }

    public func pull(root: URL) async -> Bool {
        await perform("Pull", root: root, authentication() + GitParsing.indexLockGuard + "git $G pull --ff-only 2>&1")
    }

    public func checkout(_ branch: String, create: Bool, root: URL) async -> Bool {
        let name = SSHWorkspaceService.shellQuote(branch)
        return await perform(create ? "Tạo nhánh \(branch)" : "Chuyển nhánh \(branch)", root: root,
                             GitParsing.indexLockGuard + (create ? "git checkout -b " : "git checkout ") + name + " 2>&1")
    }

    /// "Tạo repo & Push" with the VM: the folder becomes (or stays) a git repository and its whole history goes to the
    /// new, empty GitHub repository with one `git push`. A clone's previous `origin` is kept as `upstream`.
    public func publish(to cloneURL: String, root: URL) async -> Bool {
        let url = SSHWorkspaceService.shellQuote(cloneURL)
        let body = authentication(forGitHub: true) + """
        [ -d .git ] || git init -q -b main || exit 1

        """ + GitParsing.indexLockGuard + """
        if [ -f "$(git rev-parse --git-path shallow)" ]; then
          echo "Kho này mới có lịch sử rút gọn (clone nhanh vẫn đang tải phần còn lại). Đợi vài phút rồi thử lại."; exit 1
        fi
        if ! git rev-parse --verify -q HEAD >/dev/null || [ -n "$(git status --porcelain 2>/dev/null | head -n 1)" ]; then

        """ + commitBody("Initial commit from Cityiscoding") + """
        fi
        OLD=$(git remote get-url origin 2>/dev/null)
        if [ -n "$OLD" ] && [ "$OLD" != \(url) ]; then
          if git remote get-url upstream >/dev/null 2>&1; then git remote remove origin; else git remote rename origin upstream; fi
          echo "Remote cũ được giữ lại với tên upstream."
        fi
        git remote set-url origin \(url) 2>/dev/null || git remote add origin \(url)
        B=$(git symbolic-ref --short HEAD 2>/dev/null) || { echo "Đang ở detached HEAD, chưa có nhánh để push."; exit 1; }
        git $G push --porcelain -u origin "$B" 2>&1 || exit 1
        echo "Đã đẩy nhánh $B lên $(git remote get-url origin)"
        """
        return await perform("Tạo repo & Push", root: root, body, timeout: 1800)
    }

    public func setRemote(_ url: String, root: URL) async -> Bool {
        let quoted = SSHWorkspaceService.shellQuote(url)
        return await perform("Đặt remote", root: root, "git remote set-url origin \(quoted) 2>/dev/null || git remote add origin \(quoted)")
    }

    public func discard(_ path: String, untracked: Bool, root: URL) async -> Bool {
        let quoted = SSHWorkspaceService.shellQuote(path)
        return await perform("Bỏ thay đổi \(path)", root: root,
                             untracked ? "rm -f -- \(quoted)" : GitParsing.indexLockGuard + "git checkout HEAD -- \(quoted) 2>&1")
    }

    /// Brings back only the files that are missing from the folder; changed files are not touched.
    public func restoreMissing(root: URL) async -> Bool {
        await perform("Khôi phục file bị thiếu", root: root, GitParsing.indexLockGuard + "git ls-files -z --deleted | xargs -0 -r git checkout -- 2>&1")
    }

    /// The name of the step that links a downloaded folder to its GitHub repository.
    public static let adoptTitle = "Kết nối kho Git"

    /// Gives a folder made from a downloaded archive a real repository, keeping every file as it is.
    public func adopt(remote: String, branch: String, root: URL) async -> Bool {
        let typed = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let slug = GitParsing.githubSlug(typed) ?? GitHubCodespace.slug(typed) else {
            outcome = Outcome(title: Self.adoptTitle, ok: false, hint: "Nhập địa chỉ repo GitHub dạng chủ/tên.", output: "")
            return false
        }
        guard VMGuestSSH.shared.isConnected else {
            outcome = Outcome(title: Self.adoptTitle, ok: false, hint: "Mở tab Terminal và đợi máy ảo chạy trước.", output: "")
            return false
        }
        loadedRoot = root
        // The remote is not in the repository yet, so the credentials are set up for the address being added.
        snapshot = GitRepoSnapshot()
        snapshot.remote = "https://github.com/\(slug).git"
        return await perform(Self.adoptTitle, root: root, authentication() + GitParsing.adoptScript(slug: slug, branch: branch), timeout: 600)
    }

    /// The diff of one changed file (its content when git does not track it yet).
    public func diff(_ change: GitRepoSnapshot.Change, root: URL) async -> String {
        let quoted = SSHWorkspaceService.shellQuote(change.path)
        // An untracked folder is listed as "dir/": its new files, each with its start (head on the folder failed with
        // "Is a directory"); binary files by size only.
        let untracked = """
        export GIT_OPTIONAL_LOCKS=0
        show() { if [ -s "$1" ] && ! grep -Iq . "$1" 2>/dev/null; then echo "(tệp nhị phân, $(wc -c < "$1") byte)"; else head -c 4000 "$1"; echo; fi; }
        P=\(quoted)
        if [ -d "$P" ]; then
          echo "Thư mục mới, chưa có trong git. Commit sẽ thêm các tệp:"
          git ls-files --others --exclude-standard -- "$P" | head -n 200
          git ls-files --others --exclude-standard -- "$P" | head -n 5 | while IFS= read -r f; do echo; echo "──── $f"; show "$f"; done
        else
          show "$P"
        fi
        """
        let body = change.badge == "U" ? "{ \(untracked)\n} | head -c 20000" : "export GIT_OPTIONAL_LOCKS=0; git diff HEAD --no-color -- \(quoted) | head -c 20000"
        let result = await run(root, body, timeout: 60)
        return result.output.isEmpty ? "(không có khác biệt dạng văn bản)" : result.output
    }
}
