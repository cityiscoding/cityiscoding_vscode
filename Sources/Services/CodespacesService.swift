import Foundation

/// GitHub Codespaces through GitHub's REST API with the signed-in account; the terminal is the official `gh` CLI
/// (`gh codespace ssh`) in the VM.
@MainActor
public final class CodespacesService: ObservableObject {
    public static let shared = CodespacesService()

    @Published public private(set) var codespaces: [GitHubCodespace] = []
    @Published public private(set) var busy = ""
    @Published public var message = ""

    private init() {}

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) async -> (status: Int, data: Data) {
        let token = GitHubAccountService.shared.activeToken
        guard !token.isEmpty, let url = URL(string: "https://api.github.com" + path) else { return (0, Data()) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 60
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Cityiscoding", forHTTPHeaderField: "User-Agent")
        if let body { request.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return (-1, Data()) }
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    private func explain(_ status: Int, _ data: Data) -> String {
        let detail = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String ?? ""
        switch status {
        case 0: return "Chưa đăng nhập GitHub: đăng nhập trong tab Git trước."
        case -1: return "Không kết nối được GitHub."
        case 401, 403, 404:
            return "GitHub từ chối (\(status)): token cần quyền “codespace” (token cổ điển: tích codespace; hoặc đăng nhập lại), và tài khoản còn hạn mức Codespaces. \(detail)"
        case 402: return "Tài khoản đã hết hạn mức Codespaces hoặc cần phương thức thanh toán. \(detail)"
        default: return "GitHub trả lỗi \(status). \(detail)"
        }
    }

    private func perform(_ title: String, _ work: () async -> Void) async {
        guard busy.isEmpty else { return }
        busy = title
        defer { busy = "" }
        await work()
    }

    public func refresh() async {
        await perform("Đang tải danh sách…") {
            let result = await request("GET", "/user/codespaces?per_page=50")
            if result.status == 200 {
                codespaces = GitHubCodespace.list(from: result.data)
                message = codespaces.isEmpty ? "Chưa có codespace nào." : ""
            } else {
                message = explain(result.status, result.data)
            }
        }
    }

    /// A machine type the repository can use (`GET /repos/{owner}/{repo}/codespaces/machines`).
    public struct Machine: Identifiable, Equatable {
        public var id: String { name }
        public var name: String
        public var label: String
    }

    @Published public private(set) var machines: [Machine] = []
    @Published public private(set) var machinesFor = ""

    /// Loads the machine types of a repository (once per repository).
    public func loadMachines(repository: String) async {
        guard let slug = GitHubCodespace.slug(repository), slug != machinesFor else { return }
        let result = await request("GET", "/repos/\(slug)/codespaces/machines")
        guard result.status == 200,
              let object = (try? JSONSerialization.jsonObject(with: result.data)) as? [String: Any],
              let items = object["machines"] as? [[String: Any]] else { return }
        machinesFor = slug
        machines = items.compactMap { item in
            guard let name = item["name"] as? String else { return nil }
            let cpus = (item["cpus"] as? Int).map { "\($0) lõi" } ?? ""
            let memory = (item["memory_in_bytes"] as? Double ?? (item["memory_in_bytes"] as? Int).map(Double.init))
                .map { String(format: "%.0f GB RAM", $0 / 1_073_741_824) } ?? ""
            let label = [(item["display_name"] as? String) ?? name, cpus, memory].filter { !$0.isEmpty }.joined(separator: " · ")
            return Machine(name: name, label: label)
        }
    }

    /// Creates a codespace; with `machine` empty GitHub picks the default. Returns it once GitHub accepted it.
    @discardableResult
    public func create(repository: String, branch: String, machine: String = "") async -> GitHubCodespace? {
        guard let slug = GitHubCodespace.slug(repository) else {
            message = "Nhập repo dạng chủ/tên hoặc link GitHub."
            return nil
        }
        var created: GitHubCodespace?
        await perform("Đang tạo codespace cho \(slug)…") {
            var body: [String: Any] = ["idle_timeout_minutes": 30]
            let ref = branch.trimmingCharacters(in: .whitespaces)
            if !ref.isEmpty { body["ref"] = ref }
            if !machine.isEmpty { body["machine"] = machine }
            let result = await request("POST", "/repos/\(slug)/codespaces", body: body)
            if result.status == 201 || result.status == 202 {
                created = ((try? JSONSerialization.jsonObject(with: result.data)) as? [String: Any]).flatMap(GitHubCodespace.parse)
                message = "Đã tạo. GitHub đang dựng máy (thường 1–3 phút); tự tắt sau 30 phút không dùng."
            } else {
                message = explain(result.status, result.data)
            }
        }
        if created != nil { await reload() }
        return created
    }

    /// Waits (up to 6 minutes) until GitHub reports the codespace Available, showing its state meanwhile.
    public func waitUntilAvailable(_ codespace: GitHubCodespace) async -> Bool {
        for _ in 0..<72 {
            let result = await request("GET", "/user/codespaces/\(codespace.name)")
            if result.status == 200, let item = (try? JSONSerialization.jsonObject(with: result.data)) as? [String: Any],
               let current = GitHubCodespace.parse(item) {
                if current.isRunning {
                    await reload()
                    return true
                }
                message = "Codespace \(current.displayName): \(current.state)…"
                if ["Failed", "Deleted", "Unavailable"].contains(current.state) { return false }
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return false }
        }
        message = "Codespace chưa sẵn sàng sau 6 phút. Bấm Tải lại hoặc mở Web để xem."
        return false
    }

    /// Creates the codespace, waits for it and returns the line that opens its terminal.
    public func createAndConnect(repository: String, branch: String, machine: String) async -> String? {
        guard let codespace = await create(repository: repository, branch: branch, machine: machine) else { return nil }
        guard await waitUntilAvailable(codespace) else { return nil }
        return await terminalCommand(codespace)
    }

    private func reload() async {
        let result = await request("GET", "/user/codespaces?per_page=50")
        if result.status == 200 { codespaces = GitHubCodespace.list(from: result.data) }
    }

    public func control(_ codespace: GitHubCodespace, action: String) async {
        await perform(action == "start" ? "Đang bật \(codespace.displayName)…" : "Đang dừng \(codespace.displayName)…") {
            let result = await request("POST", "/user/codespaces/\(codespace.name)/\(action)")
            message = (200...299).contains(result.status) ? "Xong." : explain(result.status, result.data)
        }
        await reload()
    }

    public func delete(_ codespace: GitHubCodespace) async {
        await perform("Đang xoá \(codespace.displayName)…") {
            let result = await request("DELETE", "/user/codespaces/\(codespace.name)")
            message = (200...299).contains(result.status) ? "Đã xoá." : explain(result.status, result.data)
        }
        await reload()
    }

    /// Installs `gh` if needed and returns the line that opens a shell in the codespace (a terminal tab runs it).
    public func terminalCommand(_ codespace: GitHubCodespace) async -> String? {
        guard GitHubCodespace.isSafeName(codespace.name) else { return nil }
        guard VMGuestSSH.shared.isConnected else {
            message = "Mở tab Terminal và đợi máy ảo chạy trước."
            return nil
        }
        var line: String?
        await perform("Đang chuẩn bị gh trong máy ảo…") {
            let secret = Data(GitHubAccountService.shared.activeToken.utf8).base64EncodedString()
            let result = await VMGuestSSH.shared.run("""
            command -v gh >/dev/null 2>&1 || apk --wait 300 add --no-cache github-cli openssh-client >/dev/null 2>&1 \
              || apt-get install -y gh openssh-client >/dev/null 2>&1
            command -v ssh >/dev/null 2>&1 || apk --wait 300 add --no-cache openssh-client >/dev/null 2>&1
            command -v gh >/dev/null 2>&1 || { echo NOGH; exit 1; }
            D=/var/lib/cityiscoding-git; umask 077; mkdir -p "$D" /var/lib/cityiscoding-home; printf %s '\(secret)' | base64 -d > "$D/gh-token"
            echo READY
            """, timeout: 360)
            if result.output.contains("READY") {
                // The token is read from the private file: it never appears on the terminal's screen or history.
                // /root is the shared folder, where ssh refuses private keys: gh gets a home on the VM disk.
                line = "HOME=/var/lib/cityiscoding-home GH_TOKEN=\"$(cat /var/lib/cityiscoding-git/gh-token)\" gh codespace ssh -c \(codespace.name)"
                message = "Đã mở tab terminal. Thư mục dự án trong codespace: /workspaces/\(codespace.repository.split(separator: "/").last ?? "")"
            } else {
                message = "Không cài được gh trong máy ảo (kiểm tra mạng của máy ảo)."
            }
        }
        return line
    }

    /// A real `git clone` into a folder of the user's choosing under the projects folder.
    public func clone(repository: String, folder: String, parent: URL, branch: String = "",
                      progress: ((String, String, Double?) -> Void)? = nil) async -> URL? {
        guard let slug = GitHubCodespace.slug(repository) else {
            message = "Nhập repo dạng chủ/tên hoặc link GitHub."
            return nil
        }
        let name = folder.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = name.isEmpty ? String(slug.split(separator: "/")[1]) : name
        guard GitHubCodespace.isSafeName(target), target != ".", target != ".." else {
            message = "Tên thư mục chỉ gồm chữ, số, - _ ."
            return nil
        }
        guard VMGuestSSH.shared.isConnected else {
            message = "Mở tab Terminal và đợi máy ảo chạy trước."
            return nil
        }
        let destination = parent.appendingPathComponent(target, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            message = "Đã có thư mục “\(target)”. Đặt tên khác."
            return nil
        }
        var cloned: URL?
        await perform("Đang git clone \(slug)…") {
            let guest = SSHWorkspaceService.shellQuote(AlpineRuntimeService.shared.guestPath(for: destination))
            let secret = Data(GitHubAccountService.shared.activeToken.utf8).base64EncodedString()
            let ref = branch.trimmingCharacters(in: .whitespaces)
            let branchArgument = ref.isEmpty ? "" : "--branch " + SSHWorkspaceService.shellQuote(ref)
            // The clone happens on the VM's own disk and is copied to the shared folder afterwards: git reading back
            // the pack it had just written on the 9p share failed with "pack … is corrupt".
            // Fast first, complete afterwards: only the newest commit is downloaded (`--depth 1`, was 50), the project
            // opens, and the rest of the history follows in the background on the VM disk; its packs are copied in
            // (checked byte for byte) before the clone stops being shallow.
            // The copy is checked by git itself (packs compared, files hashed once against the commit): comparing
            // every file of both copies read the whole project twice, once through the slow share.
            let script = """
            command -v git >/dev/null 2>&1 || apk --wait 300 add --no-cache git >/dev/null 2>&1
            DEST=\(guest)
            [ -e "$DEST" ] && { echo "Thư mục đích đã tồn tại trong máy ảo"; exit 17; }
            find /var/tmp -maxdepth 1 -name 'cityiscoding-clone.*' -mtime +1 -exec rm -rf {} + 2>/dev/null
            W=$(mktemp -d /var/tmp/cityiscoding-clone.XXXXXX) || exit 1
            umask 077
            printf %s '\(secret)' | base64 -d > "$W/token"
            printf '#!/bin/sh\\ncase "$1" in Username*) echo x-access-token ;; *) cat "%s/token" ;; esac\\n' "$W" > "$W/askpass"
            chmod 700 "$W/askpass"; umask 022
            export GIT_TERMINAL_PROMPT=0
            [ -s "$W/token" ] && export GIT_ASKPASS="$W/askpass"
            trap 'rm -rf "$W"' EXIT
            git -c credential.helper= -c checkout.workers=0 clone --progress --depth 1 \(branchArgument) https://github.com/\(slug).git "$W/repo" 2>&1 || exit $?
            # Every branch is fetched by the next `git fetch`, not only the cloned one.
            git -C "$W/repo" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
            G="git -c safe.directory=* -c core.fileMode=false"
            copy() {
              echo "Cityiscoding: copy"
              mkdir -p "$DEST" || return 1
              ( cd "$W/repo" && tar -cf - . ) | ( cd "$DEST" && tar -xf - -o ) 2>&1 | tail -n 3
              sync; ( echo 3 > /proc/sys/vm/drop_caches ) 2>/dev/null
              echo "Cityiscoding: verify"
              for f in "$W"/repo/.git/objects/pack/*; do
                [ -e "$f" ] || continue
                cmp -s "$f" "$DEST/.git/objects/pack/${f##*/}" || return 1
              done
              $G -C "$DEST" update-index -q --refresh >/dev/null 2>&1
              $G -C "$DEST" diff-files --quiet
            }
            copy || { rm -rf "$DEST"; copy; } || { rm -rf "$DEST"; echo "Chép sang thư mục dự án bị sai dữ liệu hai lần"; exit 9; }
            # The rest of the history, in the background (the working folder and the token now belong to that job).
            cat > "$W/deepen.sh" <<'A3012_DEEPEN'
            W=$1; DEST=$2
            export GIT_TERMINAL_PROMPT=0
            [ -s "$W/token" ] && export GIT_ASKPASS="$W/askpass"
            P="$DEST/.git/objects/pack"
            if nice -n 10 git -C "$W/repo" -c credential.helper= -c fetch.unpackLimit=1 fetch -q --unshallow --no-tags origin; then
              ok=1
              for f in "$W"/repo/.git/objects/pack/*; do
                n=${f##*/}
                [ -e "$P/$n" ] && continue
                cp "$f" "$P/$n.part" && cmp -s "$f" "$P/$n.part" && mv "$P/$n.part" "$P/$n" || { ok=; rm -f "$P/$n.part"; }
              done
              if [ -n "$ok" ] && [ -f "$DEST/.git/shallow" ]; then
                mv "$DEST/.git/shallow" "$DEST/.git/shallow.3012"
                if git -C "$DEST" -c safe.directory='*' rev-list HEAD >/dev/null 2>&1; then rm -f "$DEST/.git/shallow.3012"
                else mv "$DEST/.git/shallow.3012" "$DEST/.git/shallow"; fi
              fi
            fi
            rm -rf "$W"
            A3012_DEEPEN
            trap - EXIT
            S=""; command -v setsid >/dev/null 2>&1 && S=setsid
            nohup $S sh "$W/deepen.sh" "$W" "$DEST" </dev/null >/dev/null 2>&1 &
            exit 0
            """
            var tail = ""
            let result = await AlpineRuntimeService.shared.exec(script, cwd: "/", timeout: 1800, maxBytes: 4096) { bytes in
                tail = String((tail + String(decoding: bytes, as: UTF8.self)).suffix(4000))
                if let step = GitParsing.cloneProgress(tail) { progress?(step.stage, step.detail, step.fraction) }
            }
            if result.exitCode == 0 {
                cloned = destination
                message = "Đã clone vào “\(target)” (git thật: commit / push trong tab Git). Lịch sử commit cũ đang được tải thêm ở nền."
            } else {
                // Progress lines are noise in an error message.
                let output = GitParsing.scrubbed(tail).components(separatedBy: .newlines)
                    .filter { !$0.isEmpty && !$0.contains("% (") && !$0.hasPrefix("Cityiscoding:") }
                    .suffix(4).joined(separator: "\n")
                message = result.timedOut ? "Clone quá 30 phút chưa xong." :
                    "Clone lỗi. " + (GitParsing.explain(output) ?? String(output.suffix(300)))
            }
        }
        return cloned
    }
}
