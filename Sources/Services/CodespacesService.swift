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

    public func create(repository: String, branch: String) async {
        guard let slug = GitHubCodespace.slug(repository) else {
            message = "Nhập repo dạng chủ/tên hoặc link GitHub."
            return
        }
        await perform("Đang tạo codespace cho \(slug)…") {
            var body: [String: Any] = [:]
            let ref = branch.trimmingCharacters(in: .whitespaces)
            if !ref.isEmpty { body["ref"] = ref }
            let result = await request("POST", "/repos/\(slug)/codespaces", body: body)
            if result.status == 201 || result.status == 202 {
                message = "Đã tạo. GitHub cần một lúc để dựng máy; bấm tải lại để xem trạng thái."
            } else {
                message = explain(result.status, result.data)
            }
        }
        if message.hasPrefix("Đã tạo") { await reload() }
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
    public func clone(repository: String, folder: String, parent: URL, branch: String = "") async -> URL? {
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
            let result = await VMGuestSSH.shared.run("""
            command -v git >/dev/null 2>&1 || apk --wait 300 add --no-cache git >/dev/null 2>&1
            D=/var/lib/cityiscoding-git; umask 077; mkdir -p "$D"
            printf %s '\(secret)' | base64 -d > "$D/token"
            printf '#!/bin/sh\\ncase "$1" in Username*) echo x-access-token ;; *) cat /var/lib/cityiscoding-git/token ;; esac\\n' > "$D/askpass"
            chmod 700 "$D/askpass"; umask 022
            export GIT_TERMINAL_PROMPT=0
            [ -s "$D/token" ] && export GIT_ASKPASS="$D/askpass"
            git -c credential.helper= clone \(branchArgument) https://github.com/\(slug).git \(guest) 2>&1
            RC=$?; rm -f "$D/token"; exit $RC
            """, timeout: 900)
            if result.code == 0 {
                cloned = destination
                message = "Đã clone vào “\(target)” (git thật: commit / push trong tab Git)."
            } else {
                let output = GitParsing.scrubbed(result.output)
                message = "Clone lỗi. " + (GitParsing.explain(output) ?? String(output.suffix(300)))
            }
        }
        return cloned
    }
}
