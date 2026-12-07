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
    public func refresh(_ root: URL) async {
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
        let result = await run(root, GitParsing.heavyExcludeLines + """

        # Reading never takes .git/index.lock (git status would, to save refreshed stat data).
        export GIT_OPTIONAL_LOCKS=0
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
        let result = await run(root, body, timeout: timeout)
        let ok = result.code == 0
        outcome = Outcome(title: title, ok: ok, hint: ok ? "" : (GitParsing.explain(result.output) ?? ""),
                          output: result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        // Not busy any more before the refresh: refresh() skips while a command runs.
        busy = ""
        await refresh(root)
        return ok
    }

    /// Lets git use the GitHub account for this one command, only for a github.com remote. The token is read from a
    /// private file by a helper; it is never written into the repository's configuration or remote address. Part of
    /// the command's own script (one SSH round trip, not three); the file goes when the script ends, however it ends.
    private func authentication() -> String {
        let token = GitHubAccountService.shared.activeToken
        guard !token.isEmpty, snapshot.githubSlug != nil, snapshot.remote.hasPrefix("https://") else { return "G=''\n" }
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
        GitParsing.indexLockGuard + commitBody(message)
    }

    private func commitBody(_ message: String) -> String {
        let login = GitHubAccountService.shared.activeAccount?.login ?? "cityiscoding"
        let quoted = SSHWorkspaceService.shellQuote(message)
        return """
        # Files older versions of the app kept in the project (they hold file contents) stay out of every commit,
        # without touching the user's .gitignore.
        X="$(git rev-parse --git-path info/exclude)"; mkdir -p "$(dirname "$X")"; touch "$X"
        for p in .3012git.json .3012baseline.json .3012deleted.json .3012meta/ .ExternalMirror/; do grep -qxF "$p" "$X" || printf '%s\\n' "$p" >> "$X"; done
        git add -A || exit 1
        N=""; git config user.name >/dev/null 2>&1 || N="-c user.name=\(login)"
        E=""; git config user.email >/dev/null 2>&1 || E="-c user.email=\(login)@users.noreply.github.com"
        git $N $E commit -m \(quoted) || exit 1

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
        await perform("Commit", root: root, commitLines(message) + "git log -1 --stat")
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
        let body = change.badge == "U" ? "head -c 20000 -- \(quoted)" : "export GIT_OPTIONAL_LOCKS=0; git diff HEAD --no-color -- \(quoted) | head -c 20000"
        let result = await run(root, body, timeout: 60)
        return result.output.isEmpty ? "(không có khác biệt dạng văn bản)" : result.output
    }
}
