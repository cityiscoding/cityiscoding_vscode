import Foundation
import UIKit

/// GitHub's models (Grok, GPT, Claude, Gemini… as offered by the user's Copilot plan) through the **official GitHub
/// Copilot CLI** (`@github/copilot`) inside the terminal VM.
///
/// GitHub Models (the old REST inference API) was retired, so the supported way for a third-party app is the CLI:
/// it signs in by itself (`copilot login`, GitHub's device flow: the app only shows the link and code) or reads a
/// token from `COPILOT_GITHUB_TOKEN`. Cityiscoding never uses Copilot's or VS Code's OAuth client and never talks to
/// Copilot's private endpoints. The account token is handed to the CLI only when it is a kind the CLI documents
/// (fine-grained PAT with "Copilot Requests", or a GitHub OAuth / app user token); classic `ghp_` tokens are not.
@MainActor
public final class CopilotCLIService: ObservableObject {
    public static let shared = CopilotCLIService()

    public enum Status: Equatable {
        case unknown
        case checking
        case vmNotReady
        case notInstalled
        case installed(version: String)
        case failed(String)
    }

    /// The Copilot plan the user bought: decides which models are suggested first (GitHub decides real access).
    public enum Plan: String, CaseIterable, Identifiable {
        case free, pro, proPlus, business, enterprise
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .free: return "Copilot Free"
            case .pro: return "Copilot Pro"
            case .proPlus: return "Copilot Pro+"
            case .business: return "Copilot Business"
            case .enterprise: return "Copilot Enterprise"
            }
        }
    }

    @Published public private(set) var status: Status = .unknown
    @Published public private(set) var installLog = ""
    @Published public private(set) var isInstalling = false
    @Published public private(set) var models: [String] = []
    @Published public private(set) var loginURL: URL?
    @Published public private(set) var loginCode = ""
    @Published public private(set) var loginMessage = ""
    @Published public private(set) var loggingIn = false
    @Published public var plan: Plan = Plan(rawValue: UserDefaults.standard.string(forKey: "3012.copilot.plan") ?? "") ?? .pro {
        didSet {
            UserDefaults.standard.set(plan.rawValue, forKey: "3012.copilot.plan")
            AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
        }
    }
    /// Give the CLI the GitHub account token of the app (only supported token kinds).
    @Published public var useAccountToken: Bool = UserDefaults.standard.object(forKey: "3012.copilot.useAccountToken") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useAccountToken, forKey: "3012.copilot.useAccountToken") }
    }
    /// The CLI confirmed its own sign-in (the app does not read the CLI's credentials). The key is new: older builds
    /// stored `true` as soon as the CLI had merely created its config folder.
    @Published public private(set) var signedInByCLI: Bool = UserDefaults.standard.bool(forKey: CopilotCLIService.verifiedKey) {
        didSet {
            UserDefaults.standard.set(signedInByCLI, forKey: Self.verifiedKey)
            // The account row above says so at once ("@name" from the CLI is kept).
            if signedInByCLI, !AgentAccountService.shared.current(.copilot).info.hasPrefix("@") {
                AgentAccountService.shared.note(.copilot, info: "đã đăng nhập")
            }
        }
    }
    nonisolated static var verifiedKey: String { "3012.copilot.cliVerified" + AgentAccountStorage.activeID(.copilot) }
    /// Bumped when a sign-in started in the app is verified (the chat then resends the waiting message).
    @Published public private(set) var loginSucceededCount = 0
    private var rpcInFlight = false

    private var loginTask: Task<Void, Never>?
    private static let modelsKey = "3012.copilot.serverModels"
    private static let modelNamesKey = "3012.copilot.serverModelNames"
    /// Display names of the server's models (id → name).
    @Published public private(set) var modelNames: [String: String] = [:]
    @Published public private(set) var modelsMessage = ""
    @Published public private(set) var fetchingModels = false
    private var loginWake = false
    /// The sign-in was checked once since the app started.
    private var probedThisLaunch = false
    /// What the last `refreshStatus` learned about the sign-in (nil: the CLI did not say).
    private var lastProbe: Bool?

    private init() {
        // Only models GitHub returned for this account are kept (the old seeded / --help lists are dropped).
        models = UserDefaults.standard.stringArray(forKey: Self.modelsKey) ?? []
        modelNames = (UserDefaults.standard.dictionary(forKey: Self.modelNamesKey) as? [String: String]) ?? [:]
        UserDefaults.standard.removeObject(forKey: "3012.copilot.models")
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.loginWake = true }
        }
    }

    /// The standalone binary is installed and upgraded by the app (button "Cài / cập nhật"); the CLI's own
    /// auto-update is off because on Alpine it drops packages into ~/.cache/copilot/pkg that fail to load
    /// (github/copilot-cli#3696, and the Node-API errors seen with the npm package on Alpine).
    nonisolated static var prelude: String { basePrelude + AgentAccountStorage.exports(.copilot) }
    nonisolated static let basePrelude = """
export PATH="/usr/local/bin:$HOME/.local/bin:$PATH"
export COPILOT_AUTO_UPDATE=false
export HOME=/var/lib/cityiscoding-home
mkdir -p "$HOME" /var/cache/xdg /tmp
export XDG_CACHE_HOME=/var/cache/xdg XDG_DATA_HOME=/var/cache/xdg XDG_STATE_HOME=/var/cache/xdg TMPDIR=/tmp
for f in .copilot .config/github-copilot; do [ -e "$HOME/$f" ] || [ ! -e "/root/$f" ] || { mkdir -p "$(dirname "$HOME/$f")"; cp -a "/root/$f" "$HOME/$f" 2>/dev/null; }; done
D="$HOME/.3012-copilot"; mkdir -p "$D"; chmod 700 "$D"
""" + "\n"


    /// The account token when the CLI accepts its kind: fine-grained PAT, OAuth app token or GitHub App user token.
    public var accountTokenKind: String? {
        let token = GitHubAccountService.shared.activeToken
        if token.hasPrefix("github_pat_") { return "fine-grained PAT" }
        if token.hasPrefix("gho_") { return "OAuth token" }
        if token.hasPrefix("ghu_") { return "GitHub App user token" }
        return nil
    }

    public var accountTokenUnsupported: Bool {
        let token = GitHubAccountService.shared.activeToken
        return !token.isEmpty && accountTokenKind == nil
    }

    public var canAnswer: Bool {
        if case .installed = status { return signedInByCLI || (useAccountToken && accountTokenKind != nil) }
        return false
    }

    /// "default" (the account's default model, chosen by the CLI) followed by exactly the models GitHub's server
    /// lists for this account (`models.list`). Nothing is invented: before the list arrives only "default" exists.
    public var suggestedModels: [String] {
        ["default"] + models.filter { $0 != "default" }
    }

    public func displayName(for id: String) -> String {
        id == "default" ? "Mặc định của tài khoản (Copilot tự chọn)" : (modelNames[id] ?? id)
    }

    // MARK: - Status / install

    private func vmReady() async -> Bool {
        guard await AlpineRuntimeService.shared.prepare(), VMGuestSSH.shared.isConnected else {
            status = .vmNotReady
            return false
        }
        return true
    }

    public func refreshStatus() async {
        await refreshStatus(loadModels: true)
    }

    /// Another account is active: forget what was known about the previous one and ask the CLI again.
    public func switchedAccount() async {
        cancelLogin()
        signedInByCLI = UserDefaults.standard.bool(forKey: Self.verifiedKey)
        probedThisLaunch = false
        models = []
        modelNames = [:]
        modelsMessage = ""
        UserDefaults.standard.removeObject(forKey: Self.modelsKey)
        UserDefaults.standard.removeObject(forKey: Self.modelNamesKey)
        await refreshStatus(loadModels: true)
    }

    /// The model list takes minutes on the emulated CPU: it is fetched in the background, and not at all while a
    /// message is waiting to be sent.
    private func refreshStatus(loadModels: Bool) async {
        lastProbe = nil
        guard await vmReady() else { return }
        status = .checking
        await upgradeWrapperIfNeeded()
        let result = await VMGuestSSH.shared.run(Self.prelude + """
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 40"
        if command -v copilot >/dev/null 2>&1; then
          printf 'path:%s\\n' "$(readlink -f "$(command -v copilot)")"
          if [ -f /etc/alpine-release ]; then
            grep -q 'cityiscoding-copilot-glibc' "$(command -v copilot)" 2>/dev/null && echo "mode:glibc" || echo "mode:musl"
          fi
          printf 'version:%s\\n' "$($T copilot --version 2>&1 | head -n 1)"
        else
          echo missing
        fi
        """, timeout: 120)
        let output = result.output
        if result.code != 0, output.hasPrefix("[SSH]") || output.isEmpty {
            status = .failed("Không đọc được trạng thái Copilot CLI (kết nối máy ảo bị ngắt). Thử lại.")
            return
        }
        if output.contains("missing") && !output.contains("version:") {
            status = .notInstalled
            return
        }
        // The npm build runs on Alpine's Node and fails with Node-API errors: replace it with the standalone binary.
        if output.contains("node_modules") || output.contains("mode:musl") || output.contains("has not been loaded") || output.contains("cliUserArgs") {
            installLog = "Bản Copilot CLI hiện có (gói npm hoặc bản musl) không chạy được trên Alpine: module native của nó báo “Node-API symbol … has not been loaded”. Bấm “Cài Copilot CLI chính thức” để cài bản glibc chính thức chạy trong Debian tối giản.\n"
            status = .notInstalled
            return
        }
        var version = output.components(separatedBy: "\n").first { $0.hasPrefix("version:") }.map { String($0.dropFirst(8)) } ?? ""
        // "GitHub Copilot CLI 1.0.116." → "1.0.116"
        if let range = version.range(of: #"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?"#, options: .regularExpression),
           !version.lowercased().contains("error") {
            version = String(version[range])
        }
        if version.lowercased().contains("error") || version.lowercased().contains("not found") {
            status = .failed("copilot --version lỗi: " + String(version.prefix(200)))
            return
        }
        status = .installed(version: version.trimmingCharacters(in: .whitespaces))
        if !loggingIn, !probedThisLaunch || !signedInByCLI {
            lastProbe = await probeSignedIn()
            if let signedIn = lastProbe {
                probedThisLaunch = true
                signedInByCLI = signedIn
            }
        }
        if loadModels { loadModelsInBackground() }
    }

    private func loadModelsInBackground() {
        guard models.isEmpty, signedInByCLI || (useAccountToken && accountTokenKind != nil) else { return }
        Task { await fetchServerModels() }
    }

    /// Asks GitHub (through the official CLI's headless JSON-RPC server, `models.list` = "Lists Copilot models
    /// available to the authenticated user") which models this account may use. The CLI does the request with
    /// its own sign-in; the app only reads the list.
    @discardableResult
    public func fetchServerModels() async -> Bool {
        guard !fetchingModels, await vmReady() else { return false }
        fetchingModels = true
        defer { fetchingModels = false }
        modelsMessage = "Đang lấy danh sách model từ GitHub…"
        let export = await tokenExport()
        let answer = await rpc("models.list", export: export, wait: 170)
        guard let result = answer.reply?.result, let list = CopilotOutput.models(in: result) else {
            let detail = answer.reply?.error ?? answer.errors
            modelsMessage = "GitHub chưa trả danh sách model" + (detail.isEmpty ? "." : ": " + String(detail.suffix(300)))
            return false
        }
        models = list.map(\.id)
        modelNames = Dictionary(list.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        UserDefaults.standard.set(models, forKey: Self.modelsKey)
        UserDefaults.standard.set(modelNames, forKey: Self.modelNamesKey)
        modelsMessage = list.isEmpty ? "GitHub trả về 0 model cho tài khoản này." : "GitHub trả về \(list.count) model cho tài khoản này."
        AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
        return true
    }

    /// One request to the CLI's headless JSON-RPC server (`copilot --headless --stdio`). The CLI talks to GitHub
    /// with its own sign-in; the app only reads the answer.
    private func rpc(_ method: String, export: String, wait: Int) async -> (reply: CopilotOutput.RPCReply?, errors: String) {
        while rpcInFlight { try? await Task.sleep(nanoseconds: 500_000_000) }
        rpcInFlight = true
        defer { rpcInFlight = false }
        let request = #"{"jsonrpc":"2.0","id":1,"method":""# + method + #"","params":{}}"#
        let script = Self.prelude + export + """
        OUT="$D/rpc.out"; : > "$OUT"
        M=--stdio; W=\(wait)
        REQ='\(request)'
        LEN=$(printf %s "$REQ" | wc -c | tr -d ' ')
        ( { printf 'Content-Length: %s\\r\\n\\r\\n%s' "$LEN" "$REQ"; sleep $W; } | copilot --headless $M >> "$OUT" 2>"$D/rpc.err" ) </dev/null >/dev/null 2>&1 &
        P=$!
        i=0
        while [ $i -lt \(wait) ]; do
          grep -q '"id":1' "$OUT" 2>/dev/null && grep -q '"result"\\|"error"' "$OUT" 2>/dev/null && break
          kill -0 $P 2>/dev/null || break
          sleep 1; i=$((i+1))
        done
        sleep 1
        # Never write these patterns literally: pkill -f would match (and kill) this very script.
        pkill -f "copilot --headless $M" 2>/dev/null; kill $P 2>/dev/null; pkill -f "sleep $W" 2>/dev/null
        echo "__RPC_BEGIN__"; cat "$OUT"; echo; echo "__RPC_END__"
        tail -c 600 "$D/rpc.err" 2>/dev/null
        """
        let result = await VMGuestSSH.shared.run(script, timeout: TimeInterval(wait + 70))
        let body = result.output.components(separatedBy: "__RPC_BEGIN__").last?.components(separatedBy: "__RPC_END__").first ?? ""
        let errors = result.output.components(separatedBy: "__RPC_END__").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (CopilotOutput.rpcReply(in: body), errors)
    }

    /// An older chroot wrapper (or a Debian userland without CA certificates) is fixed in place, without reinstalling.
    private var wrapperChecked = false

    fileprivate func upgradeWrapperIfNeeded() async {
        if wrapperChecked { return }
        let check = await VMGuestSSH.shared.run(Self.prelude + """
        if [ -d /opt/cityiscoding-glibc ] && grep -q 'cityiscoding-copilot-glibc' /usr/local/bin/copilot 2>/dev/null; then
          if ! grep -q '\(Self.wrapperMarker)' /usr/local/bin/copilot || [ ! -s /opt/cityiscoding-glibc/etc/ssl/certs/ca-certificates.crt ]; then echo upgrade; fi
        fi
        """, timeout: 30)
        if check.code == 0 { wrapperChecked = true }
        guard check.output.contains("upgrade") else { return }
        installLog += "Cập nhật wrapper Copilot (thêm chứng chỉ CA cho Debian)…\n"
        let result = await VMGuestSSH.shared.run(Self.prelude + Self.wrapperInstall + "\necho wrapper-ok\n", timeout: 180)
        installLog += result.output.contains("wrapper-ok") ? "Đã cập nhật wrapper.\n" : String(result.output.suffix(300)) + "\n"
    }

    /// The official standalone binary from github/copilot-cli releases (what install.sh does), checked against the
    /// release's SHA256SUMS.txt. On Alpine (musl) the official `linuxmusl-arm64` build cannot run: its native addon
    /// `cli-native.node` loads Node-API through `dlopen(NULL)` and finds none of the symbols ("Node-API symbol …
    /// has not been loaded", then "cliUserArgs is not a function"), with Alpine's Node as well as with its own
    /// runtime. So on musl the official glibc build (`copilot-linux-arm64`) runs in a minimal Debian userland
    /// (Debian's official `bookworm-slim` rootfs from debuerreotype, checked against its OCI layer digest) under
    /// chroot; `/usr/local/bin/copilot` is a small wrapper that bind-mounts /root, /home, /workspace, /documents,
    /// /tmp, /dev and /proc so the CLI sees the same files, login and working directory.
    public func install() async {
        guard !isInstalling, await vmReady() else { return }
        isInstalling = true
        defer { isInstalling = false }
        installLog = "Đang cài GitHub Copilot CLI (bản chạy độc lập chính thức từ github/copilot-cli) trong máy ảo…\n"
        let result = await VMGuestSSH.shared.run(Self.prelude + Self.installScript, timeout: 45 * 60)
        installLog += ClaudeCodeSSHService.stripANSI(result.output)
        await refreshStatus()
    }

    nonisolated static let wrapperMarker = "cityiscoding-copilot-glibc v3"

    /// Writes the chroot wrapper and gives the Debian userland the VM's CA bundle (bookworm-slim has no
    /// ca-certificates; without it every HTTPS call failed with "native trust store read was incomplete and
    /// provided no usable roots"). Used by `install()` and to upgrade an older wrapper in place.
    nonisolated static let wrapperInstall = #"""
R=/opt/cityiscoding-glibc
[ -s /etc/ssl/certs/ca-certificates.crt ] || apk --wait 120 add --no-cache ca-certificates >/dev/null 2>&1
update-ca-certificates >/dev/null 2>&1
mkdir -p "$R/etc/ssl/certs"
cp -f /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/ca-certificates.crt" 2>/dev/null
cat > /usr/local/bin/copilot <<'EOF'
#!/bin/sh
# cityiscoding-copilot-glibc v3: the official glibc Copilot CLI in a minimal Debian userland (chroot), seeing the
# VM's /root, /home, /workspace, /documents and /tmp, with the VM's CA certificates.
R=/opt/cityiscoding-glibc
bind() {
  [ -e "$1" ] || return 0
  mkdir -p "$R$1"
  mountpoint -q "$R$1" 2>/dev/null && ls "$R$1" >/dev/null 2>&1 && return 0
  umount -l "$R$1" 2>/dev/null
  mount --bind "$1" "$R$1" 2>/dev/null
}
mountpoint -q "$R/proc" 2>/dev/null || { mkdir -p "$R/proc"; mount -t proc proc "$R/proc" 2>/dev/null; }
for p in /sys /dev /dev/pts /dev/shm /tmp /root /home /workspace /documents /var/cache /var/lib/cityiscoding-home; do bind "$p"; done
mkdir -p /var/lib/cityiscoding-home /var/cache/xdg
export HOME=/var/lib/cityiscoding-home TMPDIR=/tmp XDG_CACHE_HOME=/var/cache/xdg XDG_DATA_HOME=/var/cache/xdg XDG_STATE_HOME=/var/cache/xdg
cp -f /etc/resolv.conf "$R/etc/resolv.conf" 2>/dev/null
cp -f /etc/hosts "$R/etc/hosts" 2>/dev/null
mkdir -p "$R/etc/ssl/certs"
[ /etc/ssl/certs/ca-certificates.crt -nt "$R/etc/ssl/certs/ca-certificates.crt" ] && cp -f /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/ca-certificates.crt" 2>/dev/null
[ -x /usr/local/bin/xdg-open ] && { mkdir -p "$R/usr/local/bin"; cp -f /usr/local/bin/xdg-open "$R/usr/local/bin/xdg-open" 2>/dev/null; }
WD="$(pwd)"
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt SSL_CERT_DIR=/etc/ssl/certs NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt
[ -x "$R/usr/local/bin/xdg-open" ] && export BROWSER=/usr/local/bin/xdg-open
exec chroot "$R" /bin/sh -c 'cd "$1" 2>/dev/null || cd "${HOME:-/root}"; shift; exec /usr/local/bin/copilot "$@"' copilot "$WD" "$@"
EOF
chmod 755 /usr/local/bin/copilot
"""#

    nonisolated static let installScript = #"""
# apk may be busy (toolchain provisioning): wait for its lock instead of failing.
n=0
until apk --wait 300 add --no-cache curl tar util-linux-misc >/tmp/3012-apk.log 2>&1; do
  n=$((n+1)); [ $n -ge 3 ] && { tail -n 4 /tmp/3012-apk.log; break; }; sleep 10
done
case "$(uname -m)" in aarch64|arm64) ARCH=arm64; DEB=dist-arm64v8 ;; x86_64|amd64) ARCH=x64; DEB=dist-amd64 ;; *) echo "Kiến trúc không hỗ trợ: $(uname -m)"; exit 4 ;; esac
MUSL=0
if [ -f /etc/alpine-release ] || ldd --version 2>&1 | grep -qi musl; then MUSL=1; fi
NAME="copilot-linux-$ARCH.tar.gz"
BASE="https://github.com/github/copilot-cli/releases/latest/download"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
echo "Tải $NAME…"
curl -fL --retry 3 -s -o "$TMP/$NAME" "$BASE/$NAME" || { echo "Không tải được $BASE/$NAME"; exit 5; }
curl -fsL --retry 3 -o "$TMP/SHA256SUMS.txt" "$BASE/SHA256SUMS.txt" || { echo "Không tải được SHA256SUMS.txt"; exit 5; }
LINE=$(awk -v n="$NAME" '$2==n || $2=="*"n' "$TMP/SHA256SUMS.txt" | head -n 1)
[ -n "$LINE" ] || { echo "SHA256SUMS.txt không có $NAME"; exit 6; }
(cd "$TMP" && echo "$LINE" | sed 's/ \*/  /' | sha256sum -c -) >/dev/null 2>&1 || { echo "Sai SHA256 của $NAME, huỷ cài."; exit 6; }
echo "SHA256 khớp."
tar -tzf "$TMP/$NAME" >/dev/null 2>&1 || { echo "Tệp tải về hỏng."; exit 7; }

# Remove earlier installs (npm package, musl binary, their auto-updated packages).
npm uninstall -g @github/copilot >/dev/null 2>&1
rm -f /usr/local/bin/copilot
rm -rf "$HOME/.cache/copilot/pkg" "${XDG_CACHE_HOME:-/nonexistent}/copilot/pkg" /var/cache/xdg/copilot/pkg

if [ "$MUSL" = 0 ]; then
  mkdir -p /usr/local/bin
  tar -xz -C /usr/local/bin -f "$TMP/$NAME" && chmod +x /usr/local/bin/copilot
else
  R=/opt/cityiscoding-glibc
  echo "Alpine dùng musl: bản Copilot musl chính thức bị lỗi Node-API, nên dùng bản glibc chính thức trong Debian tối giản."
\#(GlibcChroot.ensureScript)
  mkdir -p "$R/usr/local/bin"
  rm -f "$R/usr/local/bin/copilot"
  tar -xz -C "$R/usr/local/bin" -f "$TMP/$NAME" && chmod +x "$R/usr/local/bin/copilot"
\#(wrapperInstall)
fi
T=""; command -v timeout >/dev/null 2>&1 && T="timeout 120"
$T /usr/local/bin/copilot --version 2>&1 | head -n 3
# A command that loads the native addon (the musl build failed here).
$T /usr/local/bin/copilot help config >/dev/null 2>"$TMP/help.err" && echo "Copilot CLI chạy được (đã nạp module native)." || { echo "copilot help lỗi:"; tail -n 6 "$TMP/help.err"; }
"""#

    // MARK: - Sign-in (the CLI's own device flow)

    public func beginLogin() async {
        guard !loggingIn else { return }
        // Set first: preparing the VM and the CLI takes a while, and the button must react at once.
        loggingIn = true
        loginURL = nil
        loginCode = ""
        loginMessage = "Đang chuẩn bị Copilot CLI trong máy ảo…"
        guard await vmReady() else {
            loginMessage = "Máy ảo terminal chưa sẵn sàng: mở tab Terminal, đợi máy ảo khởi động rồi thử lại."
            loggingIn = false
            return
        }
        if case .notInstalled = status { await install() }
        if case .installed = status {} else { await refreshStatus(loadModels: false) }
        guard loggingIn else { return } // cancelled meanwhile
        guard case .installed = status else {
            loginMessage = "Chưa cài được Copilot CLI: mở Cấu hình AI › GitHub Copilot để xem nhật ký cài đặt."
            loggingIn = false
            return
        }
        loginMessage = "Đang xin mã đăng nhập từ GitHub…"
        // A leftover sign-in is stopped by its own script: inside the launch script the pattern would match itself.
        await stopLoginProcess()
        // `script` gives the CLI a terminal; the FIFO is how the app answers its questions.
        let script = Self.prelude + CopilotOutput.allowPlaintextStoreScript + "\n" + """
        : > "$D/login.out"; : > "$D/login.done"
        rm -f /tmp/3012-copilot-login.fifo; mkfifo /tmp/3012-copilot-login.fifo
        S=""; command -v setsid >/dev/null 2>&1 && S=setsid
        nohup $S sh -c 'F=/tmp/3012-copilot-login.fifo; O="$HOME/.3012-copilot/login.out"; sleep 900 > $F & HOLD=$!; script -qefc "copilot login --device-code" /dev/null < $F >> "$O" 2>&1; RC=$?; if grep -qi "unknown option" "$O"; then : > "$O"; script -qefc "copilot login" /dev/null < $F >> "$O" 2>&1; RC=$?; fi; chmod 600 "${COPILOT_HOME:-$HOME/.copilot}/config.json" 2>/dev/null; echo "exit:$RC" > "$HOME/.3012-copilot/login.done"; kill $HOLD 2>/dev/null' </dev/null >/dev/null 2>&1 &
        echo started
        """
        let started = await VMGuestSSH.shared.run(script, timeout: 30)
        guard started.output.contains("started") else {
            loginMessage = "Không khởi động được copilot login: " + String(started.output.prefix(200))
            loggingIn = false
            return
        }
        loginTask?.cancel()
        loginTask = Task { await self.pollLogin() }
    }

    private func answerLoginPrompt(_ text: String) async {
        _ = await VMGuestSSH.shared.run(Self.prelude + "if [ -p /tmp/3012-copilot-login.fifo ]; then printf '\(text)\\n' > /tmp/3012-copilot-login.fifo; fi", timeout: 15)
    }

    /// Follows `copilot login` until the CLI itself exits. It is never killed on the first success line: the token
    /// is stored after that.
    private func pollLogin() async {
        var rounds = 0
        var sshFailures = 0
        var consented = false
        var pressedEnter = false
        var acceptedAt: Date?
        while !Task.isCancelled, rounds < 400 {
            rounds += 1
            let result = await VMGuestSSH.shared.run(Self.prelude + "tail -c 6000 \"$D/login.out\"; printf '\\n__DONE__:%s' \"$(cat \"$D/login.done\" 2>/dev/null)\"", timeout: 30)
            let raw = ClaudeCodeSSHService.stripANSI(result.output)
            // A dropped SSH channel is not the end of `copilot login` (it keeps running detached in the VM).
            guard raw.contains("__DONE__:") else {
                sshFailures += 1
                if sshFailures >= 20 {
                    loginMessage = "Mất kết nối tới máy ảo khi chờ đăng nhập: " + String(raw.prefix(200))
                    loggingIn = false
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            sshFailures = 0
            let text = raw.components(separatedBy: "__DONE__:").first ?? ""
            let done = raw.components(separatedBy: "__DONE__:").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if loginCode.isEmpty, let code = CopilotOutput.deviceCode(in: text) {
                loginCode = code
                UIPasteboard.general.string = code
                loginMessage = "Mã đã được sao chép: dán vào trang GitHub, bấm Authorize rồi quay lại app."
            }
            if loginURL == nil, let url = CopilotOutput.deviceURL(in: text) {
                loginURL = url
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            if !consented, CopilotOutput.asksPlaintextStorage(text) {
                consented = true
                await answerLoginPrompt("y")
            } else if !pressedEnter, CopilotOutput.asksForEnter(text) {
                pressedEnter = true
                await answerLoginPrompt("")
            }
            if !done.isEmpty {
                await finishLogin(output: text, exit: done)
                return
            }
            if CopilotOutput.loginLooksSucceeded(text) {
                if let accepted = acceptedAt {
                    if Date().timeIntervalSince(accepted) > 60 {
                        await stopLoginProcess()
                        await finishLogin(output: text, exit: "")
                        return
                    }
                } else {
                    acceptedAt = Date()
                    loginMessage = "GitHub đã chấp nhận mã — đang lưu đăng nhập…"
                }
            }
            if rounds == 12, loginURL == nil {
                loginMessage = "Chưa thấy mã thiết bị từ Copilot CLI. CLI báo: " + String(text.suffix(300))
            }
            // Poll faster right after the user comes back from GitHub's page.
            loginWake = false
            for _ in 0..<5 {
                if loginWake || Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        if !Task.isCancelled { loginMessage = "Hết thời gian chờ đăng nhập. Hãy thử lại." }
        loggingIn = false
    }

    /// Success is only what the CLI confirms afterwards, not what its login command printed.
    private func finishLogin(output: String, exit: String) async {
        loginMessage = "Đang xác minh đăng nhập với Copilot CLI…"
        let verified = await probeSignedIn()
        let ok = verified ?? (exit == "exit:0" || CopilotOutput.loginLooksSucceeded(output))
        signedInByCLI = ok
        loggingIn = false
        guard ok else {
            let tail = output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(400)
            loginMessage = "Copilot CLI chưa lưu được đăng nhập. CLI báo: " + (tail.isEmpty ? "(không có gì)" : String(tail))
            return
        }
        probedThisLaunch = true
        loginSucceededCount += 1
        AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
        loginMessage = "Đã đăng nhập GitHub Copilot."
        if await fetchServerModels() { loginMessage = "Đã đăng nhập GitHub Copilot. " + modelsMessage }
    }

    public func cancelLogin() {
        loginTask?.cancel()
        loggingIn = false
        loginMessage = ""
        Task { await stopLoginProcess() }
    }

    private func stopLoginProcess() async {
        _ = await VMGuestSSH.shared.run("pkill -f '[c]opilot login' 2>/dev/null; true", timeout: 20)
    }

    /// Asks the CLI whether its own sign-in works (`auth.getStatus`). Only that answer can say no. If the server does
    /// not answer, a token found in its config file means yes (presence only: the value never leaves the VM);
    /// otherwise nil = unknown, and the CLI's own run decides.
    func probeSignedIn() async -> Bool? {
        // Do not queue behind a model list that takes minutes.
        if rpcInFlight { return nil }
        let answer = await rpc("auth.getStatus", export: "", wait: 25)
        if let authenticated = answer.reply?.result?["isAuthenticated"] as? Bool {
            let login = answer.reply?.result?["login"] as? String ?? ""
            AgentAccountService.shared.note(.copilot, info: authenticated ? (login.isEmpty ? "đã đăng nhập" : "@" + login) : "chưa đăng nhập")
            return authenticated
        }
        let result = await VMGuestSSH.shared.run(Self.prelude + """
        grep -qE '(gho|ghu|github_pat)_[A-Za-z0-9_]{16,}' "${COPILOT_HOME:-$HOME/.copilot}/config.json" 2>/dev/null && echo CREDS_YES
        true
        """, timeout: 30)
        return result.output.contains("CREDS_YES") ? true : nil
    }

    // MARK: - Agent

    /// Writes the account token for the CLI (0600, inside the user's own VM) when it is a supported kind.
    private func tokenExport() async -> String {
        guard useAccountToken, accountTokenKind != nil else {
            _ = await VMGuestSSH.shared.run(Self.prelude + "rm -f \"$D/token\"", timeout: 20)
            return ""
        }
        let b64 = Data(GitHubAccountService.shared.activeToken.utf8).base64EncodedString()
        _ = await VMGuestSSH.shared.run(Self.prelude + "umask 077; printf %s '\(b64)' | base64 -d > \"$D/token\"", timeout: 20)
        return "[ -s \"$D/token\" ] && export COPILOT_GITHUB_TOKEN=\"$(cat \"$D/token\")\" GH_TOKEN=\"$(cat \"$D/token\")\"\n"
    }

    /// The error of a run that failed because the CLI has no sign-in (the chat offers to sign in right there).
    nonisolated public static let signInErrorCode = 401

    private static func error(_ code: Int, _ message: String) -> NSError {
        NSError(domain: "Copilot", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// `copilot -p` in the open project folder: the CLI reads, edits and runs with its own tools, its answer streams
    /// into the chat and every file it changed becomes a diff card. `/plan` runs it without tool permissions.
    public static func streamAgent(system: String, history: [AIChatTurn], model: String,
                                   emit: @escaping (String) -> Void) async throws {
        let service = CopilotCLIService.shared
        guard await service.vmReady() else { throw error(1, "Máy ảo terminal chưa sẵn sàng.") }
        var checked = false
        if case .installed = service.status {
            await service.upgradeWrapperIfNeeded()
        } else {
            await service.refreshStatus(loadModels: false)
            checked = true
        }
        guard case .installed = service.status else {
            throw error(2, "Chưa cài GitHub Copilot CLI. Mở Cấu hình AI › GitHub Copilot để cài và đăng nhập.")
        }
        let usesToken = service.useAccountToken && service.accountTokenKind != nil
        if !service.signedInByCLI, !usesToken {
            // The user may have signed in from the terminal since the last check. Only an explicit "no" stops the
            // message here; when the CLI cannot be asked, running it tells (its authentication error is caught below).
            var verdict = service.lastProbe
            if !checked { verdict = await service.probeSignedIn() }
            if verdict == false { throw error(signInErrorCode, "GitHub Copilot chưa đăng nhập.") }
            if verdict == true { service.signedInByCLI = true }
        }
        // A model the server never listed (old seeded IDs) falls back to the account default.
        var chosen = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !service.models.isEmpty, !service.models.contains(chosen) { chosen = "default" }
        let modelArg = chosen.isEmpty || chosen == "default" ? "" : " --model " + SSHWorkspaceService.shellQuote(chosen)

        let bridge = CursorCLIService.workspaceBridge
        let project = bridge?.guestDirectory().flatMap { $0.isEmpty ? nil : $0 }
        let planMode = AIAgentService.current?.planMode ?? false
        let hostRoot = project == nil ? nil : bridge?.hostRoot()
        var instructions = system
        if let project, !planMode {
            instructions = CursorCLIService.agentModePrompt(system: system, directory: project, agent: "GitHub Copilot")
        }
        var transcript: [String] = []
        if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcript.append(instructions) }
        for turn in history { transcript.append((turn.role == .user ? "User: " : "Assistant: ") + turn.text) }
        let b64 = Data(String(transcript.joined(separator: "\n\n").suffix(180_000)).utf8).base64EncodedString()
        let export = await service.tokenExport()
        let id = "q" + String(UUID().uuidString.prefix(8)).lowercased()
        let directory = project.map { SSHWorkspaceService.shellQuote($0) } ?? "\"$HOME\""
        // Non-interactive: allow tools, paths and URLs, since nobody can answer an approval prompt here.
        let allow = planMode ? "" : " --allow-all"
        let probe = AIStreamProbe.current
        // No stdin: a command Copilot tries that waits for input must end instead of freezing the run.
        let script = prelude + export + """
        exec </dev/null
        printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
        cd \(directory) 2>/dev/null || cd "$HOME"
        run() { NO_COLOR=1 copilot -p "$(cat "$D/\(id).prompt")"\(modelArg)\(allow) "$@" 2>"$D/\(id).err"; }
        # The newest raw event stream is kept in the VM: it shows what this CLI version really sends.
        ( run --output-format json; echo $? > "$D/\(id).rc" ) | tee "$D/last-run.jsonl"
        RC=$(cat "$D/\(id).rc" 2>/dev/null || echo 1); rm -f "$D/\(id).rc"
        # An older CLI says at once that it does not know the flag: fall back to the plain answer.
        if [ $RC != 0 ] && grep -qi 'unknown option\\|invalid.*output-format' "$D/\(id).err"; then run -s; RC=$?; fi
        # Errors only matter when the run failed; warnings of a good run stay out of the answer.
        [ $RC != 0 ] && cat "$D/\(id).err"
        rm -f "$D/\(id).prompt" "$D/\(id).err"; exit $RC
        """

        bridge?.saveEditors()
        let before: (files: [String: String], truncated: Bool) = await snapshot(hostRoot)

        final class RunState {
            var buffer: [UInt8] = []
            var all = ""
            var held = ""
            var emitted = false
            var process: AlpineProcess?
            var reader = CopilotOutput.EventReader()
            var errors = ""
            var toolLines: [String: String] = [:]
            var toolCount = 0
        }
        let state = RunState()
        func handle(_ line: String) {
            let clean = ClaudeCodeSSHService.stripANSI(line)
            if let events = state.reader.read(clean) {
                for event in events {
                    switch event {
                    case .text(let text):
                        emit(text)
                        state.emitted = true
                    case .reasoning(let text):
                        probe?.addReasoning(text)
                    case .model(let name):
                        probe?.noteModel(name)
                    case .toolStart(let callID, let name, let detail, let writes):
                        state.toolCount += 1
                        let lineID = "\(id)-\(state.toolCount)"
                        state.toolLines[callID] = lineID
                        CursorCLIService.activitySink?("\(name) \(detail)", false)
                        emit("\n\n" + (writes ? "✏️" : "🔧") + " `\(name)\(detail.isEmpty ? "" : " " + detail)`"
                            + AgentTimeline.toolTag(lineID) + "\n\n")
                        state.emitted = true
                    case .toolEnd(let callID, let failed, let output):
                        CursorCLIService.activitySink?("", true)
                        if let lineID = state.toolLines[callID] {
                            CursorCLIService.resultSink?(lineID, AgentToolResult(failed: failed, output: output))
                        }
                    case .error(let message):
                        state.errors += message + "\n"
                    case .finished:
                        break
                    }
                }
                return
            }
            state.all += clean + "\n"
            // An error is not part of the answer: hold it back and report it as one when the CLI exits.
            if !state.emitted, state.held.isEmpty, clean.trimmingCharacters(in: .whitespaces).isEmpty { return }
            if !state.emitted, !state.held.isEmpty || clean.lowercased().hasPrefix("error:") {
                state.held += clean + "\n"
                return
            }
            emit((state.emitted ? "\n" : "") + clean)
            state.emitted = true
        }

        let transportCode: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
                let process = VMGuestSSH.shared.startProcess(program: "/bin/sh", arguments: ["-c", script],
                                                             environment: ["TERM": "dumb", "NO_COLOR": "1"], cwd: project ?? "/root")
                state.process = process
                var resumed = false
                let liveness = VMGuestSSH.shared.watchLiveness(process)
                let watchdog = DispatchWorkItem { [weak process] in process?.signal(15) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 45 * 60, execute: watchdog)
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
        // Whatever happened (finished, failed, stopped), changes already on disk are shown.
        if let hostRoot {
            bridge?.reloadFromDisk()
            let after = await snapshot(hostRoot)
            let changes = await Task.detached(priority: .userInitiated) {
                changedTexts(before: before, after: after, root: hostRoot)
            }.value
            for change in changes { CursorCLIService.editSink?(change.0, change.1, change.2) }
        }
        try Task.checkCancellation()

        var output = cleanOutput(state.all + state.errors)
        // The CLI said the turn succeeded and the answer arrived: a non-zero status from the transport (the SSH
        // channel closing without its exit status, the CLI failing while it shuts down) does not undo that.
        var code = transportCode
        if code != 0, state.reader.reportedExitCode == 0, state.reader.sawText || state.toolCount > 0 { code = 0 }
        // An auth failure printed as plain text with status 0 is still not an answer.
        if !state.reader.sawText, state.toolCount == 0, CopilotOutput.isAuthFailure(output) {
            service.signedInByCLI = false
            throw error(signInErrorCode, "GitHub Copilot chưa đăng nhập.\n\n" + String(output.suffix(600)))
        }
        // Events were read but none held the answer: show what arrived rather than nothing.
        if code == 0, state.reader.sawEvent, !state.reader.sawText, state.toolCount == 0, output.isEmpty {
            output = "(Copilot CLI không trả về nội dung đọc được. Cập nhật Copilot CLI trong Cấu hình AI rồi thử lại.)"
        }
        guard code == 0 else {
            let lower = output.lowercased()
            var hint = ""
            if lower.contains("model") && (lower.contains("not available") || lower.contains("not supported") || lower.contains("invalid")) {
                hint = "\n\nTài khoản Copilot của bạn không dùng được model `\(chosen)`. Đã làm mới danh sách model từ GitHub: chọn model khác (hoặc “default”)."
                Task { @MainActor in await CopilotCLIService.shared.fetchServerModels() }
            }
            throw error(Int(code), (output.isEmpty ? "Copilot CLI thoát với mã \(code)." : String(output.suffix(900))) + hint)
        }
        // A run that worked is the best proof of the sign-in.
        if !usesToken { service.signedInByCLI = true }
        service.loadModelsInBackground()
        if state.reader.sawEvent {
            if !state.reader.sawText, !output.isEmpty { emit("\n\n" + output) }
        } else if !state.held.isEmpty {
            emit(cleanOutput(state.held))
        }
    }

    static func snapshot(_ root: URL?) async -> (files: [String: String], truncated: Bool) {
        guard let root else { return ([:], true) }
        return await Task.detached(priority: .userInitiated) {
            WorkspaceManager.diskTextSnapshot(root: root, limitFiles: 3000, limitBytes: 24 * 1024 * 1024)
        }.value
    }

    nonisolated static func changedTexts(before: (files: [String: String], truncated: Bool),
                                                 after: (files: [String: String], truncated: Bool),
                                                 root: URL) -> [(String, String?, String)] {
        var touched = Set(before.files.keys)
        if !before.truncated && !after.truncated { touched.formUnion(after.files.keys) }
        return touched.sorted().compactMap { rel in
            let url = root.appendingPathComponent(rel)
            let old = before.files[rel]
            let now = after.files[rel] ?? (try? String(contentsOf: url, encoding: .utf8))
            if now == nil, old == nil { return nil }
            // Still there but unreadable (binary, or past the scan limit): not a deletion.
            if now == nil, after.truncated || FileManager.default.fileExists(atPath: url.path) { return nil }
            return now != old ? (rel, old, now ?? "") : nil
        }
    }

    /// Drops the usage summary the CLI prints after the answer.
    nonisolated static func cleanOutput(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n")
        if let start = lines.firstIndex(where: { line in
            let t = line.trimmingCharacters(in: .whitespaces).lowercased()
            return t.hasPrefix("total usage est") || t.hasPrefix("total duration") || t.hasPrefix("usage by model")
                || t.hasPrefix("ai credits")
        }) {
            // The usage block starts one line earlier with "Changes  +N -M" (newer CLIs).
            var cut = start
            if cut > 0 {
                let prev = lines[cut - 1].trimmingCharacters(in: .whitespaces).lowercased()
                if prev.hasPrefix("changes") && prev.contains("+") { cut -= 1 }
            }
            lines.removeSubrange(cut...)
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Called after a GitHub sign-in in the app: the agent appears at once (model "default"), then the server list.
    public func githubAccountSignedIn() {
        AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
        Task { if VMGuestSSH.shared.isConnected, models.isEmpty { await fetchServerModels() } }
        Task { if VMGuestSSH.shared.isConnected { await refreshStatus() } }
    }
}
