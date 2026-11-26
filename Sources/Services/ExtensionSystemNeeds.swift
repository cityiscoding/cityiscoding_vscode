import Foundation

/// Something an extension reported the system is missing: a program it spawns, a shared library, glibc (a
/// prebuilt Linux binary), or a Python module. Read from the host's output, error messages and notifications.
enum ExtensionSystemNeed: Hashable {
    case command(String)
    case library(String)
    case glibc
    case pythonModule(String)

    var label: String {
        switch self {
        case .command(let name): return name
        case .library(let name): return name
        case .glibc: return "glibc (gcompat)"
        case .pythonModule(let name): return "python:\(name)"
        }
    }
}

/// Turns extension error text into Alpine packages and a script that installs them (best effort, one package at a
/// time, so one unknown name does not block the rest). Used for automatic repair before the extension is restarted.
enum ExtensionSystemNeeds {
    /// Programs that cannot exist in the terminal VM (desktop apps, other OSes, privileged tools).
    private static let unsupported: Set<String> = [
        "sudo", "systemctl", "service", "docker", "podman", "code", "code-insiders", "cursor", "codium", "open",
        "xdg-open", "explorer", "explorer.exe", "cmd", "cmd.exe", "powershell", "pwsh", "osascript", "security",
        "defaults", "reg", "wsl", "launchctl", "xcrun", "xcodebuild", "swift", "brew", "apt", "apt-get", "snap",
    ]

    /// Words that look like a command in "X: not found" but are not one.
    private static let notCommands: Set<String> = [
        "module", "file", "path", "error", "command", "package", "workbench", "key", "item", "resource", "extension",
        "model", "user", "token", "config", "configuration", "setting", "settings", "folder", "directory", "project",
        "workspace", "server", "host", "url", "page", "route", "entry", "view", "provider", "session", "account",
        "version", "image", "binary", "executable", "program", "script", "function", "method", "class", "object",
        "property", "value", "field", "type", "node_modules", "license", "secret", "the", "a", "an", "it", "this",
    ]

    /// Commands whose package name differs from the command (anything else goes through apk's `cmd:<name>`).
    static let commandPackages: [String: [String]] = [
        "python": ["python3"], "python3": ["python3"], "pip": ["py3-pip"], "pip3": ["py3-pip"],
        "java": ["openjdk21-jdk", "openjdk17-jdk"], "javac": ["openjdk21-jdk", "openjdk17-jdk"],
        "rg": ["ripgrep"], "gh": ["github-cli"], "fd": ["fd"],
        "clangd": ["clang-extra-tools"], "clang-format": ["clang-extra-tools"], "clang-tidy": ["clang-extra-tools"],
        "cc": ["build-base"], "gcc": ["build-base"], "g++": ["build-base"], "c++": ["build-base"],
        "cargo": ["cargo"], "rustc": ["rust"], "rustfmt": ["rustfmt"], "rust-analyzer": ["rust-analyzer"],
        "go": ["go"], "gopls": ["gopls"], "dotnet": ["dotnet8-sdk"],
        "node": ["nodejs"], "npm": ["npm"], "npx": ["npm"], "yarn": ["yarn"], "pnpm": ["pnpm"],
        "ssh": ["openssh-client"], "scp": ["openssh-client"], "sqlite3": ["sqlite"], "ps": ["procps"],
        "pgrep": ["procps"], "pkill": ["procps"], "php": ["php83"], "lua": ["lua5.4"], "make": ["make"],
    ]

    /// Python import name → PyPI name where they differ.
    private static let pipNames: [String: String] = [
        "yaml": "pyyaml", "PIL": "pillow", "cv2": "opencv-python-headless", "sklearn": "scikit-learn",
        "bs4": "beautifulsoup4", "dateutil": "python-dateutil", "dotenv": "python-dotenv", "jwt": "pyjwt",
    ]

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    private static let spawnENOENT = regex(#"spawn\s+(\S+?)\s+ENOENT"#)
    /// Only shell-style messages ("sh: rg: not found", "sh: 1: java: not found", "bash: line 1: x: command not found").
    private static let shNotFound = regex(#"\b(?:sh|bash|zsh|ash|dash)(?::\s*(?:line\s+)?\d+)?:\s*([A-Za-z0-9][\w.+-]*):\s+(?:command\s+)?not found"#)
    private static let zshNotFound = regex(#"command not found:\s*([A-Za-z0-9][\w.+-]*)"#)
    private static let whichNo = regex(#"which: no ([A-Za-z0-9][\w.+-]*) in"#)
    private static let executableNotFound = regex(#"(?:executable|binary|command|program)\s+['"`]([A-Za-z0-9][\w.+-]*)['"`]\s+(?:was\s+)?(?:not found|could not be found|is not installed|not installed)"#)
    private static let couldNotFind = regex(#"(?:could not|couldn't|unable to|cannot|can't|failed to)\s+(?:find|locate|spawn|execute|run)\s+(?:the\s+)?(?:executable\s+|binary\s+|command\s+|program\s+)?['"`]([A-Za-z0-9][\w.+-]*)['"`]"#)
    private static let notInstalled = regex(#"['"`]([A-Za-z0-9][\w.+-]*)['"`]\s+(?:is\s+)?not\s+(?:installed|found|on\s+(?:your\s+)?PATH)"#)
    private static let missingLibrary = regex(#"(?:Error loading shared library|error while loading shared libraries:)\s*(lib[\w+-]+(?:\.[\w+-]+)*?\.so(?:\.\d+)*)"#)
    private static let glibcMarkers = regex(#"ld-linux-(?:aarch64|x86-64|armhf)\.so|GLIBC_\d|GLIBCXX_\d|__libc_start_main|/lib64/ld-linux|Error relocating .*: symbol not found|libc\.so\.6"#)
    private static let pythonModule = regex(#"No module named ['"]?([A-Za-z_][\w]*)"#)

    private static func captures(_ regex: NSRegularExpression?, in text: String) -> [String] {
        guard let regex else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            match.numberOfRanges > 1 && match.range(at: 1).location != NSNotFound ? ns.substring(with: match.range(at: 1)) : nil
        }
    }

    /// A spawned program name → a command worth installing, or nil (paths inside the extension, junk, unsupported).
    static func commandName(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: CharacterSet(charactersIn: "'\"`,;:()[]"))
        if name.contains("/") {
            // Only system locations: a missing binary inside the extension folder is the extension's own download.
            let systemDirs = ["/usr/bin/", "/usr/local/bin/", "/bin/", "/usr/sbin/", "/sbin/"]
            guard systemDirs.contains(where: { name.hasPrefix($0) }) else { return nil }
            name = String(name.split(separator: "/").last ?? "")
        }
        guard name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,40}$"#, options: .regularExpression) != nil else { return nil }
        let lower = name.lowercased()
        if lower.hasSuffix(".exe") || lower.hasSuffix(".cmd") || lower.hasSuffix(".bat") || lower.hasSuffix(".js") { return nil }
        if unsupported.contains(lower) || notCommands.contains(lower) { return nil }
        if lower.allSatisfy({ $0.isNumber || $0 == "." }) { return nil }
        return name
    }

    /// Everything `text` says is missing (no duplicates, in order of appearance by kind).
    static func parse(_ text: String) -> [ExtensionSystemNeed] {
        guard !text.isEmpty else { return [] }
        var result: [ExtensionSystemNeed] = []
        func add(_ need: ExtensionSystemNeed) { if !result.contains(need) { result.append(need) } }

        for raw in captures(spawnENOENT, in: text) + captures(zshNotFound, in: text) + captures(whichNo, in: text)
            + captures(executableNotFound, in: text) + captures(couldNotFind, in: text) {
            if let name = commandName(raw) { add(.command(name)) }
        }
        for raw in captures(shNotFound, in: text) {
            if let name = commandName(raw) { add(.command(name)) }
        }
        // "'clangd' is not installed": only for names known to be programs (too many false positives otherwise).
        for raw in captures(notInstalled, in: text) {
            if let name = commandName(raw), commandPackages[name.lowercased()] != nil { add(.command(name)) }
        }
        for lib in captures(missingLibrary, in: text) {
            if lib.hasPrefix("libc.so") || lib.hasPrefix("ld-linux") { add(.glibc) } else { add(.library(lib)) }
        }
        if glibcMarkers?.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil {
            add(.glibc)
        }
        for module in captures(pythonModule, in: text) {
            let top = String(module.split(separator: ".").first ?? Substring(module))
            if !top.isEmpty { add(.pythonModule(top)) }
        }
        return result
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Shell script (runs as root in Alpine) installing what `needs` asks for. Prints
    /// `__3012_NEED_OK__ <label>` or `__3012_NEED_FAIL__ <label>` per need.
    static func installScript(for needs: [ExtensionSystemNeed]) -> String {
        var lines = [
            "export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "A() { apk --wait 300 add --no-cache --no-progress \"$@\" >/dev/null 2>&1; }",
        ]
        for need in needs {
            let label = quote(need.label)
            let attempt: String
            switch need {
            case .command(let name):
                let packages = (commandPackages[name.lowercased()] ?? []).map { "A \(quote($0))" }
                let tries = packages + ["A \(quote("cmd:" + name))"]
                attempt = "command -v \(quote(name)) >/dev/null 2>&1 || " + "{ " + tries.joined(separator: " || ") + "; }; command -v \(quote(name)) >/dev/null 2>&1"
            case .library(let soname):
                attempt = "A \(quote("so:" + soname))"
            case .glibc:
                attempt = "A gcompat libstdc++ libgcc || A libc6-compat libstdc++ libgcc"
            case .pythonModule(let module):
                let pip = pipNames[module] ?? module
                let apkName = "py3-" + pip.lowercased().replacingOccurrences(of: "_", with: "-")
                attempt = "{ command -v python3 >/dev/null 2>&1 || A python3 py3-pip; }; python3 -c \(quote("import " + module)) >/dev/null 2>&1 || A \(quote(apkName)) || { python3 -m pip --version >/dev/null 2>&1 || A py3-pip; python3 -m pip install -q --break-system-packages \(quote(pip)) >/dev/null 2>&1; }"
            }
            lines.append("if ( \(attempt) ); then echo \"__3012_NEED_OK__ \"\(label); else echo \"__3012_NEED_FAIL__ \"\(label); fi")
        }
        return lines.joined(separator: "\n")
    }
}
