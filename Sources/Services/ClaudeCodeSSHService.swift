import Foundation

/// Uses the **official Claude Code CLI** on the user's own SSH host (VPS / PC) with their Claude account.
///
/// Cityiscoding only relays the terminal: `claude auth login` runs on the host, the user opens the sign-in page, and pastes
/// the code Claude shows into the app, which types it into the CLI. The app never sees or stores Claude credentials —
/// they stay in the CLI's own config on the host. Prompts run with `claude -p --output-format stream-json`.
/// (Claude Code is a native binary that cannot run inside the iSH/Alpine emulator, so this needs an SSH host.)
@MainActor
public final class ClaudeCodeSSHService: ObservableObject {

    public enum Status: Equatable {
        case unknown
        case checking
        case notConnected
        case notInstalled
        case needsLogin(version: String)
        case ready(version: String, account: String)
        case failed(String)
    }

    public enum LoginPhase: Equatable {
        case idle
        case starting
        case waitingForCode
        case verifying
        case succeeded
        case failed(String)
    }

    public enum PermissionMode: String, CaseIterable, Identifiable {
        case plan
        case acceptEdits
        /// Every tool without asking: `claude -p` has no one to ask, so a tool not allowed is simply refused ("thiếu
        /// quyền"). Done with acceptEdits + an allow-list of every tool, not bypassPermissions, which Claude Code
        /// refuses to run as root — and the terminal VM runs as root.
        case full
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .plan: return "Chỉ đọc & lập kế hoạch"
            case .acceptEdits: return "Tự duyệt việc sửa file"
            case .full: return "Toàn quyền (sửa file, chạy lệnh, web)"
            }
        }
    }

    /// Claude Code's built-in tools, all allowed in `.full`.
    static let allTools = "Bash,Edit,MultiEdit,Write,Read,Glob,Grep,LS,NotebookEdit,NotebookRead,WebFetch,WebSearch,TodoWrite,Task"

    @Published public private(set) var status: Status = .unknown {
        didSet { statusDidChange() }
    }
    @Published public private(set) var loginPhase: LoginPhase = .idle
    @Published public private(set) var loginURL: URL?
    @Published public private(set) var loginMessage = ""
    /// When the current sign-in started: the screen counts from it on its own, whatever the polls do.
    @Published public private(set) var loginStartedAt: Date?
    @Published public private(set) var installLog = ""
    @Published public private(set) var isInstalling = false
    @Published public private(set) var messages: [ClaudeCodeMessage] = [] {
        didSet { scheduleHistorySave() }
    }
    @Published public private(set) var isRunning = false {
        didSet {
            guard isRunning != oldValue else { return }
            if isRunning {
                runStartedAt = Date()
                firstOutputAt = nil
                receivedCharacters = 0
            } else {
                lastRunEnded = Date()
                saveHistoryNow()
                // Where an agent answer's time goes (Debug.txt had only the non-streamed fallback's line).
                if let started = runStartedAt {
                    let first = firstOutputAt.map { String(format: "%.1f s", $0.timeIntervalSince(started)) } ?? "none"
                    AppDiagnosticLog.shared.record("claude", String(format: "agent run (%@, %@): first output after %@, took %.1f s, %d chars",
                                                                    scope.isEmpty ? "ssh" : scope, permissionMode.rawValue, first,
                                                                    Date().timeIntervalSince(started), receivedCharacters))
                }
                finishOpenSteps()
            }
        }
    }
    /// For the status line while a run is followed.
    public private(set) var runStartedAt: Date?
    public private(set) var receivedCharacters = 0 {
        didSet { if receivedCharacters > 0, firstOutputAt == nil { firstOutputAt = Date() } }
    }
    private var firstOutputAt: Date?
    /// The model of the current session, as Claude Code reports it.
    @Published public private(set) var sessionModel = ""
    @Published public private(set) var runNote = ""
    @Published public private(set) var canResumeWatching = false
    @Published public private(set) var sessionID: String? {
        didSet { if sessionID != oldValue { scheduleHistorySave() } }
    }
    @Published public private(set) var changedRemoteFiles: [String] = []

    /// Remote folder Claude works in ("~" = home of the SSH user).
    @Published public var workingDirectory = "~"
    /// Empty = the CLI's default model (aliases such as `sonnet`, `opus`, `haiku` or a full model id also work).
    @Published public var model = "" {
        didSet { UserDefaults.standard.set(model, forKey: Keys.model) }
    }
    @Published public var permissionMode: PermissionMode = .acceptEdits {
        didSet { UserDefaults.standard.set(permissionMode.rawValue, forKey: Keys.mode) }
    }
    /// Lets Claude run shell commands on the host (tests, builds). Off by default.
    @Published public var allowShell = false {
        didSet { UserDefaults.standard.set(allowShell, forKey: Keys.shell) }
    }

    /// UserDefaults keys; the VM instance uses its own set so both hosts keep separate choices.
    private struct KeySet {
        let model, mode, shell, useAsAgent, agentChoiceMade, autoInstall, intent: String
        init(scope: String) {
            let p = scope.isEmpty ? "3012.claude" : "3012.claude.\(scope)"
            model = p + ".ssh.model"
            mode = p + ".ssh.mode"
            shell = p + ".ssh.shell"
            useAsAgent = p + ".useAsAgent"
            agentChoiceMade = p + ".agentChoiceMade"
            autoInstall = p + ".autoInstall"
            intent = p + ".intent"
        }
    }
    private let Keys: KeySet

    /// The AI agent panel sends its prompts to Claude Code (the user's Claude account) while this is on.
    /// It is switched on by itself the first time a signed-in Claude Code is detected — signing in "saves" the
    /// account into the agent. Only the choice is stored; the credentials stay on the user's host.
    @Published public var useAsAgent: Bool = false {
        didSet {
            UserDefaults.standard.set(useAsAgent, forKey: Keys.useAsAgent)
            agentChoiceMade = true
            if useAsAgent { noteIntent() }
        }
    }

    /// Set once the user opened the Claude account screen, chose Claude as the agent, or has a signed-in Claude Code.
    /// Automatic installs only happen after that, so an unrelated SSH host is never touched.
    private var hasIntent = false

    public func noteIntent() {
        guard !hasIntent else { return }
        hasIntent = true
        UserDefaults.standard.set(true, forKey: Keys.intent)
    }

    /// Installs Claude Code on the host when it is missing, the user wants Claude (see `noteIntent`) and the
    /// "install automatically" switch is on. Safe to call repeatedly.
    public func installIfWanted(ssh: any ClaudeShellHost) async {
        guard autoInstall, hasIntent, ssh.isConnected, !isInstalling, !isRunning else { return }
        if case .notInstalled = status { await install(ssh: ssh) }
    }

    /// Install Claude Code on the SSH host by itself when it is missing (official installer, npm as a fallback).
    @Published public var autoInstall: Bool = true {
        didSet { UserDefaults.standard.set(autoInstall, forKey: Keys.autoInstall) }
    }

    private var agentChoiceMade = false {
        didSet { UserDefaults.standard.set(agentChoiceMade, forKey: Keys.agentChoiceMade) }
    }

    public var isReady: Bool {
        if case .ready = status { return true }
        return false
    }

    /// Short "plan · method · email" text of the signed-in account ("" when unknown).
    public var accountLabel: String {
        if case .ready(_, let account) = status { return account }
        return ""
    }

    private var vmWatcher: Task<Void, Never>?
    /// When the last agent run ended: the wrapper's exit stamp it leaves behind is not a sign-in in the terminal.
    private var lastRunEnded = Date.distantPast

    /// Notices a sign-in done directly in the terminal (`claude` → /login): the VM's `claude` wrapper touches
    /// ~/.3012-claude/touch whenever the CLI exits, and the status is read again when that changes.
    private func startWatchingVM() {
        guard isVM, vmWatcher == nil else { return }
        vmWatcher = Task { [weak self] in
            var last = ""
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self else { return }
                let host = VMGuestSSH.shared
                guard host.isConnected, !self.isRunning, self.loginPhase == .idle || self.loginPhase == .succeeded else { continue }
                let stamp = await host.run("stat -c %Y \"$HOME/.3012-claude/touch\" 2>/dev/null; true", timeout: 15).output
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !stamp.isEmpty, stamp != last {
                    let first = last.isEmpty
                    last = stamp
                    // Every `claude` exit touches the stamp, the agent's own runs included: re-reading the status
                    // after each answer cost two Node starts on the emulated CPU. Only a stamp no agent run explains.
                    let ownRun = Date().timeIntervalSince(self.lastRunEnded) < 45
                    if !self.isReady || (!first && !ownRun) { await self.refreshStatus(ssh: host) }
                }
            }
        }
    }

    private func statusDidChange() {
        if isVM {
            if case .ready(_, let account) = status { AgentAccountService.shared.note(.claude, info: account.isEmpty ? "đã đăng nhập" : account) }
            if case .needsLogin = status { AgentAccountService.shared.note(.claude, info: "chưa đăng nhập") }
        }
        guard case .ready = status else { return }
        noteIntent()
        guard !agentChoiceMade else { return }
        agentChoiceMade = true
        useAsAgent = true
    }

    /// Called when the SSH connection comes up: reads the Claude Code status and, when the user already showed
    /// interest in Claude, installs it if it is missing.
    public func syncAfterConnect(ssh: any ClaudeShellHost) async {
        await refreshStatus(ssh: ssh)
        await installIfWanted(ssh: ssh)
    }

    /// Called when the SSH connection drops (the saved choice stays, the status goes back to "not connected").
    public func connectionLost() {
        guard !isRunning else { return }
        status = .notConnected
    }

    private var loginTask: Task<Void, Never>?
    private var loginRunID: String?
    private var codeSubmittedAt: TimeInterval?
    private var runTask: Task<Void, Never>?
    private var currentRunID: String?
    private var consumedLines = 0
    private var sawResult = false

    /// Claude Code on the user's own SSH server.
    public static let shared = ClaudeCodeSSHService(scope: "")
    /// Claude Code inside the terminal VM (installed by the official npm package, signed in by the CLI itself).
    public static let vm = ClaudeCodeSSHService(scope: "vm")

    /// "" for the SSH server, "vm" for the terminal VM.
    public let scope: String
    public var isVM: Bool { scope == "vm" }

    private init(scope: String) {
        self.scope = scope
        self.Keys = KeySet(scope: scope)
        let defaults = UserDefaults.standard
        useAsAgent = defaults.bool(forKey: Keys.useAsAgent)
        hasIntent = defaults.bool(forKey: Keys.intent)
        autoInstall = (defaults.object(forKey: Keys.autoInstall) as? Bool) ?? true
        agentChoiceMade = defaults.bool(forKey: Keys.agentChoiceMade)
        if isVM { workingDirectory = "/root" }
        model = defaults.string(forKey: Keys.model) ?? ""
        permissionMode = PermissionMode(rawValue: defaults.string(forKey: Keys.mode) ?? "") ?? (scope == "vm" ? .full : .acceptEdits)
        allowShell = defaults.bool(forKey: Keys.shell)
        loadHistory()
        // The terminal VM is the app's own sandbox: its agent gets every tool once (the user asked for no refusals,
        // 2026-12-07). A choice made after this stays; the user's SSH server keeps its own setting.
        let fullKey = Keys.mode + ".fullDefault.v1"
        if scope == "vm", !defaults.bool(forKey: fullKey) {
            defaults.set(true, forKey: fullKey)
            // (Observers do not run in init: saved here.)
            if permissionMode != .plan {
                permissionMode = .full
                defaults.set(PermissionMode.full.rawValue, forKey: Keys.mode)
            }
        }
    }

    // MARK: - Chat history

    /// The Claude chat on disk: until 8.7.2 it lived only in memory, and a crash or a relaunch for JIT lost the
    /// whole conversation and its session (2026-12-07). Saved at most every 3 s while it changes, at once when a run
    /// ends; long tool outputs are cut.
    private struct SavedHistory: Codable {
        var messages: [ClaudeCodeMessage]
        var sessionID: String?
        var sessionModel: String
    }

    private var historyURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("3012AIAgent", isDirectory: true)
        return base.appendingPathComponent("claude-\(scope.isEmpty ? "ssh" : scope)-chat.json")
    }

    private static let historyQueue = DispatchQueue(label: "cityiscoding.claude.history", qos: .utility)
    private var historySaveScheduled = false
    private var historyLoaded = false

    private func loadHistory() {
        defer { historyLoaded = true }
        guard let data = try? Data(contentsOf: historyURL),
              let saved = try? JSONDecoder().decode(SavedHistory.self, from: data) else { return }
        // A step still "running" when the app ended never finished.
        messages = saved.messages.map { message in
            var copy = message
            if copy.activity?.state == .running { copy.activity?.state = .failed }
            return copy
        }
        sessionID = saved.sessionID
        sessionModel = saved.sessionModel
    }

    private func scheduleHistorySave() {
        guard historyLoaded, !historySaveScheduled else { return }
        historySaveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.historySaveScheduled = false
            self.saveHistoryNow()
        }
    }

    private func saveHistoryNow() {
        guard historyLoaded else { return }
        let trimmed = messages.suffix(400).map { message -> ClaudeCodeMessage in
            var copy = message
            if copy.text.count > 20_000 { copy.text = String(copy.text.prefix(20_000)) + "\n…" }
            if let output = copy.activity?.output, output.count > 4000 { copy.activity?.output = String(output.prefix(4000)) + "\n…" }
            return copy
        }
        let saved = SavedHistory(messages: Array(trimmed), sessionID: sessionID, sessionModel: sessionModel)
        let url = historyURL
        Self.historyQueue.async {
            guard let data = try? JSONEncoder().encode(saved) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Remote scripts

    private enum Scripts {
        /// PATH covers the native installer (~/.local/bin); $D is the scratch folder on the host.
        static let basePrelude = "export PATH=\"$HOME/.local/bin:$HOME/.claude/local:/usr/local/bin:$PATH\"; [ -f /etc/alpine-release ] && export USE_BUILTIN_RIPGREP=0; D=\"$HOME/.3012-claude\"; mkdir -p \"$D\"\n"
        /// Extra accounts exist in the terminal VM only: the user's SSH server keeps its own configuration.
        static func prelude(vm: Bool) -> String { basePrelude + (vm ? AgentAccountStorage.exports(.claude) + vmConfigDir : "") }

        /// Terminal VM whose /root is the iPhone folder (9p, cache=none): Claude Code's config, lock files and
        /// credentials go to the VM disk instead (CLAUDE_CONFIG_DIR); file locking and renames on that share stall.
        static let vmConfigDir = "if [ -n \"$A3012_CLAUDE_DIR\" ]; then export CLAUDE_CONFIG_DIR=\"$A3012_CLAUDE_DIR\"; elif awk '$2==\"/root\" && $3==\"9p\" {f=1} END {exit !f}' /proc/mounts 2>/dev/null; then export CLAUDE_CONFIG_DIR=/var/lib/cityiscoding-home/.claude; mkdir -p \"$CLAUDE_CONFIG_DIR\"; chmod 700 /var/lib/cityiscoding-home \"$CLAUDE_CONFIG_DIR\" 2>/dev/null; fi\n"

        /// Runs one prompt (read from $ID.prompt) detached from the SSH session and records its output in files.
        static let run = #"""
#!/bin/sh
# usage: run.sh <id> <working dir> [extra claude arguments...]
D="$HOME/.3012-claude"
export PATH="$HOME/.local/bin:$HOME/.claude/local:/usr/local/bin:$PATH"
ID="$1"
WD="$2"
shift 2
: > "$D/$ID.exit"
: > "$D/$ID.jsonl"
: > "$D/$ID.err"
# Login environment: a third-party gateway exported in a profile (ANTHROPIC_BASE_URL / ANTHROPIC_AUTH_TOKEN …)
# must reach the CLI exactly as in an interactive terminal.
# The account chosen in the app (its config folder) survives the profiles, which may point somewhere else.
A3012_APP_CCD="${CLAUDE_CONFIG_DIR:-}"
for f in /etc/profile "$HOME/.profile" "$HOME/.bashrc" "$HOME/.ashrc"; do
  [ -f "$f" ] && . "$f" >/dev/null 2>&1 < /dev/null
done
[ -n "$A3012_APP_CCD" ] && export CLAUDE_CONFIG_DIR="$A3012_APP_CCD"
export PATH="$HOME/.local/bin:$HOME/.claude/local:/usr/local/bin:$PATH"
if [ ! -d "$WD" ]; then
  # Terminal VM: the shared folders may not be mounted yet (mounted on demand, same options as Cityiscoding's hooks).
  for pair in home3012:/root documents:/documents ext3012:/opt/3012-ext; do
    tag=${pair%%:*}; dir=${pair#*:}
    mountpoint -q "$dir" 2>/dev/null || mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144,cache=mmap "$tag" "$dir" 2>/dev/null
  done
fi
if ! cd "$WD" 2>/dev/null; then
  for alt in "$(dirname "$WD")" /root "$HOME"; do
    if [ -d "$alt" ] && cd "$alt" 2>/dev/null; then
      echo "Cityiscoding: thư mục $WD không có trên máy này, Claude chạy trong $alt" >> "$D/$ID.note"
      break
    fi
  done
fi
claude -p --output-format stream-json --verbose "$@" < "$D/$ID.prompt" > "$D/$ID.jsonl" 2>> "$D/$ID.err"
echo "$?" > "$D/$ID.exit"
"""#

        /// `claude auth login` needs a terminal: `script` provides a wide pty and a FIFO feeds the pasted code to it.
        static let login = #"""
#!/bin/sh
D="${A3012_LOGIN_DIR:-$HOME/.3012-claude}"
export PATH="$HOME/.local/bin:$HOME/.claude/local:/usr/local/bin:$PATH"
export COLUMNS=1000 LINES=50 TERM=xterm-256color
cd "$HOME" || exit 1
: > "$D/login.done"
: > "$D/login.out"
echo "Cityiscoding: chuẩn bị claude auth login…" >> "$D/login.out"
if ! command -v script >/dev/null 2>&1 && [ -f /etc/alpine-release ]; then
  echo "Cityiscoding: cài 'script' (util-linux-misc)…" >> "$D/login.out"
  apk --wait 1200 add --no-cache util-linux-misc >> "$D/login.out" 2>&1
fi
command -v claude >/dev/null 2>&1 || { echo "Cityiscoding: không tìm thấy lệnh claude" >> "$D/login.out"; echo "exit:127" > "$D/login.done"; exit 0; }
if [ "$(command -v claude)" = /usr/local/sbin/claude ] && [ -x /usr/local/sbin/cityiscoding-claude-install ] && ! claude --cityiscoding-installed; then
  echo "Cityiscoding: chưa có Claude Code trên máy ảo, đang cài (gói chính thức)…" >> "$D/login.out"
  /usr/local/sbin/cityiscoding-claude-install >> "$D/login.out" 2>&1 || { echo "exit:1" > "$D/login.done"; exit 0; }
fi
# Only the sign-in matters here: no update check or telemetry on an emulated CPU. (A separate `claude --version`
# used to run first, which meant starting the CLI twice.)
export DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
echo "Cityiscoding: đang khởi động Claude Code (máy ảo giả lập CPU, không có bảo đảm thời gian khởi động)…" >> "$D/login.out"
# Only addresses printed after this line can be the sign-in page.
echo "__CC_CLI_START__" >> "$D/login.out"
[ -p "$D/login.fifo" ] || mkfifo "$D/login.fifo" || exit 1
sleep 1800 > "$D/login.fifo" &
HOLD=$!
rm -f "$D/login.rc"
# `script` itself often exits 0 whatever the CLI did: the CLI's own status is written to login.rc.
if [ "$(uname)" = Darwin ]; then
  # A macOS FIFO is a socket: BSD script's tcgetattr on it fails with EOPNOTSUPP (only ENOTTY is tolerated) and it
  # exits 1 before starting the CLI. The code reaches it through cat and a plain pipe instead; ending the holder
  # once script is done gives cat its EOF, so the pipeline ends.
  cat "$D/login.fifo" | {
    script -q /dev/null sh -c 'stty cols 1000 rows 50 2>/dev/null; claude auth login '"$1"'; echo $? > "'"$D"'/login.rc"' >> "$D/login.out" 2>&1
    echo "$?" > "$D/login.src"
    kill "$HOLD" 2>/dev/null
  }
  RC=$(tr -cd '0-9' < "$D/login.src" 2>/dev/null); rm -f "$D/login.src"
  [ -n "$RC" ] || RC=1
else
  script -qfc "stty cols 1000 rows 50 2>/dev/null; claude auth login $1; echo \$? > \"$D/login.rc\"" /dev/null < "$D/login.fifo" >> "$D/login.out" 2>&1
  RC=$?
fi
CLI_RC=$(cat "$D/login.rc" 2>/dev/null | tr -cd '0-9')
[ -n "$CLI_RC" ] && RC=$CLI_RC
# The CLI ended without a word: say what can be checked from here instead of guessing.
if [ "$RC" != 0 ] && [ -z "$(sed -n '/__CC_CLI_START__/,$p' "$D/login.out" | sed 1d | tr -d '[:space:]')" ]; then
  {
    echo "Cityiscoding: chẩn đoán (CLI thoát mã $RC, không in gì):"
    V=$(timeout 120 claude --version 2>&1 | tail -n 2 | tr '\n' ' ')
    echo "claude --version: ${V:-không in gì}"
    free -m 2>/dev/null | awk 'NR==2 { print "RAM: tổng " $2 " MiB, còn trống " $NF " MiB" }'
    dmesg 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -n 1
    S=$(command -v script); echo "script: ${S:-không có} $(readlink -f "$S" 2>/dev/null)"
  } >> "$D/login.out" 2>&1
fi
echo "exit:$RC" > "$D/login.done"
kill "$HOLD" 2>/dev/null
exit 0
"""#

        static func write(_ body: String, name: String) -> String {
            let encoded = Data(body.utf8).base64EncodedString()
            return "printf %s '\(encoded)' | base64 -d > \"$D/\(name)\"\n"
        }
    }

    private func shellQuote(_ raw: String) -> String { SSHWorkspaceService.shellQuote(raw) }

    // MARK: - Status / install

    public func refreshStatus(ssh: any ClaudeShellHost) async {
        guard ssh.isConnected else {
            status = .notConnected
            return
        }
        // A re-check keeps the known state until its answer: `.checking` made `isReady` false for the tens of seconds
        // the check takes in the VM, and the agent panel switched from the Claude chat to the API chat and back
        // ("the Agent tab jumps"), sending a prompt meanwhile down the non-streamed fallback (first data after 1m36s,
        // 2026-12-07).
        switch status {
        case .ready, .needsLogin: break
        default: status = .checking
        }
        let script = shellPrelude + """
        A3012_APP_CCD="${CLAUDE_CONFIG_DIR:-}"
        for f in /etc/profile "$HOME/.profile" "$HOME/.bashrc" "$HOME/.ashrc"; do [ -f "$f" ] && . "$f" >/dev/null 2>&1 < /dev/null; done
        [ -n "$A3012_APP_CCD" ] && export CLAUDE_CONFIG_DIR="$A3012_APP_CCD"
        export PATH="$HOME/.local/bin:$HOME/.claude/local:/usr/local/bin:$PATH"
        # In the VM `claude` is the app's wrapper: ask it whether the program is there (asking must not install it).
        P=$(command -v claude 2>/dev/null)
        if [ "$P" = /usr/local/sbin/claude ] && grep -q '\(GuestToolScripts.claudeWrapperMarker)' "$P" 2>/dev/null && ! "$P" --cityiscoding-installed; then P=; fi
        TO=""; command -v timeout >/dev/null 2>&1 && TO="timeout 240"
        if [ -n "$P" ]; then
          echo "__CC_VERSION__:$($TO claude --version 2>/dev/null | head -n 1)"
          B="${ANTHROPIC_BASE_URL:-}"
          if [ -z "$B" ] && command -v node >/dev/null 2>&1; then B=$(node -e 'try{const s=require(process.env.HOME+"/.claude/settings.json");process.stdout.write(String((s.env||{}).ANTHROPIC_BASE_URL||""))}catch(e){}' 2>/dev/null); fi
          echo "__CC_BASE__:$B"
          # Only whether a gateway token exists (never its value).
          T=""; [ -n "${ANTHROPIC_AUTH_TOKEN:-}${ANTHROPIC_API_KEY:-}" ] && T=yes
          if [ -z "$T" ] && command -v node >/dev/null 2>&1; then T=$(node -e 'try{const e=(require(process.env.HOME+"/.claude/settings.json").env||{});process.stdout.write(e.ANTHROPIC_AUTH_TOKEN||e.ANTHROPIC_API_KEY?"yes":"")}catch(e){}' 2>/dev/null); fi
          echo "__CC_GWTOKEN__:$T"
          $TO claude auth status 2>/dev/null
          echo "__CC_AUTH_EXIT__:$?"
        else
          echo "__CC_MISSING__"
        fi
        """
        let output = await ssh.executeCommandOnVPS(script)
        status = Self.parseStatus(output)
        let base = Self.marker("__CC_BASE__:", in: output)
        gatewayHost = URL(string: base)?.host ?? ""
        // A third-party gateway (ANTHROPIC_BASE_URL + token) works without `claude auth login`.
        if case .needsLogin(let version) = status, !gatewayHost.isEmpty, gatewayHost.lowercased() != "api.anthropic.com",
           Self.marker("__CC_GWTOKEN__:", in: output) == "yes" {
            status = .ready(version: version, account: "gateway · " + gatewayHost)
        }
        if case .ready = status {
            loginKind = Self.detectKind(authMethod: Self.jsonField("authMethod", in: output), baseURL: base)
            // Signed in inside the VM: give the agent a matching Claude Code entry (subscription / Console / gateway).
            if isVM, let kind = loginKind {
                AIAgentService.current?.upsertClaudeCodeProfile(kind: kind, account: accountLabel)
            }
        } else {
            loginKind = nil
        }
        if isVM { startWatchingVM() }
    }

    nonisolated static func marker(_ prefix: String, in output: String) -> String {
        guard let range = output.range(of: prefix, options: .backwards) else { return "" }
        return (output[range.upperBound...].components(separatedBy: .newlines).first ?? "").trimmingCharacters(in: .whitespaces)
    }

    nonisolated static func jsonField(_ name: String, in output: String) -> String {
        guard let open = output.firstIndex(of: "{"), let close = output.lastIndex(of: "}"), open < close,
              let data = String(output[open...close]).data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return "" }
        return object[name] as? String ?? ""
    }

    nonisolated static func parseStatus(_ output: String) -> Status {
        if output.contains("__CC_MISSING__") { return .notInstalled }
        guard let versionRange = output.range(of: "__CC_VERSION__:") else {
            let firstLine = output.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "Không rõ lỗi"
            return .failed(firstLine)
        }
        let versionLine = output[versionRange.upperBound...].components(separatedBy: .newlines).first ?? ""
        let version = versionLine.trimmingCharacters(in: .whitespaces)
        guard !version.isEmpty else {
            return .failed("Claude Code đã cài nhưng không phản hồi (claude --version). Máy ảo có thể thiếu RAM; bấm Cài lại.")
        }
        var authExit: Int?
        if let exitRange = output.range(of: "__CC_AUTH_EXIT__:", options: .backwards) {
            let digits = output[exitRange.upperBound...].prefix { $0.isNumber }
            authExit = Int(digits)
        }
        if let open = output.firstIndex(of: "{"), let close = output.lastIndex(of: "}"), open < close,
           let data = String(output[open...close]).data(using: .utf8),
           let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            let loggedIn = (object["loggedIn"] as? Bool) ?? (authExit == 0)
            guard loggedIn else { return .needsLogin(version: version) }
            var parts: [String] = []
            if let plan = object["subscriptionType"] as? String, !plan.isEmpty { parts.append(plan) }
            if let method = object["authMethod"] as? String, !method.isEmpty { parts.append(method) }
            if let email = object["email"] as? String, !email.isEmpty { parts.append(email) }
            return .ready(version: version, account: parts.joined(separator: " · "))
        }
        // Older CLI without JSON status: rely on the exit code.
        return authExit == 0 ? .ready(version: version, account: "") : .needsLogin(version: version)
    }

    /// Official installer (https://claude.ai/install.sh); falls back to npm when the script is unavailable.
    public func install(ssh: any ClaudeShellHost) async {
        guard ssh.isConnected, !isInstalling else { return }
        isInstalling = true
        installLog = isVM ? "Đang cài Claude Code (trình cài chính thức) trong máy ảo…\n" : "Đang cài Claude Code trên máy chủ…\n"
        defer { isInstalling = false }
        if isVM {
            await installInVM(ssh: ssh)
            await refreshStatus(ssh: ssh)
            return
        }
        let script = shellPrelude + """
        (curl -fsSL https://claude.ai/install.sh | bash) 2>&1 | tail -n 25
        if ! command -v claude >/dev/null 2>&1; then
          echo "--- thử npm ---"
          if command -v npm >/dev/null 2>&1; then
            npm install -g @anthropic-ai/claude-code@latest 2>&1 | tail -n 15
          else
            echo "Máy chủ không có curl/npm khả dụng để cài."
          fi
        fi
        """
        installLog += await ssh.executeCommandOnVPS(script)
        await refreshStatus(ssh: ssh)
    }

    /// The VM installer runs detached (it takes minutes on an emulated CPU); its output is shown as it grows.
    private func installInVM(ssh: any ClaudeShellHost) async {
        let installer = "/usr/local/sbin/cityiscoding-claude-install"
        let started = await ssh.executeCommandOnVPS(shellPrelude + """
        if [ ! -x \(installer) ]; then echo missing; exit 0; fi
        : > "$D/install.log"
        rm -f "$D/install.done"
        nohup sh -c '\(installer) --update > "$1/install.log" 2>&1; echo "exit:$?" > "$1/install.done"' sh "$D" </dev/null >/dev/null 2>&1 &
        echo started
        """)
        guard started.contains("started") else {
            installLog += started.contains("missing")
                ? "Máy ảo chưa được chuẩn bị xong. Đợi terminal kết nối rồi bấm lại.\n"
                : "Không khởi động được trình cài: \(started.prefix(200))\n"
            return
        }
        let header = installLog
        let startedAt = Date()
        while Date().timeIntervalSince(startedAt) < 45 * 60 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let output = await ssh.executeCommandOnVPS(shellPrelude + """
            tail -c 3000 "$D/install.log" 2>/dev/null
            printf '\\n__CC_INSTALL__:%s\\n' "$(cat "$D/install.done" 2>/dev/null)"
            """)
            // A dropped channel has no marker: the installer keeps running, ask again.
            guard let marker = output.range(of: "__CC_INSTALL__:", options: .backwards) else { continue }
            installLog = header + Self.stripANSI(String(output[..<marker.lowerBound]))
            if output[marker.upperBound...].hasPrefix("exit:") { return }
        }
        installLog += "\nQuá 45 phút chưa cài xong. Xem nhật ký trong máy ảo: ~/.3012-claude/install.log\n"
    }

    public func logout(ssh: any ClaudeShellHost) async {
        guard ssh.isConnected else { return }
        _ = await ssh.executeCommandOnVPS(shellPrelude + "claude auth logout 2>&1 | tail -n 3")
        await refreshStatus(ssh: ssh)
    }

    // MARK: - Login (paste the code from the Claude sign-in page)

    /// How the user signs in. The official CLI does the sign-in itself in every case; Cityiscoding only starts it.
    public enum LoginKind: String, CaseIterable, Identifiable {
        /// Claude account with a Pro / Max / Team / Enterprise subscription (`claude auth login`).
        case subscription
        /// Anthropic Console account, API usage billing (`claude auth login --console`).
        case console
        /// The user's LLM gateway: ANTHROPIC_BASE_URL + ANTHROPIC_AUTH_TOKEN in ~/.claude/settings.json.
        case gateway

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .subscription: return "Tài khoản Claude (gói đăng ký)"
            case .console: return "Tài khoản API (Anthropic Console)"
            case .gateway: return "Gateway API"
            }
        }

        var loginFlags: String { self == .console ? "--console" : "" }
    }

    /// Login type detected from `claude auth status` (`authMethod`) and the configured base URL.
    @Published public private(set) var loginKind: LoginKind?
    @Published public private(set) var gatewayHost = ""

    nonisolated static func detectKind(authMethod: String, baseURL: String) -> LoginKind? {
        let host = URL(string: baseURL)?.host?.lowercased() ?? ""
        if !host.isEmpty, host != "api.anthropic.com" { return .gateway }
        switch authMethod {
        case "claude.ai": return .subscription
        case "api_key", "api_key_helper": return .console
        case "oauth_token": return .subscription
        case "third_party": return .gateway
        default: return nil
        }
    }

    /// One prompt through `claude -p` in the terminal VM for the generic agent path (provider format `.claudeCode`),
    /// streamed: text arrives token by token (`--include-partial-messages`; an older CLI without it streams whole
    /// messages). The agent panel's own Claude chat uses the richer `send` (tool steps) instead.
    public static func streamAgent(system: String, history: [AIChatTurn], model: String,
                                   emit: @escaping (String) -> Void) async throws {
        let service = ClaudeCodeSSHService.vm
        let host = VMGuestSSH.shared
        guard await AlpineRuntimeService.shared.prepare(), host.isConnected else {
            throw NSError(domain: "ClaudeCode", code: 1, userInfo: [NSLocalizedDescriptionKey: "Máy ảo terminal chưa sẵn sàng."])
        }
        var transcript: [String] = []
        if !system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcript.append(system) }
        for turn in history {
            transcript.append((turn.role.rawValue == "user" ? "User: " : "Assistant: ") + turn.text)
        }
        let b64 = Data(transcript.joined(separator: "\n\n").utf8).base64EncodedString()
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelArg = (trimmedModel.isEmpty || trimmedModel == "default") ? "" : " --model " + SSHWorkspaceService.shellQuote(trimmedModel)
        let id = "a" + String(UUID().uuidString.prefix(8)).lowercased()
        let script = Scripts.prelude(vm: true) + """
        printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
        cd \(service.remoteDirectoryExpression()) 2>/dev/null || cd "$HOME"
        run() { claude -p --output-format stream-json --verbose\(modelArg) "$@" < "$D/\(id).prompt" 2>"$D/\(id).err"; }
        run --include-partial-messages; RC=$?
        # A CLI older than --include-partial-messages says so at once: run again without it (whole messages).
        if [ $RC != 0 ] && grep -qi 'unknown option\\|include-partial' "$D/\(id).err"; then run; RC=$?; fi
        [ $RC != 0 ] && cat "$D/\(id).err"
        rm -f "$D/\(id).prompt" "$D/\(id).err"; exit $RC
        """

        final class RunState {
            var buffer: [UInt8] = []
            var reader = ClaudeStreamReader()
            var plain = ""
            var errors = ""
            var process: AlpineProcess?
        }
        let state = RunState()
        let probe = AIStreamProbe.current
        func handle(_ line: String) {
            let clean = Self.stripANSI(line)
            guard let events = state.reader.read(clean) else {
                // Not stream-json: the CLI's error text (sign-in, unknown model) or the shell's.
                if !clean.trimmingCharacters(in: .whitespaces).isEmpty { state.plain += clean + "\n" }
                return
            }
            for event in events {
                switch event {
                case .text(let text): emit(text)
                case .model(let name): probe?.noteModel(name)
                case .error(let message): state.errors += message + "\n"
                }
            }
        }

        let code: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                let process = host.startProcess(program: "/bin/sh", arguments: ["-c", script],
                                                environment: ["TERM": "dumb", "NO_COLOR": "1"], cwd: "/root")
                state.process = process
                var resumed = false
                let liveness = host.watchLiveness(process)
                let watchdog = DispatchWorkItem { [weak process] in process?.signal(15) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 30 * 60, execute: watchdog)
                process.onOutput = { bytes in
                    state.buffer.append(contentsOf: bytes)
                    while let nl = state.buffer.firstIndex(of: 0x0A) {
                        let line = String(decoding: state.buffer[..<nl], as: UTF8.self)
                        state.buffer.removeSubrange(...nl)
                        handle(line)
                    }
                }
                process.onExit = { status in
                    liveness.cancel()
                    watchdog.cancel()
                    guard !resumed else { return }
                    resumed = true
                    if !state.buffer.isEmpty { handle(String(decoding: state.buffer, as: UTF8.self)); state.buffer.removeAll() }
                    cont.resume(returning: status > 255 ? status >> 8 : status)
                }
            }
        } onCancel: {
            Task { @MainActor in state.process?.signal(15) }
        }
        try Task.checkCancellation()
        // The CLI reported success and the answer arrived: a lost exit status from the transport does not undo that.
        let succeeded = state.reader.finishedWithError == false && state.reader.sawText
        guard code == 0 || succeeded, state.reader.finishedWithError != true else {
            let detail = (state.errors + state.plain).trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "ClaudeCode", code: Int(code == 0 ? 1 : code), userInfo: [NSLocalizedDescriptionKey:
                detail.isEmpty ? "claude -p lỗi (mã \(code))" : String(detail.suffix(800))])
        }
        if !state.reader.sawText {
            let plain = state.plain.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !plain.isEmpty else { throw AIProviderError.emptyResponse }
            emit(plain)
        }
    }

    public func beginLogin(ssh: any ClaudeShellHost) async {
        await beginLogin(kind: .subscription, ssh: ssh)
    }

    /// Writes the gateway into ~/.claude/settings.json (`env`), which is where Claude Code reads it. The token goes
    /// straight to the CLI's own settings on the host/VM; Cityiscoding does not keep it.
    public func configureGateway(baseURL: String, token: String, model: String, ssh: any ClaudeShellHost) async -> String {
        guard ssh.isConnected else { return "Chưa kết nối." }
        let payload: [String: String] = ["ANTHROPIC_BASE_URL": baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                                         "ANTHROPIC_AUTH_TOKEN": token.trimmingCharacters(in: .whitespacesAndNewlines),
                                         "ANTHROPIC_MODEL": model.trimmingCharacters(in: .whitespacesAndNewlines)]
        let json = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        let b64 = json.base64EncodedString()
        let script = shellPrelude + """
        mkdir -p "$HOME/.claude"
        printf %s '\(b64)' | base64 -d > "$D/gw.json"
        node -e '
        const fs=require("fs"),f=process.env.HOME+"/.claude/settings.json";
        let s={};try{s=JSON.parse(fs.readFileSync(f,"utf8"))}catch(e){}
        const g=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
        s.env=s.env||{};for(const k of Object.keys(g)){if(g[k])s.env[k]=g[k];else delete s.env[k]}
        fs.writeFileSync(f,JSON.stringify(s,null,2));fs.chmodSync(f,0o600);console.log("saved")
        ' "$D/gw.json" 2>&1
        rm -f "$D/gw.json"
        """
        let output = await ssh.executeCommandOnVPS(script)
        await refreshStatus(ssh: ssh)
        return output.contains("saved") ? "Đã lưu gateway vào ~/.claude/settings.json." : "Không lưu được: \(output.prefix(200))"
    }

    public func beginLogin(kind: LoginKind, ssh: any ClaudeShellHost) async {
        guard ssh.isConnected else {
            status = .notConnected
            return
        }
        await cancelLogin(ssh: ssh)
        let runID = UUID().uuidString
        loginRunID = runID
        codeSubmittedAt = nil
        loginPhase = .starting
        loginURL = nil
        loginMessage = ""
        loginStartedAt = Date()
        var script = loginPrelude(runID)
        script += Scripts.write(Scripts.login, name: "login.sh")
        // Starting over is safe: a login left from an earlier attempt is stopped first (checked by its command line,
        // a process number from before a reboot may belong to something else now).
        script += """
            P=$(cat "$D/login.pid" 2>/dev/null)
            if [ -n "$P" ] && grep -qa 'login\\.sh' "/proc/$P/cmdline" 2>/dev/null; then
              kill -TERM -- "-$P" 2>/dev/null; kill -TERM "$P" 2>/dev/null; sleep 1
            fi
            : > "$D/login.out"
            : > "$D/login.done"
            S=""; command -v setsid >/dev/null 2>&1 && S=setsid
            export A3012_LOGIN_DIR="$D"
            nohup $S sh "$D/login.sh" \(kind.loginFlags) </dev/null >/dev/null 2>&1 &
            echo $! > "$D/login.pid"
            echo started
            """
        var output = await ssh.executeCommandOnVPS(script)
        for attempt in 1...3 where !output.contains("started") && output.contains("[SSH]") {
            loginMessage = "Máy ảo đang bận, thử lại lần \(attempt)…"
            try? await Task.sleep(nanoseconds: UInt64(attempt) * 2_000_000_000)
            guard loginRunID == runID, loginPhase == .starting else { return }
            output = await ssh.executeCommandOnVPS(script)
        }
        guard loginRunID == runID else { return }
        guard output.contains("started") else {
            loginPhase = .failed("Máy ảo chưa nhận lệnh đăng nhập. Đợi vài giây rồi bấm lại.\nChi tiết: \(output.prefix(200))")
            return
        }
        loginMessage = ""
        loginTask = Task { await self.pollLogin(runID: runID, ssh: ssh) }
    }

    /// Sign-in polling limits, in seconds (checked by Tools/tests-rs). No SSH answer for `loginTransportLimit` ends the
    /// wait; with no sign-in URL yet, no new output for `loginIdleLimit` does too; an unused URL expires after
    /// `loginURLLifetime`; the whole sign-in stops after `loginTotalLimit`; one poll waits `loginPollTimeout` at most.
    nonisolated static let loginTransportLimit: TimeInterval = 150
    nonisolated static let loginIdleLimit: TimeInterval = 180
    nonisolated static let loginURLLifetime: TimeInterval = 15 * 60
    nonisolated static let loginTotalLimit: TimeInterval = 25 * 60
    nonisolated static let loginPollTimeout: TimeInterval = 25

    private func pollLogin(runID: String, ssh: any ClaudeShellHost) async {
        let startedAt = ProcessInfo.processInfo.systemUptime
        var lastVisible = ""
        var lastChange = startedAt
        var cliStartedAt: TimeInterval?
        var urlSeenAt: TimeInterval?
        var lastTransportAt = startedAt
        var lastCPU = -1
        // Installing first (when missing) takes many minutes on an emulated CPU.
        while !Task.isCancelled, loginRunID == runID, ProcessInfo.processInfo.systemUptime - startedAt < Self.loginTotalLimit {
            let command = loginPrelude(runID) + "P=$(cat \"$D/login.pid\" 2>/dev/null); if kill -0 \"$P\" 2>/dev/null; then echo __CC_ALIVE__; fi\n" + Self.loginCPUProbe
                + "tail -c 8000 \"$D/login.out\" 2>/dev/null\nprintf '\\n__CC_LOGIN_DONE__:%s\\n' \"$(cat \"$D/login.done\" 2>/dev/null)\"\n"
            let output = await ssh.executeCommand(command, timeout: Self.loginPollTimeout)
            guard !Task.isCancelled, loginRunID == runID else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let doneMarker = "__CC_LOGIN_DONE__:"
            let text = Self.stripANSI(output)
            let processEnded = !text.contains("__CC_ALIVE__") || (text.range(of: doneMarker, options: .backwards).map { range in
                !text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            } ?? false)

            // A dropped SSH channel (no marker) is not the end of the login: it keeps running detached.
            guard text.contains(doneMarker) else {
                // Each poll now gives up after 25 s, so a busy VM gets several tries before the sign-in is dropped.
                if now - lastTransportAt > Self.loginTransportLimit {
                    await cleanupLogin(runID, ssh: ssh)
                    guard loginRunID == runID else { return }
                    loginPhase = .failed("Không đọc được trạng thái CLI qua SSH trong \(Int(Self.loginTransportLimit)) giây. Kết nối lại và thử lại.")
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            lastTransportAt = now
            // The VM's xdg-open shim hands the sign-in page to the terminal as OSC 777 (stripped from `text`), and
            // Claude Code then prints no URL of its own: read those requests from the raw output first.
            if let url = Self.openRequestURLs(in: output).compactMap({ Self.findLoginURL(in: $0) }).first
                ?? Self.findLoginURL(in: Self.cliOutput(text)), loginURL == nil {
                // A localhost callback (redirect_uri=http://localhost:PORT/callback) must reach the CLI in the VM.
                if isVM { await TerminalLoopbackBridge.prepare(for: url) }
                loginURL = url
                if urlSeenAt == nil { urlSeenAt = now }
            }
            let visible = Self.withoutCPUMarker(text.components(separatedBy: doneMarker).first ?? text)
            // CPU time of the sign-in's processes going up is progress too: on an emulated CPU the CLI can work for
            // minutes before it prints its first line. Only a CLI that is idle and silent is stuck.
            var working = false
            if let cpu = Self.loginCPUTicks(in: text) {
                working = lastCPU >= 0 && cpu > lastCPU
                lastCPU = cpu
            }
            if working { lastChange = now }
            let newProgress = visible != lastVisible
            let delta = visible.hasPrefix(lastVisible) ? String(visible.dropFirst(lastVisible.count)) : (newProgress ? visible : "")
            if newProgress { lastVisible = visible; lastChange = now }
            if visible.contains("__CC_CLI_START__"), cliStartedAt == nil { cliStartedAt = now }
            let stageExpired = codeSubmittedAt.map { now - $0 > 120 } ?? false
            if stageExpired, loginPhase == .verifying {
                loginPhase = .waitingForCode
                codeSubmittedAt = nil
                loginMessage = "CLI chưa xác nhận mã. Có thể gửi lại mã hoặc bắt đầu phiên mới."
            }
            if (urlSeenAt.map { now - $0 > Self.loginURLLifetime } ?? false)
                || (loginURL == nil && now - lastChange > Self.loginIdleLimit) {
                await cleanupLogin(runID, ssh: ssh)
                guard loginRunID == runID else { return }
                let ran: String = cliStartedAt.map { " (đã chạy \(Int(now - $0)) s)" } ?? ""
                let idle: String = "Claude Code không in gì và không dùng CPU trong 3 phút" + ran
                    + ": thường là máy ảo không ra được mạng tới claude.ai / platform.claude.com. Kiểm tra mạng của máy ảo (Terminal: curl -I https://claude.ai) rồi thử lại."
                let expired = "Trang đăng nhập đã mở hơn 15 phút mà CLI chưa nhận được xác nhận. Bấm Đăng nhập để lấy liên kết mới."
                loginPhase = .failed(urlSeenAt != nil ? expired : idle)
                return
            }
            if loginURL != nil, loginPhase == .starting {
                loginPhase = .waitingForCode
                loginMessage = ""
            } else if loginPhase == .starting {
                // Live progress instead of a silent spinner: the last line the CLI (or Cityiscoding's script) printed.
                let lastLine = visible.components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .last { !$0.isEmpty && !$0.hasPrefix("__CC_") } ?? ""
                // The elapsed time is shown by the screen's own clock (a number here froze while a poll was stuck).
                loginMessage = lastLine.isEmpty ? "Đang chờ Claude Code…" : String(lastLine.prefix(200))

            }
            if visible.contains("Login successful") {
                loginPhase = .verifying
                // The CLI waits for Enter after "Login successful".
                _ = await ssh.executeCommandOnVPS(loginPrelude(runID) + "if [ -p \"$D/login.fifo\" ] && [ ! -s \"$D/login.done\" ]; then printf '\\n' | timeout 5 tee \"$D/login.fifo\" >/dev/null; fi; echo ok")
                await refreshStatus(ssh: ssh)
                guard !Task.isCancelled, loginRunID == runID else { return }
                await cleanupLogin(runID, ssh: ssh)
                guard loginRunID == runID else { return }
                if case .ready = status {
                    loginPhase = .succeeded
                } else {
                    loginPhase = .failed("Claude báo đăng nhập thành công nhưng không xác nhận được trạng thái.")
                }
                return
            }
            let lowered = delta.lowercased()
            if lowered.contains("invalid code") || lowered.contains("invalid authorization") || lowered.contains("code expired") {
                loginPhase = .waitingForCode
                codeSubmittedAt = nil
                loginMessage = "Mã không hợp lệ hoặc đã hết hạn. Mở lại trang đăng nhập và thử mã mới."
            }
            if processEnded {
                // The CLI exited without reporting success.
                await refreshStatus(ssh: ssh)
                guard !Task.isCancelled, loginRunID == runID else { return }
                await cleanupLogin(runID, ssh: ssh)
                guard loginRunID == runID else { return }
                if case .ready = status {
                    loginPhase = .succeeded
                } else {
                    // What the CLI itself said and its exit code: the last progress line ("đang khởi động Claude
                    // Code… (0 s)") used to be shown instead, which explained nothing.
                    loginPhase = .failed(Self.loginEndReport(visible: visible, done: text.components(separatedBy: doneMarker).last ?? ""))
                }
                return
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
        if !Task.isCancelled, loginRunID == runID {
            await cleanupLogin(runID, ssh: ssh)
            guard loginRunID == runID else { return }
            loginPhase = .failed("Hết thời gian chờ đăng nhập (25 phút).")
        }
    }

    /// Prints `__CC_CPU__:<ticks>`: user + system CPU time of every process in the sign-in's session / group ($P is
    /// the setsid'd login.sh). One `cat` + one `awk`, cheap enough for an emulated CPU every poll.
    nonisolated static let loginCPUProbe = """
    case "$P" in ''|*[!0-9]*) ;; *)
      printf '__CC_CPU__:%s\\n' "$(cat /proc/[0-9]*/stat 2>/dev/null | awk -v p="$P" '{ s=$0; sub(/^.*\\) /, "", s); split(s, a, " "); if (a[3]==p || a[4]==p) t+=a[12]+a[13] } END { print t+0 }')" ;;
    esac

    """

    nonisolated static func loginCPUTicks(in output: String) -> Int? {
        guard let range = output.range(of: "__CC_CPU__:") else { return nil }
        let digits = output[range.upperBound...].prefix { $0.isNumber }
        return Int(digits)
    }

    nonisolated static func withoutCPUMarker(_ text: String) -> String {
        text.components(separatedBy: .newlines).filter { !$0.hasPrefix("__CC_CPU__:") }.joined(separator: "\n")
    }

    /// Why a sign-in ended without success, from the CLI's own last lines (after `__CC_CLI_START__`) and its exit code.
    nonisolated static func loginEndReport(visible: String, done: String) -> String {
        let afterStart = visible.components(separatedBy: "__CC_CLI_START__").dropFirst().joined()
        let lines = cliOutput(afterStart).components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("__CC_") }
        let code = done.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first ?? ""
        var report = "Claude Code đã thoát trước khi đăng nhập xong"
        if code.hasPrefix("exit:") { report += " (mã \(code.dropFirst(5)))" }
        let exitCode = Int(code.hasPrefix("exit:") ? String(code.dropFirst(5)) : "")
        if lines.isEmpty {
            let lastPrep = visible.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                .last { !$0.isEmpty && !$0.hasPrefix("__CC_") } ?? ""
            report += afterStart.isEmpty && !visible.contains("__CC_CLI_START__")
                ? ". Bước chuẩn bị trong máy ảo không hoàn tất: " + lastPrep
                : ", không in thêm gì."
        } else {
            report += ":\n" + lines.suffix(6).map { String($0.prefix(240)) }.joined(separator: "\n")
        }
        if let reason = exitReason(exitCode) { report += "\n" + reason }
        report += "\nCó thể bấm “Đăng nhập trong Terminal”: CLI chạy trong terminal thật, trang đăng nhập mở bằng Safari."
        return report
    }

    /// What a shell exit status says about how the CLI ended (128 + signal for a killed process).
    nonisolated static func exitReason(_ code: Int?) -> String? {
        switch code {
        case 126: return "Không chạy được tệp claude (quyền thực thi hoặc sai kiến trúc)."
        case 127: return "Không tìm thấy lệnh claude hoặc thư viện nó cần."
        case 132: return "CLI bị dừng vì lệnh CPU không hỗ trợ (SIGILL) trên CPU giả lập."
        case 134: return "CLI tự huỷ (SIGABRT)."
        case 137: return "CLI bị hệ thống kết thúc (SIGKILL), thường do hết bộ nhớ."
        case 139: return "CLI bị lỗi truy cập bộ nhớ (SIGSEGV)."
        case 143: return "CLI bị dừng (SIGTERM)."
        default: return nil
        }
    }

    /// Types the code from the Claude sign-in page into the waiting CLI.
    public func submitLoginCode(_ raw: String, ssh: any ClaudeShellHost) async {
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, code.count < 2048,
              !code.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            loginMessage = "Mã không hợp lệ."
            return
        }
        guard loginPhase == .waitingForCode || loginPhase == .starting else { return }
        guard let runID = loginRunID else { return }
        loginMessage = ""
        let encoded = Data(code.utf8).base64EncodedString()
        let script = loginPrelude(runID) + """
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 5"
        if [ -p "$D/login.fifo" ] && [ ! -s "$D/login.done" ]; then
          ( printf %s '\(encoded)' | base64 -d; printf '\\n' ) | $T tee "$D/login.fifo" >/dev/null && echo sent || echo failed
        else
          echo ended
        fi
        """
        let result = await ssh.executeCommandOnVPS(script)
        guard loginRunID == runID else { return }
        if result.contains("sent") {
            codeSubmittedAt = ProcessInfo.processInfo.systemUptime
            loginPhase = .verifying
        } else if result.contains("ended") {
            loginPhase = .failed("Phiên đăng nhập trên máy chủ đã kết thúc. Bấm Đăng nhập để bắt đầu lại.")
        } else {
            loginMessage = "Không gửi được mã tới máy chủ. Thử lại."
        }
    }

    private func loginPrelude(_ runID: String) -> String {
        shellPrelude + "D=\"$D/login-\(runID)\"; mkdir -p \"$D\"\n"
    }

    private func cleanupLogin(_ runID: String, ssh: any ClaudeShellHost) async {
        guard ssh.isConnected else { return }
        _ = await ssh.executeCommandOnVPS(loginPrelude(runID) + """
        P=$(cat "$D/login.pid" 2>/dev/null)
        case "$P" in ''|*[!0-9]*) exit 0;; esac
        if grep -Fqa "$D/login.sh" "/proc/$P/cmdline" 2>/dev/null; then
          kill -TERM -- "-$P" 2>/dev/null
          pkill -TERM -P "$P" 2>/dev/null
          kill -TERM "$P" 2>/dev/null
        fi
        echo cancelled > "$D/login.done"
        """)
    }

    private var terminalLoginWatch: Task<Void, Never>?
    private var terminalLoginRun = 0

    /// What the terminal sign-in is doing, for the screens ("" = nothing): starting the VM, installing Claude Code, or
    /// waiting for the CLI in its terminal tab.
    @Published public private(set) var terminalLoginNote = ""
    /// A terminal sign-in is being prepared or followed (the screens offer to stop following it).
    @Published public private(set) var terminalLoginActive = false

    /// The sign-in of the terminal VM in one tap: starts the VM when it is off, installs Claude Code when it is
    /// missing, then runs `claude auth login` in a terminal tab (its page opens in Safari, the terminal bridges the
    /// callback) and follows it until the CLI reports the result. Nothing to paste. `force` signs in again although
    /// the status says signed in (the CLI refused its sign-in, or another kind of sign-in is wanted).
    public func signInInTerminal(kind: LoginKind = .subscription, force: Bool = false) async {
        guard isVM, kind != .gateway else { return }
        terminalLoginRun &+= 1
        let run = terminalLoginRun
        terminalLoginWatch?.cancel()
        terminalLoginWatch = nil
        terminalLoginActive = true
        loginMessage = ""
        let host = VMGuestSSH.shared
        let started = Date()
        if !host.isConnected {
            terminalLoginNote = "Đang khởi động máy ảo terminal…"
            let ready = await AlpineRuntimeService.shared.prepare()
            guard run == terminalLoginRun else { return }
            guard ready, host.isConnected else {
                endTerminalLogin("Máy ảo terminal chưa chạy được: mở tab Terminal xem lỗi rồi thử lại.")
                AppDiagnosticLog.shared.record("claude", "terminal sign-in: the VM did not start", level: "warning")
                return
            }
        }
        terminalLoginNote = "Đang kiểm tra Claude Code…"
        await refreshStatus(ssh: host)
        guard run == terminalLoginRun else { return }
        if case .notInstalled = status {
            terminalLoginNote = "Đang cài Claude Code chính thức (lần đầu mất vài phút)…"
            await install(ssh: host)
            guard run == terminalLoginRun else { return }
            if case .notInstalled = status {
                let reason = installLog.split(separator: "\n").last.map(String.init) ?? "không rõ lỗi"
                endTerminalLogin("Chưa cài được Claude Code: " + reason)
                AppDiagnosticLog.shared.record("claude", "terminal sign-in: install failed: " + reason, level: "warning")
                return
            }
        }
        if isReady && !force {
            endTerminalLogin("Claude Code đã đăng nhập sẵn.")
            return
        }
        AppDiagnosticLog.shared.record("claude", "terminal sign-in started (\(kind.rawValue)), ready after \(Int(Date().timeIntervalSince(started))) s")
        loginInTerminal(kind: kind, ssh: host, force: force)
    }

    /// Stops following the terminal sign-in (the command in the terminal tab is left alone).
    public func cancelTerminalLogin() {
        terminalLoginRun &+= 1
        terminalLoginWatch?.cancel()
        terminalLoginWatch = nil
        endTerminalLogin("")
    }

    private func endTerminalLogin(_ message: String) {
        terminalLoginActive = false
        terminalLoginNote = ""
        loginMessage = message
    }

    /// The command goes to a new terminal tab and writes the CLI's exit code to a marker file, which is read every
    /// five seconds for ten minutes: success turns the screens green without another tap, a failure says so.
    public func loginInTerminal(kind: LoginKind, ssh: any ClaudeShellHost, force: Bool = true) {
        let flags = kind.loginFlags.isEmpty ? "" : " " + kind.loginFlags
        let marker = "/tmp/3012-claude-login-" + String(UUID().uuidString.prefix(8))
        NotificationCenter.default.post(name: .cityiscodingRunInTerminal, object: nil,
                                        userInfo: ["command": "claude auth login\(flags); echo $? > \(marker); claude auth status"])
        terminalLoginRun &+= 1
        let run = terminalLoginRun
        loginMessage = ""
        // `.succeeded` at the end must be a change, for the screens that react to it.
        if loginPhase == .succeeded { loginPhase = .idle }
        terminalLoginActive = true
        terminalLoginNote = "Đang chờ đăng nhập trong tab Terminal: trang đăng nhập mở bằng Safari, bấm Authorize rồi quay lại app."
        let started = Date()
        terminalLoginWatch?.cancel()
        terminalLoginWatch = Task { [weak self] in
            for poll in 1...120 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled, run == self.terminalLoginRun else { return }
                let code = await ssh.executeCommand("cat \(marker) 2>/dev/null", timeout: 15)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !Task.isCancelled, run == self.terminalLoginRun else { return }
                let seconds = Int(Date().timeIntervalSince(started))
                if code == "0" {
                    await self.refreshStatus(ssh: ssh)
                    guard run == self.terminalLoginRun else { return }
                    self.terminalLoginWatch = nil
                    self.endTerminalLogin("")
                    self.loginPhase = .succeeded
                    AppDiagnosticLog.shared.record("claude", "terminal sign-in done after \(seconds) s")
                    return
                }
                if let failure = Int(code) {
                    self.terminalLoginWatch = nil
                    self.endTerminalLogin("Đăng nhập trong Terminal không thành công (mã \(failure)). Xem tab Terminal rồi thử lại.")
                    AppDiagnosticLog.shared.record("claude", "terminal sign-in failed with exit code \(failure) after \(seconds) s", level: "warning")
                    return
                }
                // Signed in some other way (claude typed in a terminal): every 30 s, unless a new sign-in was asked.
                if !force, poll % 6 == 0 {
                    await self.refreshStatus(ssh: ssh)
                    guard run == self.terminalLoginRun else { return }
                    if self.isReady {
                        self.terminalLoginWatch = nil
                        self.endTerminalLogin("")
                        self.loginPhase = .succeeded
                        AppDiagnosticLog.shared.record("claude", "signed in (seen by the status) after \(seconds) s")
                        return
                    }
                }
            }
            guard let self, run == self.terminalLoginRun else { return }
            self.terminalLoginWatch = nil
            self.endTerminalLogin("Chưa thấy đăng nhập xong sau 10 phút. Xem tab Terminal rồi bấm đăng nhập lại.")
            AppDiagnosticLog.shared.record("claude", "terminal sign-in not finished after 10 minutes", level: "warning")
        }
    }

    public func cancelLogin(ssh: any ClaudeShellHost) async {
        let runID = loginRunID
        loginRunID = nil
        loginTask?.cancel()
        loginTask = nil
        loginPhase = .idle
        loginURL = nil
        loginMessage = ""
        if let runID { await cleanupLogin(runID, ssh: ssh) }
    }

    // MARK: - Running prompts

    /// An informational line in the Claude chat (slash command results); never sent to Claude.
    public func postNote(_ text: String) {
        messages.append(ClaudeCodeMessage(role: .system, text: text))
    }

    private var shellPrelude: String { Scripts.prelude(vm: isVM) }

    /// Another account is active: a session belongs to the account that made it.
    public func switchedAccount(ssh: any ClaudeShellHost) async {
        sessionID = nil
        sessionModel = ""
        postNote("Đã đổi tài khoản Claude: tin nhắn tiếp theo bắt đầu phiên mới.")
        await refreshStatus(ssh: ssh)
    }

    public func newConversation() {
        guard !isRunning else { return }
        messages = []
        sessionID = nil
        changedRemoteFiles = []
        runNote = ""
        canResumeWatching = false
    }

    /// `display` is what the chat shows when `prompt` also carries editor context.
    /// `rules` is what Claude Code cannot read by itself (role, Cursor rules, global rules): it goes into the system
    /// prompt of every run, so editing a rule applies from the next message.
    public func send(_ prompt: String, display: String? = nil, rules: String = "", rulesNote: String = "",
                     ssh: any ClaudeShellHost) async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isRunning else { return }
        // The VM's SSH connection can drop for a moment while the guest is busy; it reconnects on demand.
        if isVM, !ssh.isConnected { _ = await VMGuestSSH.shared.connect(timeout: 15) }
        guard ssh.isConnected else {
            runNote = "Chưa kết nối SSH."
            return
        }
        guard case .ready = status else {
            runNote = "Cần cài Claude Code và đăng nhập trước (tab Tài khoản)."
            return
        }
        let capped = text.count > 120_000 ? String(text.prefix(120_000)) + "\n\n[…đã cắt bớt vì quá dài]" : text
        isRunning = true
        canResumeWatching = false
        runNote = ""
        sawResult = false
        consumedLines = 0
        changedRemoteFiles = []
        messages.append(ClaudeCodeMessage(role: .user, text: display ?? text))
        if !rulesNote.isEmpty { append(.system, rulesNote) }

        let id = "r" + String(UUID().uuidString.prefix(8)).lowercased()
        currentRunID = id
        var args: [String]
        switch permissionMode {
        case .plan: args = ["--permission-mode", "plan"]
        case .acceptEdits: args = ["--permission-mode", "acceptEdits"] + (allowShell ? ["--allowedTools", "Bash"] : [])
        case .full: args = ["--permission-mode", "acceptEdits", "--allowedTools", Self.allTools]
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty { args += ["--model", trimmedModel] }
        if let sessionID { args += ["--resume", sessionID] }
        if !rules.isEmpty { args += ["--append-system-prompt", rules] }
        let argString = args.map { shellQuote($0) }.joined(separator: " ")

        let promptB64 = Data(capped.utf8).base64EncodedString()
        var launch = shellPrelude
        launch += Scripts.write(Scripts.run, name: "run.sh")
        launch += "printf %s '\(promptB64)' | base64 -d > \"$D/\(id).prompt\"\n"
        launch += "WD=\(remoteDirectoryExpression())\n"
        launch += """
            S=""; command -v setsid >/dev/null 2>&1 && S=setsid
            nohup $S sh "$D/run.sh" \(id) "$WD" \(argString) </dev/null >/dev/null 2>&1 &
            echo $! > "$D/\(id).pid"
            echo started
            """
        let output = await ssh.executeCommandOnVPS(launch)
        guard output.contains("started") else {
            messages.append(ClaudeCodeMessage(role: .error, text: "Không khởi chạy được Claude Code trên máy chủ: \(output.prefix(300))"))
            isRunning = false
            currentRunID = nil
            return
        }
        runTask = Task { await self.watch(runID: id, ssh: ssh) }
    }

    /// Picks the output of a run that was still going when the connection dropped.
    public func resumeWatching(ssh: any ClaudeShellHost) {
        guard canResumeWatching, !isRunning, let id = currentRunID, ssh.isConnected else { return }
        canResumeWatching = false
        isRunning = true
        runNote = ""
        runTask = Task { await self.watch(runID: id, ssh: ssh) }
    }

    public func stop(ssh: any ClaudeShellHost) async {
        guard let id = currentRunID, ssh.isConnected else { return }
        _ = await ssh.executeCommandOnVPS(shellPrelude + "P=$(cat \"$D/\(id).pid\" 2>/dev/null); if [ -n \"$P\" ]; then kill -TERM -- \"-$P\" 2>/dev/null; kill -TERM \"$P\" 2>/dev/null; fi; echo 143 > \"$D/\(id).exit\"; echo ok")
        runNote = "Đã gửi lệnh dừng."
    }

    /// "~", "~/dir" and absolute paths as a shell word.
    private func remoteDirectoryExpression() -> String {
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "~" { return "\"$HOME\"" }
        if trimmed.hasPrefix("~/") { return "\"$HOME\"" + shellQuote("/" + String(trimmed.dropFirst(2))) }
        return shellQuote(trimmed)
    }

    private func watch(runID: String, ssh: any ClaudeShellHost) async {
        var misses = 0
        let deadline = Date().addingTimeInterval(60 * 60)
        while !Task.isCancelled, Date() < deadline {
            // The exit code is read first, so a finished run is always read to its last line.
            var command = shellPrelude
            command += "ID=\(runID)\n"
            command += "E=\"$(cat \"$D/$ID.exit\" 2>/dev/null)\"\n"
            command += "sed -n '\(consumedLines + 1),$p' \"$D/$ID.jsonl\" 2>/dev/null\n"
            command += "printf '\\n__3012_CC_EXIT__:%s\\n' \"$E\"\n"
            let output = await ssh.executeCommandOnVPS(command)
            let parsed = Self.splitPoll(output)
            if parsed.transportError {
                misses += 1
                if misses >= 6 {
                    runNote = "Mất kết nối tới máy chủ. Claude có thể vẫn đang chạy ở đó — kết nối lại rồi bấm “Tiếp tục theo dõi”."
                    canResumeWatching = true
                    isRunning = false
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            misses = 0
            let finished = parsed.exitCode != nil
            var handled = 0
            for line in parsed.lines {
                if ingest(line) {
                    handled += 1
                } else if finished {
                    append(.system, String(line.prefix(400)))
                    handled += 1
                } else {
                    break // most likely a half-written line: read it again next time
                }
            }
            consumedLines += handled
            if finished, handled == parsed.lines.count {
                await finishRun(id: runID, exitCode: parsed.exitCode ?? 0, ssh: ssh)
                return
            }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
        }
        if !Task.isCancelled {
            runNote = "Hết thời gian theo dõi (60 phút). Claude có thể vẫn đang chạy trên máy chủ."
            isRunning = false
        }
    }

    private func finishRun(id: String, exitCode: Int, ssh: any ClaudeShellHost) async {
        if exitCode != 0 && !sawResult {
            let errorText = await ssh.executeCommandOnVPS(shellPrelude + "tail -c 1500 \"$D/\(id).err\" 2>/dev/null")
            let cleaned = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
            append(.error, cleaned.isEmpty ? "Claude Code kết thúc với mã \(exitCode)." : cleaned)
        }
        let note = await ssh.executeCommandOnVPS(shellPrelude + "head -c 400 \"$D/\(id).note\" 2>/dev/null; rm -f \"$D/\(id).prompt\" \"$D/\(id).jsonl\" \"$D/\(id).err\" \"$D/\(id).exit\" \"$D/\(id).pid\" \"$D/\(id).note\"")
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedNote.hasPrefix("Cityiscoding:") { append(.system, trimmedNote) }
        isRunning = false
        currentRunID = nil
        // Claude Code edits the project in its own session: the project map and graphify's graph follow.
        ProjectMapService.shared.noteEdited()
        if !changedRemoteFiles.isEmpty {
            runNote = "Claude đã sửa \(changedRemoteFiles.count) file trên máy chủ."
        }
    }

    nonisolated static func splitPoll(_ output: String) -> (lines: [String], exitCode: Int?, transportError: Bool) {
        let marker = "__3012_CC_EXIT__:"
        guard let range = output.range(of: marker, options: .backwards) else {
            return ([], nil, true)
        }
        let body = output[..<range.lowerBound]
        let digits = output[range.upperBound...].prefix { $0.isNumber || $0 == "-" }
        let lines = body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return (lines, digits.isEmpty ? nil : Int(digits), false)
    }

    // MARK: - stream-json

    private func append(_ role: ClaudeCodeMessage.Role, _ text: String, activity: AgentActivity? = nil, isThinking: Bool = false) {
        messages.append(ClaudeCodeMessage(role: role, text: text, activity: activity, isThinking: isThinking))
        if messages.count > 400 { messages.removeFirst(messages.count - 400) }
    }

    /// A run that ended (or was lost) leaves no step spinning.
    private func finishOpenSteps() {
        for index in messages.indices where messages[index].activity?.state == .running {
            messages[index].activity?.state = .done
        }
    }

    private func applyToolResult(_ block: [String: Any]) {
        guard let id = block["tool_use_id"] as? String,
              let index = messages.lastIndex(where: { $0.activity?.id == id }) else { return }
        var output = (block["content"] as? String) ?? ""
        if let parts = block["content"] as? [[String: Any]] {
            output = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        receivedCharacters += output.count
        messages[index].activity?.state = (block["is_error"] as? Bool) == true ? .failed : .done
        // An edit's preview already says what changed.
        let isEdit = !(messages[index].activity?.added.isEmpty ?? true) || !(messages[index].activity?.removed.isEmpty ?? true)
        if !isEdit || messages[index].activity?.state == .failed {
            messages[index].activity?.output = AgentToolResult.clipped(output)
        }
    }

    nonisolated static func activity(id: String, name: String, input: [String: Any]) -> AgentActivity {
        func text(_ key: String, _ limit: Int) -> String { String(((input[key] as? String) ?? "").prefix(limit)) }
        let detail = ["file_path", "notebook_path", "command", "pattern", "url", "query", "description", "path"]
            .lazy.compactMap { input[$0] as? String }.first ?? ""
        var removed = text("old_string", 3000)
        var added = text("new_string", 3000)
        if name == "Write" { added = text("content", 3000) }
        if name == "NotebookEdit" { added = text("new_source", 3000) }
        if let edits = input["edits"] as? [[String: Any]] {
            removed = String(edits.compactMap { $0["old_string"] as? String }.joined(separator: "\n").prefix(3000))
            added = String(edits.compactMap { $0["new_string"] as? String }.joined(separator: "\n").prefix(3000))
        }
        let todos = ((input["todos"] as? [[String: Any]]) ?? []).compactMap { item -> AgentActivity.Todo? in
            guard let content = (item["content"] as? String) ?? (item["subject"] as? String) else { return nil }
            return AgentActivity.Todo(text: content, status: (item["status"] as? String) ?? "pending")
        }
        return AgentActivity(id: id, name: name, detail: String(detail.replacingOccurrences(of: "\n", with: " ").prefix(200)),
                             state: .running, removed: removed, added: added, todos: todos)
    }

    /// Returns false when the line is not (yet) a complete JSON object.
    private func ingest(_ line: String) -> Bool {
        guard let data = line.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = object["type"] as? String else { return false }
        switch type {
        case "system":
            if (object["subtype"] as? String) == "init" {
                if let id = object["session_id"] as? String { sessionID = id }
                let model = (object["model"] as? String) ?? ""
                sessionModel = model
            }
        case "assistant":
            if let message = object["message"] as? [String: Any],
               let blocks = message["content"] as? [[String: Any]] {
                for block in blocks {
                    switch block["type"] as? String {
                    case "text":
                        if let text = block["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            receivedCharacters += text.count
                            append(.assistant, text)
                        }
                    case "thinking":
                        if let text = block["thinking"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            receivedCharacters += text.count
                            append(.system, String(text.prefix(4000)), isThinking: true)
                        }
                    case "tool_use":
                        let name = (block["name"] as? String) ?? "tool"
                        let input = (block["input"] as? [String: Any]) ?? [:]
                        let toolID = (block["id"] as? String) ?? UUID().uuidString
                        append(.tool, Self.describeTool(name: name, input: input),
                               activity: Self.activity(id: toolID, name: name, input: input))
                        if ["Edit", "Write", "MultiEdit", "NotebookEdit"].contains(name),
                           let path = (input["file_path"] as? String) ?? (input["notebook_path"] as? String),
                           !changedRemoteFiles.contains(path) {
                            changedRemoteFiles.append(path)
                        }
                    default:
                        break
                    }
                }
            }
        case "user":
            // Tool results come back as "user" messages.
            if let message = object["message"] as? [String: Any],
               let blocks = message["content"] as? [[String: Any]] {
                for block in blocks where (block["type"] as? String) == "tool_result" { applyToolResult(block) }
            }
        case "result":
            sawResult = true
            if let id = object["session_id"] as? String { sessionID = id }
            let isError = (object["is_error"] as? Bool) ?? false
            let result = (object["result"] as? String) ?? ""
            if isError {
                append(.error, result.isEmpty ? "Claude Code báo lỗi." : result)
            } else if !result.isEmpty, messages.last(where: { $0.role == .assistant })?.text != result {
                append(.assistant, result)
            }
            finishOpenSteps()
            var note: [String] = []
            if let ms = object["duration_ms"] as? Double { note.append(String(format: "%.1fs", ms / 1000)) }
            if let turns = object["num_turns"] as? Int, turns > 1 { note.append("\(turns) lượt") }
            if let out = (object["usage"] as? [String: Any])?["output_tokens"] as? Int, out > 0 { note.append("↓\(out) token") }
            if let cost = object["total_cost_usd"] as? Double, cost > 0 { note.append(String(format: "$%.4f", cost)) }
            if !note.isEmpty { append(.system, "✓ " + note.joined(separator: " · ")) }
            if (object["subtype"] as? String) == "error_max_turns" { append(.system, "Claude Code dừng vì đạt số lượt tối đa. Gõ “tiếp tục” để làm tiếp.") }
        default:
            break
        }
        return true
    }

    nonisolated static func describeTool(name: String, input: [String: Any]) -> String {
        func short(_ value: Any?, limit: Int = 140) -> String {
            let text = (value as? String) ?? ""
            return text.count > limit ? String(text.prefix(limit)) + "…" : text
        }
        switch name {
        case "Edit", "MultiEdit", "Write", "Read", "NotebookEdit":
            return "🔧 \(name): " + short(input["file_path"] ?? input["notebook_path"])
        case "Bash":
            return "🔧 Bash: " + short(input["command"])
        case "Glob", "Grep":
            return "🔧 \(name): " + short(input["pattern"])
        case "WebFetch":
            return "🔧 WebFetch: " + short(input["url"])
        case "WebSearch":
            return "🔧 WebSearch: " + short(input["query"])
        default:
            return "🔧 \(name)"
        }
    }

    // MARK: - Terminal output helpers

    /// Removes colour/cursor sequences and OSC hyperlinks, and carriage returns, from pty output.
    nonisolated static func stripANSI(_ text: String) -> String {
        var result = text
        let patterns = [
            "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)",
            "\u{1B}\\[[0-?]*[ -/]*[@-~]",
            "\u{1B}[()][0-9A-Za-z]",
            "\u{1B}[=>]"
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        return result.replacingOccurrences(of: "\r", with: "")
    }

    /// URLs a program asked the guest's `xdg-open` shim to open (OSC 777 `cityiscoding-open`, possibly inside tmux
    /// passthrough), in order.
    nonisolated static func openRequestURLs(in raw: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"\u001B\]777;cityiscoding-open;([^\u0007\u001B]+)(?:\u0007|\u001B\\)"#) else { return [] }
        let ns = raw as NSString
        return regex.matches(in: raw, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
    }

    /// The sign-in page the CLI prints (claude.ai / claude.com / anthropic.com OAuth link).
    /// What came after the CLI started: the installer's own messages are not searched for the sign-in address.
    /// The start marker may have scrolled out of the tail that is read, and then everything is the CLI's.
    nonisolated static func cliOutput(_ text: String) -> String {
        if let start = text.range(of: "__CC_CLI_START__", options: .backwards) { return String(text[start.upperBound...]) }
        return text.contains("Cityiscoding: đang cài") ? "" : text
    }

    nonisolated static func findLoginURL(in text: String) -> URL? {
        // PTYs can hard-wrap a long authorization query. Join only continuation lines made entirely of URL
        // characters, never prose after a URL. Require the CLI's actual authorization parameters, not docs links.
        let clean = stripANSI(text)
        let joined = clean.replacingOccurrences(of: #"(?<=\S)\n[ \t]*(?=[A-Za-z0-9%_~&=+/?#.-]+(?:\s|$))"#,
                                                with: "", options: .regularExpression)
        guard let regex = try? NSRegularExpression(pattern: #"https://[^\s\"'<>\u001B]+"#) else { return nil }
        let ns = joined as NSString
        for match in regex.matches(in: joined, range: NSRange(location: 0, length: ns.length)) {
            let raw = ns.substring(with: match.range)
            guard let parts = URLComponents(string: raw), let url = parts.url,
                  let host = parts.host?.lowercased(), parts.user == nil, parts.password == nil,
                  parts.port == nil || parts.port == 443 else { continue }
            let trustedHost = ["claude.ai", "claude.com", "anthropic.com"].contains { host == $0 || host.hasSuffix("." + $0) }
            let query = parts.queryItems ?? []
            if trustedHost, parts.path.hasSuffix("/authorize"),
               ["client_id", "redirect_uri", "state", "code_challenge"].allSatisfy({ name in
                   query.contains { $0.name == name && !($0.value ?? "").isEmpty }
               }), !raw.contains("%\n") { return url }
        }
        return nil
    }
}
