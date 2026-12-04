import Foundation

/// Shell text and pure sync logic for codespace terminals and projects (no I/O, Foundation only, so it can be
/// checked off-device). `CodespaceWorkspaceService` and `CodespacesService` run it.
enum CodespaceScripts {
    /// Folders never copied from a codespace (dependencies, caches, build output, git's own data).
    static let skippedFolders = [".git", "node_modules", ".venv", "venv", "__pycache__", ".next", ".nuxt", ".cache",
                                 ".gradle", ".build", "DerivedData", ".terraform", ".pytest_cache", ".mypy_cache",
                                 ".tox", "target", "dist"]
    /// Largest file copied (KiB); larger ones stay in the codespace (terminal only).
    static let maxFileKiB = 1024
    /// At most this many entries are listed (files and folders).
    static let maxEntries = 6000

    /// Installed in the VM as /usr/local/bin/cityiscoding-cs.
    static let helper = #"""
    #!/bin/sh
    # cityiscoding-cs: GitHub Codespaces from the Cityiscoding VM, through the official gh CLI (installed by the app).
    #   cityiscoding-cs shell NAME          interactive shell in the codespace; tells the app's terminal tab when it
    #                                       begins and ends (OSC 777, passed through tmux)
    #   cityiscoding-cs exec NAME COMMAND   runs COMMAND in the codespace (stdin and stdout pass through); later calls
    #                                       share one SSH connection (OpenSSH ControlMaster), so they are quick
    # The GitHub token is read from a private file: it never appears on the screen or in the shell history.
    export HOME=/var/lib/cityiscoding-home
    GH_TOKEN=$(cat /var/lib/cityiscoding-git/gh-token 2>/dev/null)
    export GH_TOKEN
    op=$1
    name=$2
    case "$name" in
      '' | -* | *[!A-Za-z0-9._-]*) echo "cityiscoding-cs: invalid codespace name" >&2; exit 2 ;;
    esac
    mark() {
      seq=$(printf '\033]777;cityiscoding-codespace;%s;%s\007' "$1" "$name")
      [ -n "${TMUX:-}" ] && seq=$(printf '\033Ptmux;\033%s\033\\' "$seq")
      printf '%s' "$seq"
    }
    case "$op" in
      shell)
        mark begin
        gh codespace ssh -c "$name"
        status=$?
        printf '\n\033[2m[codespace %s: đã ngắt / disconnected]\033[0m\n' "$name"
        mark end
        exit "$status"
        ;;
      exec)
        shift 2
        D=$HOME/.ssh/cityiscoding
        mkdir -p "$D" && chmod 700 "$HOME/.ssh" "$D" 2>/dev/null
        C=$D/$name.conf
        S=$D/$(printf %s "$name" | cksum | cut -d ' ' -f 1).sock
        if [ ! -s "$C" ]; then
          [ -f "$HOME/.ssh/codespaces.auto" ] || gh codespace ssh -c "$name" -- true </dev/null >/dev/null 2>&1
          gh codespace ssh --config -c "$name" > "$C.tmp" 2>/dev/null && mv -f "$C.tmp" "$C"
          rm -f "$C.tmp"
        fi
        H=$(sed -n 's/^Host[[:space:]]\{1,\}//p' "$C" 2>/dev/null | head -n 1)
        if [ -n "$H" ]; then
          O="-F $C -o ControlPath=$S -o BatchMode=yes -o ConnectTimeout=40 -o ServerAliveInterval=30"
          # The shared connection is started detached from this command's output: a caller that reads the output to
          # its end is never held open by it.
          ssh $O -O check "$H" >/dev/null 2>&1 \
            || ssh $O -o ControlMaster=yes -o ControlPersist=600 -fN "$H" </dev/null >/dev/null 2>&1
          ssh $O -o ControlMaster=no "$H" "$@"
          status=$?
          # 255 = ssh itself failed (codespace rebuilt, key changed): the config is made again next time.
          [ "$status" -eq 255 ] && rm -f "$C"
          exit "$status"
        fi
        exec gh codespace ssh -c "$name" -- "$@"
        ;;
      *)
        echo "usage: cityiscoding-cs shell|exec NAME [COMMAND]" >&2
        exit 2
        ;;
    esac
    """#

    /// Shell lines that install the helper (run as root in the VM).
    static var installHelper: String {
        "mkdir -p /usr/local/bin && cat > /usr/local/bin/cityiscoding-cs <<'CITYISCODING_CS_EOF'\n" + helper
            + "\nCITYISCODING_CS_EOF\nchmod 755 /usr/local/bin/cityiscoding-cs"
    }

    /// The line a terminal tab runs to open a shell in the codespace.
    static func shellCommand(_ name: String) -> String { "cityiscoding-cs shell " + name }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// A command for the codespace that runs `script` with sh whatever the user's login shell is (bash, zsh, fish).
    static func remote(_ script: String, _ arguments: [String] = []) -> String {
        (["sh", "-c", quote(script), "sh"] + arguments.map(quote)).joined(separator: " ")
    }

    /// VM line: run `remoteCommand` in codespace `name`.
    static func vm(_ name: String, _ remoteCommand: String) -> String {
        "cityiscoding-cs exec " + name + " " + quote(remoteCommand)
    }

    /// $1 = repository folder name. Prints "ROOT <folder>" (the project folder in the codespace) or "NOROOT".
    static let rootScript = #"""
    R=${CODESPACE_VSCODE_FOLDER:-}
    [ -n "$R" ] && [ -d "$R" ] || R="/workspaces/$1"
    if [ ! -d "$R" ]; then
      for d in /workspaces/*/; do [ -d "$d" ] && { R=${d%/}; break; }; done
    fi
    if [ -d "$R" ]; then echo "ROOT $R"; else echo NOROOT; fi
    """#

    /// $1 = project folder, $2 = hash of the previous listing, $3 = most entries. Prints "SAME <hash>" when nothing
    /// changed, otherwise "LIST <hash>" and one line per entry: "d<TAB>path" or "f<TAB>size<TAB>time<TAB>path".
    static var listScript: String {
        let prune = skippedFolders.map { "-name " + $0 }.joined(separator: " -o ")
        return """
        cd -- "$1" 2>/dev/null || { echo NOROOT; exit 3; }
        set -f
        P='\(prune)'
        T=$(printf '\\t')
        if find . -maxdepth 0 -printf '' >/dev/null 2>&1; then
          L=$(find . -mindepth 1 \\( $P \\) -prune -o -type d -printf 'd\\t%P\\n' -o -type f -size -\(maxFileKiB + 1)k -printf 'f\\t%s\\t%T@\\t%P\\n' 2>/dev/null | head -n "$3")
        else
          L=$( { find . -mindepth 1 \\( $P \\) -prune -o -type d -print | sed "s|^\\./|d$T|"
                 find . -mindepth 1 \\( $P \\) -prune -o -type f -size -\(maxFileKiB + 1)k -exec stat -c "f$T%s$T%Y$T%n" {} + | sed "s|$T\\./|$T|"; } 2>/dev/null | head -n "$3")
        fi
        H=$(printf '%s\\n' "$L" | { md5sum 2>/dev/null || cksum; } | cut -d ' ' -f 1)
        if [ "$H" = "$2" ]; then echo "SAME $H"; else echo "LIST $H"; printf '%s\\n' "$L"; fi
        """
    }

    /// $1 = project folder; stdin = "./path" lines; stdout = a gzipped tar of those files.
    static let fetchScript = #"cd -- "$1" && tar -czf - -T - 2>/dev/null"#

    /// $1 = file (absolute); stdin = its new content. Prints "META<TAB>size<TAB>time" (the listing's format).
    static let pushScript = #"""
    mkdir -p -- "$(dirname -- "$1")" && cat > "$1" || exit 1
    find "$1" -maxdepth 0 -printf 'META\t%s\t%T@\n' 2>/dev/null || { T=$(printf '\t'); stat -c "META$T%s$T%Y" -- "$1"; }
    """#

    /// $1 = path to delete (absolute).
    static let deleteScript = #"rm -rf -- "$1""#
    /// $1 = old path, $2 = new path (absolute).
    static let renameScript = #"mkdir -p -- "$(dirname -- "$2")" && mv -f -- "$1" "$2""#
    /// $1 = folder to create (absolute).
    static let mkdirScript = #"mkdir -p -- "$1""#

    /// A relative path that may be joined to the project folder: not empty, not absolute, no "." or ".." parts.
    static func isSafeRelative(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\n"), !path.contains("\0") else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// True when a path lies in a folder that is never copied.
    static func isSkipped(_ path: String) -> Bool {
        path.split(separator: "/").contains { skippedFolders.contains(String($0)) }
    }
}

/// What the codespace reported: its files (size and time as printed) and folders.
struct CodespaceListing: Equatable {
    struct RemoteFile: Equatable {
        var size: Int64
        var time: String
    }

    var hash: String
    /// "SAME": nothing changed since the hash that was sent.
    var unchanged: Bool
    var files: [String: RemoteFile] = [:]
    var dirs: Set<String> = []
    /// The listing hit `CodespaceScripts.maxEntries`.
    var truncated = false

    /// nil when the output holds no "SAME" / "LIST" line (the command failed).
    static func parse(_ output: String) -> CodespaceListing? {
        var listing: CodespaceListing?
        var count = 0
        // "\r\n" is one Character in Swift: split on any newline, not on "\n".
        for line in output.split(whereSeparator: { $0.isNewline }) {
            if listing == nil {
                if line.hasPrefix("SAME ") {
                    return CodespaceListing(hash: String(line.dropFirst(5)), unchanged: true)
                }
                if line.hasPrefix("LIST ") {
                    listing = CodespaceListing(hash: String(line.dropFirst(5)), unchanged: false)
                }
                continue
            }
            count += 1
            let parts = line.split(separator: "\t", maxSplits: line.hasPrefix("f\t") ? 3 : 1, omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == "d" {
                let path = String(parts[1])
                if CodespaceScripts.isSafeRelative(path) { listing?.dirs.insert(path) }
            } else if parts.count == 4, parts[0] == "f", let size = Int64(parts[1]) {
                let path = String(parts[3])
                if CodespaceScripts.isSafeRelative(path) {
                    listing?.files[path] = RemoteFile(size: size, time: String(parts[2]))
                }
            }
        }
        listing?.truncated = count >= CodespaceScripts.maxEntries
        return listing
    }
}

/// What was copied the last time: per file, the codespace's size and time and the iPhone copy's size and time right
/// after it was written, so a change on either side is told apart.
struct CodespaceManifest: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var size: Int64
        var time: String
        var localSize: Int64
        var localTime: Double
    }

    var hash = ""
    var files: [String: Entry] = [:]
    var dirs: Set<String> = []
    /// Deleted (or renamed away) on the iPhone while the codespace could not be reached: deleted there first on the
    /// next sync, before anything is copied back.
    var localDeletes: Set<String> = []

    /// Forgets `path` and, for a folder, everything in it.
    mutating func remove(_ path: String) {
        files = files.filter { $0.key != path && !$0.key.hasPrefix(path + "/") }
        dirs = dirs.filter { $0 != path && !$0.hasPrefix(path + "/") }
    }

    /// Moves the entries of `old` (a file, or a folder and its content) to `new`.
    mutating func move(_ old: String, to new: String) {
        var moved: [String: Entry] = [:]
        for (key, entry) in files {
            if key == old { moved[new] = entry } else if key.hasPrefix(old + "/") { moved[new + key.dropFirst(old.count)] = entry } else { moved[key] = entry }
        }
        files = moved
        dirs = Set(dirs.map { $0 == old ? new : ($0.hasPrefix(old + "/") ? new + $0.dropFirst(old.count) : $0) })
    }
}

/// Finds the helper's markers in a terminal tab's output (OSC 777 "cityiscoding-codespace;begin|end;NAME"): a
/// codespace shell started or ended in that tab. Works on raw bytes; a marker cut by a chunk end is found in the next.
struct CodespaceMarkerScanner {
    enum Event: Equatable {
        case began(String)
        case ended(String)
    }

    private static let prefix = Array("\u{1B}]777;cityiscoding-codespace;".utf8)
    private var pending: [UInt8] = []

    mutating func feed(_ bytes: [UInt8]) -> [Event] {
        if pending.isEmpty, !bytes.contains(0x1B) { return [] }
        let data = pending + bytes
        pending = []
        let prefix = Self.prefix
        var events: [Event] = []
        var i = 0
        while i < data.count {
            guard data[i] == 0x1B else { i += 1; continue }
            let available = min(prefix.count, data.count - i)
            var matches = true
            for k in 0..<available where data[i + k] != prefix[k] {
                matches = false
                break
            }
            guard matches else { i += 1; continue }
            if available < prefix.count {
                // The marker continues in the next chunk.
                pending = Array(data[i...])
                return events
            }
            let bodyStart = i + prefix.count
            var j = bodyStart
            while j < data.count, data[j] != 0x07, data[j] != 0x1B, j - bodyStart < 160 { j += 1 }
            if j == data.count {
                if j - bodyStart < 160 { pending = Array(data[i...]) }
                return events
            }
            let parts = String(decoding: data[bodyStart..<j], as: UTF8.self).split(separator: ";", maxSplits: 1).map(String.init)
            if parts.count == 2, Self.isName(parts[1]) {
                if parts[0] == "begin" { events.append(.began(parts[1])) }
                if parts[0] == "end" { events.append(.ended(parts[1])) }
            }
            i = j + 1
        }
        return events
    }

    static func isName(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= 100, !text.hasPrefix("-") else { return false }
        return text.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 45 || byte == 46 || byte == 95
        }
    }
}

/// A file of the iPhone copy.
struct CodespaceLocalFile: Equatable {
    var size: Int64
    var time: Double
}

/// The steps that bring the iPhone copy and the codespace back in line. A file changed on both sides is left as it is
/// on the iPhone and reported (never overwritten); a local edit that did not reach the codespace is sent again.
struct CodespaceSyncPlan: Equatable {
    var fetch: [String] = []
    var push: [String] = []
    var deleteLocal: [String] = []
    var makeDirs: [String] = []
    /// Deepest first; removed only when empty.
    var removeDirs: [String] = []
    var conflicts: [String] = []
    /// Entries forgotten without touching the file (deleted in the codespace but edited on the iPhone).
    var forget: [String] = []

    var isEmpty: Bool {
        fetch.isEmpty && push.isEmpty && deleteLocal.isEmpty && makeDirs.isEmpty && removeDirs.isEmpty && forget.isEmpty
    }

    static func make(listing: CodespaceListing, manifest: CodespaceManifest,
                     local: [String: CodespaceLocalFile], localDirs: Set<String>) -> CodespaceSyncPlan {
        var plan = CodespaceSyncPlan()
        func unchangedLocally(_ file: CodespaceLocalFile, _ entry: CodespaceManifest.Entry) -> Bool {
            file.size == entry.localSize && abs(file.time - entry.localTime) < 0.01
        }
        for (path, remote) in listing.files {
            let current = local[path]
            guard let entry = manifest.files[path] else {
                // New in the codespace (or the first copy).
                plan.fetch.append(path)
                continue
            }
            let sameRemote = entry.size == remote.size && entry.time == remote.time
            if sameRemote {
                if let current {
                    if !unchangedLocally(current, entry) { plan.push.append(path) }
                } else {
                    plan.fetch.append(path)
                }
            } else if let current, !unchangedLocally(current, entry) {
                plan.conflicts.append(path)
            } else {
                plan.fetch.append(path)
            }
        }
        for (path, entry) in manifest.files where listing.files[path] == nil {
            if let current = local[path], unchangedLocally(current, entry) {
                plan.deleteLocal.append(path)
            } else {
                plan.forget.append(path)
            }
        }
        // Made on the iPhone outside the editor, never sent (and not a copied folder's content).
        if !listing.truncated {
            for path in local.keys where listing.files[path] == nil && manifest.files[path] == nil
                && !CodespaceScripts.isSkipped(path) {
                plan.push.append(path)
            }
        }
        plan.makeDirs = listing.dirs.filter { !localDirs.contains($0) }.sorted()
        plan.removeDirs = manifest.dirs.subtracting(listing.dirs)
            .filter { localDirs.contains($0) }
            .sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }
        plan.fetch.sort()
        plan.push.sort()
        plan.deleteLocal.sort()
        plan.conflicts.sort()
        plan.forget.sort()
        return plan
    }
}
