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
    /// Set after the CLI's own sign-in finished (the app does not read the CLI's credentials).
    @Published public private(set) var signedInByCLI: Bool = UserDefaults.standard.bool(forKey: "3012.copilot.cliSignedIn") {
        didSet { UserDefaults.standard.set(signedInByCLI, forKey: "3012.copilot.cliSignedIn") }
    }

    private var loginTask: Task<Void, Never>?
    private static let modelsKey = "3012.copilot.serverModels"
    private static let modelNamesKey = "3012.copilot.serverModelNames"
    /// Display names of the server's models (id → name).
    @Published public private(set) var modelNames: [String: String] = [:]
    @Published public private(set) var modelsMessage = ""
    @Published public private(set) var fetchingModels = false
    private var loginWake = false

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
    nonisolated static let prelude = """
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
        if !signedInByCLI, await probeSignedIn() { signedInByCLI = true }
        if models.isEmpty, signedInByCLI || (useAccountToken && accountTokenKind != nil) {
            await fetchServerModels()
        }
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
        let request = #"{"jsonrpc":"2.0","id":1,"method":"models.list","params":{}}"#
        let script = Self.prelude + export + """
        OUT="$D/models.out"; : > "$OUT"
        REQ='\(request)'
        LEN=$(printf %s "$REQ" | wc -c | tr -d ' ')
        ( { printf 'Content-Length: %s\\r\\n\\r\\n%s' "$LEN" "$REQ"; sleep 170; } | copilot --headless --stdio >> "$OUT" 2>"$D/models.err" ) </dev/null >/dev/null 2>&1 &
        P=$!
        i=0
        while [ $i -lt 170 ]; do
          grep -q '"id":1' "$OUT" 2>/dev/null && grep -q '"models"\\|"error"' "$OUT" 2>/dev/null && break
          kill -0 $P 2>/dev/null || break
          sleep 1; i=$((i+1))
        done
        sleep 1
        pkill -f 'copilot --headless --stdio' 2>/dev/null; kill $P 2>/dev/null; pkill -f 'sleep 170' 2>/dev/null
        echo "__MODELS_BEGIN__"; cat "$OUT"; echo; echo "__MODELS_END__"
        tail -c 600 "$D/models.err" 2>/dev/null
        """
        let result = await VMGuestSSH.shared.run(script, timeout: 240)
        let body = result.output.components(separatedBy: "__MODELS_BEGIN__").last?.components(separatedBy: "__MODELS_END__").first ?? ""
        guard let list = Self.parseModelsList(body) else {
            let err = result.output.components(separatedBy: "__MODELS_END__").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            modelsMessage = "GitHub chưa trả danh sách model" + (err.isEmpty ? "." : ": " + String(err.suffix(300)))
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

    struct ServerModel { let id: String; let name: String }

    /// The `models.list` result in the server's output (Content-Length framed JSON-RPC, or one JSON per line).
    /// Models whose policy is not enabled for the account are left out. nil when no result was found.
    nonisolated static func parseModelsList(_ output: String) -> [ServerModel]? {
        var bodies: [String] = []
        let parts = output.components(separatedBy: "Content-Length:")
        if parts.count > 1 {
            for part in parts.dropFirst() {
                if let start = part.firstIndex(of: "{") { bodies.append(String(part[start...])) }
            }
        } else {
            bodies = output.components(separatedBy: "\n").filter { $0.contains("\"jsonrpc\"") }
        }
        for raw in bodies {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // A body ends where its JSON ends; cut at the last brace if more text follows.
            let candidates = [text, text.lastIndex(of: "}").map { String(text[...$0]) } ?? text]
            for candidate in candidates {
                guard let data = candidate.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (json["id"] as? Int) == 1 else { continue }
                guard let result = json["result"] as? [String: Any], let models = result["models"] as? [[String: Any]] else { return nil }
                return models.compactMap { model in
                    guard let id = model["id"] as? String, !id.isEmpty else { return nil }
                    if let policy = model["policy"] as? [String: Any], let state = policy["state"] as? String,
                       state.lowercased() != "enabled" { return nil }
                    return ServerModel(id: id, name: (model["name"] as? String) ?? id)
                }
            }
        }
        return nil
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
        guard !loggingIn, await vmReady() else { return }
        if case .notInstalled = status { await install() }
        loggingIn = true
        loginURL = nil
        loginCode = ""
        loginMessage = ""
        let script = Self.prelude + """
        : > "$D/login.out"; : > "$D/login.done"
        rm -f /tmp/3012-copilot-login.fifo; mkfifo /tmp/3012-copilot-login.fifo
        S=""; command -v setsid >/dev/null 2>&1 && S=setsid
        nohup $S sh -c 'sleep 900 > /tmp/3012-copilot-login.fifo & HOLD=$!; script -qfc "copilot login" /dev/null < /tmp/3012-copilot-login.fifo >> "$HOME/.3012-copilot/login.out" 2>&1; echo "exit:$?" > "$HOME/.3012-copilot/login.done"; kill $HOLD 2>/dev/null' </dev/null >/dev/null 2>&1 &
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

    private func pollLogin() async {
        var rounds = 0
        var sshFailures = 0
        while !Task.isCancelled, rounds < 400 {
            rounds += 1
            let result = await VMGuestSSH.shared.run(Self.prelude + "tail -c 6000 \"$D/login.out\"; printf '\\n__DONE__:%s' \"$(cat \"$D/login.done\" 2>/dev/null)\"", timeout: 30)
            let text = ClaudeCodeSSHService.stripANSI(result.output)
            // A dropped SSH channel is not the end of `copilot login` (it keeps running detached in the VM).
            guard text.contains("__DONE__:") else {
                sshFailures += 1
                if sshFailures >= 20 {
                    loginMessage = "Mất kết nối tới máy ảo khi chờ đăng nhập: " + String(text.prefix(200))
                    loggingIn = false
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            sshFailures = 0
            if loginURL == nil, let url = Self.findDeviceURL(in: text) {
                loginURL = url
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            if loginCode.isEmpty, let code = Self.findDeviceCode(in: text) {
                loginCode = code
                UIPasteboard.general.string = code
            }
            if loginWake {
                loginWake = false
                _ = await VMGuestSSH.shared.run(Self.prelude + """
                if [ -p /tmp/3012-copilot-login.fifo ]; then printf '\n' > /tmp/3012-copilot-login.fifo; fi
                true
                """, timeout: 15)
                if await probeSignedIn() {
                    signedInByCLI = true
                    loggingIn = false
                    loginMessage = "Đã đăng nhập GitHub Copilot. Đang lấy danh sách model từ GitHub…"
                    await fetchServerModels()
                    loginMessage = "Đã đăng nhập GitHub Copilot. " + modelsMessage
                    _ = await VMGuestSSH.shared.run("pkill -f 'copilot login' 2>/dev/null; true", timeout: 20)
                    return
                }
            }
            var done = text.components(separatedBy: "__DONE__:").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // The CLI prints this as soon as GitHub accepted the code; do not wait for the process to wind down.
            if done.isEmpty, Self.loginLooksSucceeded(text) {
                done = "exit:0"
                _ = await VMGuestSSH.shared.run("sleep 2; pkill -f 'copilot login' 2>/dev/null; true", timeout: 20)
            }
            if !done.isEmpty {
                let ok = done == "exit:0" || Self.loginLooksSucceeded(text)
                if ok { signedInByCLI = true }
                loginMessage = ok ? "Đã đăng nhập GitHub Copilot." : "copilot login kết thúc: " + String(text.components(separatedBy: "__DONE__:").first?.suffix(300) ?? "")
                loggingIn = false
                if ok {
                    AIAgentService.current?.upsertCopilotProfile(models: suggestedModels)
                    loginMessage = "Đã đăng nhập GitHub Copilot. Đang lấy danh sách model từ GitHub…"
                    await fetchServerModels()
                    loginMessage = "Đã đăng nhập GitHub Copilot. " + modelsMessage
                }
                return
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
        loggingIn = false
    }

    public func cancelLogin() {
        loginTask?.cancel()
        loggingIn = false
        Task { _ = await VMGuestSSH.shared.run("pkill -f 'copilot login' 2>/dev/null; true", timeout: 20) }
    }

    nonisolated static func findDeviceURL(in text: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"https://github\.com/login/device[^\s"'<>]*"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return URL(string: ns.substring(with: match.range))
    }

    nonisolated static func findDeviceCode(in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Z0-9]{4}-[A-Z0-9]{4})\b"#) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    nonisolated static func loginLooksSucceeded(_ text: String) -> Bool {
        let t = text.lowercased()
        for needle in ["signed in successfully", "successfully authenticated", "logged in as", "already logged in", "you're all set", "you are all set", "authentication complete"] {
            if t.contains(needle) { return true }
        }
        return false
    }

    /// Files the official CLI writes after device login (on the VM disk, not the 9p /root share).
    func probeSignedIn() async -> Bool {
        let result = await VMGuestSSH.shared.run(Self.prelude + """
        for f in "$HOME/.copilot/config.json" "$HOME/.config/github-copilot/apps.json" "$HOME/.config/github-copilot/hosts.yml" "$HOME/.local/share/copilot"; do
          [ -e "$f" ] && echo HAS_CREDS && break
        done
        T=""; command -v timeout >/dev/null 2>&1 && T="timeout 25"
        $T copilot --help 2>/dev/null | head -n 1 >/dev/null
        true
        """, timeout: 40)
        return result.output.contains("HAS_CREDS") || Self.loginLooksSucceeded(result.output)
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

    /// One answer from `copilot -p` (no tool permissions: the reply comes back as text, file edits as the app's
    /// `<file_edit>` blocks, reviewed in the chat like every other model).
    public static func answerForAgent(system: String, history: [AIChatTurn], model: String) async throws -> String {
        let service = CopilotCLIService.shared
        guard await service.vmReady() else {
            throw NSError(domain: "Copilot", code: 1, userInfo: [NSLocalizedDescriptionKey: "Máy ảo terminal chưa sẵn sàng."])
        }
        if case .installed = service.status { await service.upgradeWrapperIfNeeded() } else { await service.refreshStatus() }
        // A model the server never listed (old seeded IDs) falls back to the account default.
        var model = model
        if model != "default", !service.models.isEmpty, !service.models.contains(model) { model = "default" }
        if case .installed = service.status {} else { await service.refreshStatus() }
        guard case .installed = service.status else {
            throw NSError(domain: "Copilot", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chưa cài GitHub Copilot CLI. Mở Cấu hình AI › GitHub Copilot để cài và đăng nhập."])
        }
        // The app's GitHub login is a valid OAuth/PAT credential. Refresh the real CLI probe before asking the
        // user to run `/login`; the persisted UI flag alone can be stale after a VM reinstall.
        if !service.signedInByCLI, service.useAccountToken, service.accountTokenKind != nil {
            service.signedInByCLI = true
        }
        // Pass the same supported token to the chroot wrapper and its shared HOME on every invocation. The CLI's
        // device-login files live on the VM disk, while a GitHub login in the app lives in Keychain; both paths are
        // intentionally supported and never expose the token in chat output.
        var transcript: [String] = []
        if !system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { transcript.append(system) }
        for turn in history {
            transcript.append((turn.role == .user ? "User: " : "Assistant: ") + turn.text)
        }
        let prompt = String(transcript.joined(separator: "\n\n").suffix(180_000))
        let b64 = Data(prompt.utf8).base64EncodedString()
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelArg = trimmed.isEmpty || trimmed == "default" ? "" : " --model " + SSHWorkspaceService.shellQuote(trimmed)
        let export = await service.tokenExport()
        let id = "q" + String(UUID().uuidString.prefix(8)).lowercased()
        // This is an explicit non-interactive agent request: allow tools, paths and URLs so the CLI never waits
        // for an approval prompt that the detached VM channel cannot answer.
        let allowAll = " --allow-all"
        let script = prelude + export + """
        printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
        cd "$HOME"
        copilot -p "$(cat "$D/\(id).prompt")"\(modelArg)\(allowAll) --no-color 2>&1
        RC=$?; rm -f "$D/\(id).prompt"; exit $RC
        """
        let result = await VMGuestSSH.shared.run(script, timeout: 30 * 60)
        let text = cleanOutput(ClaudeCodeSSHService.stripANSI(result.output))
        guard result.code == 0 else {
            let lower = text.lowercased()
            var hint = ""
            if lower.contains("unknown option") && lower.contains("no-color") {
                // Older CLI without --no-color: retry plain.
                let retry = await VMGuestSSH.shared.run(prelude + export + """
                printf %s '\(b64)' | base64 -d > "$D/\(id).prompt"
                cd "$HOME"
                copilot -p "$(cat "$D/\(id).prompt")"\(modelArg) --allow-all 2>&1
                RC=$?; rm -f "$D/\(id).prompt"; exit $RC
                """, timeout: 30 * 60)
                if retry.code == 0 { return cleanOutput(ClaudeCodeSSHService.stripANSI(retry.output)) }
            }
            if lower.contains("login") || lower.contains("authenticat") || lower.contains("unauthorized") {
                hint = "\n\nCopilot CLI chưa đăng nhập: mở Cấu hình AI › GitHub Copilot › Đăng nhập (hoặc dùng fine-grained PAT có quyền Copilot Requests)."
            } else if lower.contains("model") && (lower.contains("not available") || lower.contains("not supported") || lower.contains("invalid")) {
                hint = "\n\nTài khoản Copilot của bạn không dùng được model `\(trimmed)`. Đã làm mới danh sách model từ GitHub: chọn model khác (hoặc “default”)."
                Task { @MainActor in await CopilotCLIService.shared.fetchServerModels() }
            }
            throw NSError(domain: "Copilot", code: Int(result.code), userInfo: [NSLocalizedDescriptionKey: String(text.suffix(900)) + hint])
        }
        return text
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
