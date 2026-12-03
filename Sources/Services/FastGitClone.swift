import Foundation
import CryptoKit

/// Checks a working tree written by the app against the tree git recorded for the commit (pure: no VM, no network).
/// `git ls-tree -r -z --full-tree HEAD` lines are "<mode> SP <type> SP <sha1> TAB <path>" ended by NUL.
enum GitTreeCheck {
    struct Entry: Equatable {
        let mode: String
        let type: String
        let sha: String
        let path: String
    }

    static func parse(_ data: Data) -> [Entry] {
        var entries: [Entry] = []
        for record in data.split(separator: 0, omittingEmptySubsequences: true) {
            guard let tab = record.firstIndex(of: 0x09) else { continue }
            let head = String(decoding: record[record.startIndex..<tab], as: UTF8.self).split(separator: " ")
            let path = String(decoding: record[record.index(after: tab)...], as: UTF8.self)
            guard head.count == 3, !path.isEmpty else { continue }
            entries.append(Entry(mode: String(head[0]), type: String(head[1]), sha: String(head[2]).lowercased(), path: path))
        }
        return entries
    }

    /// The object id git gives these bytes as a blob: SHA-1 of "blob <size>\0" + bytes.
    static func blobID(_ data: Data) -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("blob \(data.count)\u{0}".utf8))
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// A path git could have written: relative, no "." / ".." / empty parts.
    static func isSafe(_ path: String) -> Bool {
        guard !path.hasPrefix("/") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    /// Paths whose file differs from the commit (missing, other content, a file where a link belongs…). Executable
    /// blobs get mode 755 on the way. Submodules (type "commit") are git's own business and are skipped.
    static func mismatches(root: URL, entries: [Entry]) -> [String] {
        let fm = FileManager.default
        var wrong: [String] = []
        for entry in entries where entry.type == "blob" {
            guard isSafe(entry.path) else { continue }
            let url = root.appendingPathComponent(entry.path)
            if entry.mode == "120000" {
                guard let target = try? fm.destinationOfSymbolicLink(atPath: url.path),
                      blobID(Data(target.utf8)) == entry.sha else { wrong.append(entry.path); continue }
                continue
            }
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            guard (attributes?[.type] as? FileAttributeType) == .typeRegular,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  blobID(data) == entry.sha else { wrong.append(entry.path); continue }
            if entry.mode == "100755", ((attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o111 == 0 {
                try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
        return wrong
    }
}

/// Fast `git clone` for the terminal VM. The working tree is the commit's archive, downloaded and unpacked by the
/// app itself (native CPU, straight onto the iPhone storage that the VM sees as /root), while the VM only fetches
/// the git data (`--depth 1`, no checkout) onto its own disk. Then one pack crosses the share (compared byte for
/// byte), git records the tree, and the app hashes every file against that tree; a file that differs (export-ignore,
/// a link the archive flattened…) is written by git. The old path, the emulated CPU writing every file into the VM
/// and copying them all through the 9p share twice (copy + verify), is the fallback.
@MainActor
enum FastGitClone {
    enum Outcome {
        case cloned(URL, headSHA: String, fixed: Int)
        /// Nothing was left behind; the caller may use the classic clone.
        case unavailable(String)
    }

    nonisolated private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 3600
        return URLSession(configuration: cfg, delegate: GitHubRedirectSanitizerDelegate(), delegateQueue: nil)
    }()

    nonisolated private static func apiRequest(_ path: String, token: String) -> URLRequest? {
        guard let url = URL(string: "https://api.github.com" + path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Cityiscoding", forHTTPHeaderField: "User-Agent")
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        return request
    }

    nonisolated private static func segment(_ raw: String) -> String {
        raw.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? raw
    }

    /// Branch to clone and its newest commit, from the GitHub API (nil: not a branch, empty repo, no access).
    private static func resolve(owner: String, repo: String, branch: String, token: String) async -> (branch: String, sha: String)? {
        var name = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty {
            guard let request = apiRequest("/repos/\(segment(owner))/\(segment(repo))", token: token),
                  let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let found = json["default_branch"] as? String, !found.isEmpty else { return nil }
            name = found
        }
        let ref = name.split(separator: "/").map { segment(String($0)) }.joined(separator: "/")
        guard let request = apiRequest("/repos/\(segment(owner))/\(segment(repo))/git/ref/heads/\(ref)", token: token),
              let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let object = json["object"] as? [String: Any], (object["type"] as? String) == "commit",
              let sha = object["sha"] as? String, sha.count == 40 else { return nil }
        return (name, sha.lowercased())
    }

    /// Downloads the commit's zip and unpacks it in the app's temporary folder (same volume as the projects, so the
    /// final move is a rename). Returns the archive's top folder.
    nonisolated private static func download(owner: String, repo: String, sha: String, token: String,
                                             staging: URL) async throws -> URL {
        guard var request = apiRequest("/repos/\(segment(owner))/\(segment(repo))/zipball/\(sha)", token: token) else {
            throw NSError(domain: "FastClone", code: 1, userInfo: [NSLocalizedDescriptionKey: "URL"])
        }
        request.timeoutInterval = 120
        let (file, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: file) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw NSError(domain: "FastClone", code: status, userInfo: [NSLocalizedDescriptionKey: "zip HTTP \(status)"])
        }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try SafeUnzip.extract(file, to: staging)
        let items = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let folders = items.filter { ((try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) && $0.lastPathComponent != "__MACOSX" }
        guard folders.count == 1, let top = folders.first else {
            throw NSError(domain: "FastClone", code: 2, userInfo: [NSLocalizedDescriptionKey: "zip không có đúng một thư mục gốc"])
        }
        return top
    }

    nonisolated static func quote(_ value: String) -> String { SSHWorkspaceService.shellQuote(value) }

    /// Step 1 in the VM: the git data only, on the VM's own disk. Prints CITY_W=<work dir> and CITY_HEAD=<sha>.
    nonisolated static func fetchScript(slug: String, branch: String, secret: String) -> String {
        """
        command -v git >/dev/null 2>&1 || apk --wait 300 add --no-cache git >/dev/null 2>&1
        find /var/tmp -maxdepth 1 -name 'cityiscoding-clone.*' -mtime +1 -exec rm -rf {} + 2>/dev/null
        W=$(mktemp -d /var/tmp/cityiscoding-clone.XXXXXX) || exit 1
        echo "CITY_W=$W"
        umask 077
        printf %s '\(secret)' | base64 -d > "$W/token"
        printf '#!/bin/sh\\ncase "$1" in Username*) echo x-access-token ;; *) cat "%s/token" ;; esac\\n' "$W" > "$W/askpass"
        chmod 700 "$W/askpass"; umask 022
        export GIT_TERMINAL_PROMPT=0
        [ -s "$W/token" ] && export GIT_ASKPASS="$W/askpass"
        B=\(quote(branch))
        fail() { rm -rf "$W"; exit "$1"; }
        git -c init.defaultBranch="$B" init -q "$W/repo" || fail 1
        cd "$W/repo" || fail 1
        git remote add origin https://github.com/\(slug).git || fail 1
        git config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
        git -c credential.helper= fetch --progress --depth 1 --no-tags origin "+refs/heads/$B:refs/remotes/origin/$B" 2>&1 || fail 2
        git update-ref "refs/heads/$B" "refs/remotes/origin/$B" || fail 3
        git symbolic-ref HEAD "refs/heads/$B" || fail 3
        git config "branch.$B.remote" origin; git config "branch.$B.merge" "refs/heads/$B"
        echo "CITY_HEAD=$(git rev-parse HEAD)"
        """
    }

    /// Step 2: the git folder goes next to the app's files (packs compared), git records the tree in the index
    /// (no file is read) and lists it for the app's check.
    nonisolated static func attachScript(work: String, destination: String) -> String {
        """
        W=\(quote(work)); DEST=\(quote(destination))
        [ -d "$W/repo/.git" ] && [ -d "$DEST" ] || { echo "Thiếu thư mục tạm hoặc thư mục dự án"; exit 3; }
        [ -e "$DEST/.git" ] && { echo "Thư mục dự án đã có .git"; exit 17; }
        mkdir -p "$DEST/.git" && ( cd "$W/repo/.git" && tar -cf - . ) | ( cd "$DEST/.git" && tar -xf - -o ) || exit 4
        sync; ( echo 3 > /proc/sys/vm/drop_caches ) 2>/dev/null
        for f in "$W"/repo/.git/objects/pack/*; do
          [ -e "$f" ] || continue
          cmp -s "$f" "$DEST/.git/objects/pack/${f##*/}" || { rm -rf "$DEST/.git"; echo "Gói git chép sang bị sai"; exit 9; }
        done
        git -c safe.directory='*' -C "$DEST" read-tree HEAD || exit 5
        git -c safe.directory='*' -C "$DEST" ls-tree -r -z --full-tree HEAD > "$DEST/.git/cityiscoding-tree" || exit 6
        echo CITY_OK
        """
    }

    /// Step 3: git writes the files that differ, then the index stat cache and the rest of the history are filled
    /// in the background (nice'd), as the classic clone did.
    nonisolated static func finishScript(work: String, destination: String) -> String {
        """
        W=\(quote(work)); DEST=\(quote(destination))
        cd "$DEST" || exit 1
        if [ -s .git/cityiscoding-fix ]; then
          out=$(git -c safe.directory='*' --literal-pathspecs checkout HEAD --pathspec-from-file=.git/cityiscoding-fix --pathspec-file-nul 2>&1) || { printf '%s\n' "$out" | tail -n 3; echo "git chưa ghi được các tệp khác bản commit"; exit 8; }
        fi
        rm -f .git/cityiscoding-tree .git/cityiscoding-fix
        cat > "$W/deepen.sh" <<'A3012_DEEPEN'
        W=$1; DEST=$2
        export GIT_TERMINAL_PROMPT=0
        [ -s "$W/token" ] && export GIT_ASKPASS="$W/askpass"
        nice -n 10 git -C "$DEST" -c safe.directory='*' update-index -q --refresh >/dev/null 2>&1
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
        S=""; command -v setsid >/dev/null 2>&1 && S=setsid
        nohup $S sh "$W/deepen.sh" "$W" "$DEST" </dev/null >/dev/null 2>&1 &
        echo CITY_DONE
        """
    }

    nonisolated static func marker(_ name: String, in text: String) -> String? {
        for line in text.components(separatedBy: .newlines).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(name + "=") { return String(trimmed.dropFirst(name.count + 1)) }
        }
        return nil
    }

    static func run(owner: String, repo: String, branch: String, destination: URL, token: String,
                    progress: @escaping (String, String, Double?) -> Void) async -> Outcome {
        let fm = FileManager.default
        guard VMGuestSSH.shared.isConnected, !fm.fileExists(atPath: destination.path) else { return .unavailable("VM") }
        progress("Đang đọc nhánh trên GitHub…", "", 0.02)
        guard let target = await resolve(owner: owner, repo: repo, branch: branch, token: token) else {
            return .unavailable("không đọc được nhánh qua GitHub API")
        }
        let slug = "\(owner)/\(repo)"
        let runtime = AlpineRuntimeService.shared
        let guestDestination = runtime.guestPath(for: destination)
        guard guestDestination.hasPrefix("/") else { return .unavailable("thư mục dự án không nằm trong máy ảo") }
        let staging = fm.temporaryDirectory.appendingPathComponent("fastclone-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }

        progress("Đang tải mã nguồn (iPhone) và dữ liệu git (máy ảo) song song…", "", 0.05)
        let sha = target.sha
        let archive = Task.detached(priority: .userInitiated) {
            try await download(owner: owner, repo: repo, sha: sha, token: token, staging: staging)
        }
        let secret = Data(token.utf8).base64EncodedString()
        var tail = ""
        var work = ""
        let fetched = await runtime.exec(fetchScript(slug: slug, branch: target.branch, secret: secret), cwd: "/",
                                         timeout: 1800, maxBytes: 4096) { bytes in
            tail = String((tail + String(decoding: bytes, as: UTF8.self)).suffix(4000))
            if work.isEmpty, let found = marker("CITY_W", in: tail) { work = found }
            if let step = GitParsing.cloneProgress(tail) {
                progress("Máy ảo: " + step.stage.lowercased(), step.detail, 0.05 + step.fraction * 0.6)
            }
        }
        if work.isEmpty, let found = marker("CITY_W", in: fetched.output) { work = found }
        let head = marker("CITY_HEAD", in: tail) ?? marker("CITY_HEAD", in: fetched.output) ?? ""
        func dropWork() async {
            guard work.hasPrefix("/var/tmp/cityiscoding-clone.") else { return }
            _ = await runtime.exec("rm -rf \(quote(work))", cwd: "/", timeout: 120, maxBytes: 512)
        }
        guard fetched.exitCode == 0, head.count == 40, !work.isEmpty else {
            archive.cancel()
            await dropWork()
            let reason = GitParsing.scrubbed(tail).components(separatedBy: .newlines)
                .filter { !$0.isEmpty && !$0.contains("% (") && !$0.hasPrefix("CITY_") }.suffix(3).joined(separator: " ")
            return .unavailable("git fetch: " + (GitParsing.explain(reason) ?? String(reason.suffix(200))))
        }

        progress("Đang chờ bản mã nguồn tải về iPhone…", "", 0.7)
        let top: URL
        do { top = try await archive.value } catch {
            await dropWork()
            return .unavailable("tải zip: " + error.localizedDescription)
        }
        do { try fm.moveItem(at: top, to: destination) } catch {
            await dropWork()
            return .unavailable("không chuyển được vào thư mục dự án: " + error.localizedDescription)
        }
        func abandon(_ reason: String) async -> Outcome {
            try? fm.removeItem(at: destination)
            await dropWork()
            return .unavailable(reason)
        }

        progress("Đang gắn dữ liệu git vào thư mục dự án…", "", 0.8)
        let attached = await runtime.exec(attachScript(work: work, destination: guestDestination), cwd: "/", timeout: 900, maxBytes: 4096)
        guard attached.exitCode == 0, attached.output.contains("CITY_OK") else {
            return await abandon("gắn .git: " + String(attached.output.suffix(200)))
        }

        progress("Đang đối chiếu từng tệp với commit (SHA-1)…", "", 0.88)
        let treeFile = destination.appendingPathComponent(".git/cityiscoding-tree")
        let root = destination
        let wrong: [String]? = await Task.detached(priority: .userInitiated) { () -> [String]? in
            guard let data = try? Data(contentsOf: treeFile) else { return nil }
            let entries = GitTreeCheck.parse(data)
            guard !entries.isEmpty || data.isEmpty else { return nil }
            return GitTreeCheck.mismatches(root: root, entries: entries)
        }.value
        guard let wrong else { return await abandon("không đọc được danh sách tệp của commit") }
        if !wrong.isEmpty {
            var list = Data()
            for path in wrong { list.append(Data(path.utf8)); list.append(0) }
            do { try list.write(to: destination.appendingPathComponent(".git/cityiscoding-fix")) } catch {
                return await abandon("không ghi được danh sách tệp cần sửa")
            }
        }

        progress(wrong.isEmpty ? "Mọi tệp khớp commit · hoàn tất" : "git đang ghi \(wrong.count) tệp khác bản zip…", "", 0.95)
        let finished = await runtime.exec(finishScript(work: work, destination: guestDestination), cwd: "/", timeout: 900, maxBytes: 4096)
        guard finished.exitCode == 0, finished.output.contains("CITY_DONE") else {
            return await abandon("hoàn tất: " + String(finished.output.suffix(200)))
        }
        return .cloned(destination, headSHA: head, fixed: wrong.count)
    }
}
