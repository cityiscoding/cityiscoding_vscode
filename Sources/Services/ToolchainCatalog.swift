import Foundation

/// How much of the toolchain is kept installed in Alpine.
public enum AlpineProvisionProfile: String, CaseIterable, Identifiable {
    case minimal
    case recommended
    case full

    public var id: String { rawValue }

    public var rank: Int {
        switch self {
        case .minimal: return 0
        case .recommended: return 1
        case .full: return 2
        }
    }

    public var viTitle: String {
        switch self {
        case .minimal: return "Gọn"
        case .recommended: return "Cân bằng"
        case .full: return "Đầy đủ"
        }
    }

    public var enTitle: String {
        switch self {
        case .minimal: return "Lean"
        case .recommended: return "Balanced"
        case .full: return "Full"
        }
    }
}

/// The package manager and package names of the system the toolchain is installed on.
public enum ToolchainSystem: String {
    case alpine
    case debian
    case ubuntu
    case openwrt
    case void

    public init(family: LinuxDistro.Family) {
        switch family {
        case .alpine: self = .alpine
        case .debian: self = .debian
        case .ubuntu: self = .ubuntu
        case .openwrt: self = .openwrt
        case .void: self = .void
        }
    }

    public var usesApt: Bool { self == .debian || self == .ubuntu }
    /// The install job's package-manager branch (`ToolchainJob`).
    var manager: String {
        switch self {
        case .alpine, .openwrt: return "apk"
        case .debian, .ubuntu: return "apt"
        case .void: return "xbps"
        }
    }
    /// OpenWrt packages no Node.js.
    public var hasNode: Bool { self != .openwrt }
}

/// A set of packages that give an AI coding agent one capability (a language, a build tool...), already resolved to
/// the names of one system.
public struct AlpineToolGroup: Identifiable, Hashable {
    public let id: String
    public let viTitle: String
    public let enTitle: String
    public let packages: [String]
    public let minProfile: AlpineProvisionProfile
}

/// Which packages each tool group needs on each system. Names were checked against the arm64 package indexes of
/// Alpine 3.24 (main + community), Debian 13, Ubuntu 24.04 (main + universe) and OpenWrt 25.12 (aarch64_generic, all
/// feeds): a name a system does not have is left out of its list instead of failing a transaction. Void's lists use
/// its usual xbps names but were not checked against its index (its mirrors were unreachable when they were written).
/// A missing name is reported by the install job as unavailable and the rest is installed.
public enum ToolchainCatalog {
    struct Definition {
        let id: String
        let viTitle: String
        let enTitle: String
        let minProfile: AlpineProvisionProfile
        let alpine: [String]
        let debian: [String]
        /// nil: same as `debian`.
        var ubuntu: [String]? = nil
        var openwrt: [String] = []
        var void: [String] = []

        func packages(for system: ToolchainSystem) -> [String] {
            switch system {
            case .alpine: return alpine
            case .debian: return debian
            case .ubuntu: return ubuntu ?? debian
            case .openwrt: return openwrt
            case .void: return void
            }
        }
    }

    /// Ordered so the most useful tools arrive first; heavy toolchains come last. "Gọn" (minimal) stops after `node`:
    /// clang, gdb and cmake moved to "Cân bằng" because pulling LLVM through an emulated CPU right after the first boot
    /// kept a fresh VM busy for a long time.
    static let definitions: [Definition] = [
        Definition(id: "base", viTitle: "Công cụ nền (git, curl, ripgrep, jq, vim…)", enTitle: "Base tools (git, curl, ripgrep, jq, vim…)",
                   minProfile: .minimal,
                   alpine: ["bash", "coreutils", "findutils", "grep", "sed", "gawk", "diffutils", "patch", "less", "tar", "gzip",
                            "bzip2", "xz", "zip", "unzip", "curl", "wget", "ca-certificates", "openssl", "git", "openssh-client",
                            "rsync", "jq", "ripgrep", "fd", "tree", "file", "nano", "vim", "sqlite", "make", "bind-tools", "tzdata",
                            "tmux", "socat", "util-linux-misc"],
                   // coreutils, findutils, grep, sed, diffutils, tar, gzip and util-linux are essential on Debian and Ubuntu.
                   debian: ["bash", "gawk", "patch", "less", "bzip2", "xz-utils", "zip", "unzip", "curl", "wget", "ca-certificates",
                            "openssl", "git", "openssh-client", "rsync", "jq", "ripgrep", "fd-find", "tree", "file", "nano", "vim",
                            "sqlite3", "make", "bind9-dnsutils", "tzdata", "tmux", "socat", "sudo", "procps", "psmisc", "lsof",
                            "iproute2", "iputils-ping"],
                   openwrt: ["bash", "coreutils", "findutils", "grep", "sed", "gawk", "diffutils", "patch", "less", "tar", "gzip",
                             "bzip2", "xz", "unzip", "curl", "wget-ssl", "ca-certificates", "openssl-util", "git", "git-http",
                             "openssh-client", "rsync", "jq", "ripgrep", "tree", "file", "nano", "vim", "sqlite3-cli", "make",
                             "bind-dig", "zoneinfo-core", "tmux", "socat", "sudo", "procps-ng-ps", "psmisc", "lsof", "iputils-ping"],
                   void: ["bash", "coreutils", "findutils", "grep", "sed", "gawk", "diffutils", "patch", "less", "tar", "gzip",
                          "bzip2", "xz", "zip", "unzip", "curl", "wget", "ca-certificates", "openssl", "git", "openssh", "rsync",
                          "jq", "ripgrep", "fd", "tree", "file", "nano", "vim", "sqlite", "make", "bind-utils", "tzdata", "tmux",
                          "socat", "sudo", "procps-ng", "psmisc", "lsof", "iproute2", "iputils"]),
        Definition(id: "python", viTitle: "Python 3 + pip + pytest", enTitle: "Python 3 + pip + pytest",
                   minProfile: .minimal,
                   alpine: ["python3", "py3-pip", "python3-dev", "py3-setuptools", "py3-wheel", "py3-virtualenv",
                            "libffi-dev", "openssl-dev", "py3-pytest", "py3-requests", "py3-yaml"],
                   debian: ["python3", "python3-pip", "python3-dev", "python3-setuptools", "python3-wheel", "python3-venv",
                            "libffi-dev", "libssl-dev", "python3-pytest", "python3-requests", "python3-yaml"],
                   openwrt: ["python3", "python3-pip", "python3-dev", "python3-setuptools", "python3-venv", "python3-pytest",
                             "python3-requests", "python3-yaml"],
                   void: ["python3", "python3-pip", "python3-devel", "python3-setuptools", "python3-wheel", "python3-virtualenv",
                          "libffi-devel", "openssl-devel", "python3-pytest", "python3-requests", "python3-yaml"]),
        Definition(id: "build", viTitle: "Biên dịch C / C++ (gcc, g++, make)", enTitle: "C / C++ compiler (gcc, g++, make)",
                   minProfile: .minimal,
                   alpine: ["build-base", "pkgconf", "linux-headers"],
                   debian: ["build-essential", "pkg-config", "linux-libc-dev"],
                   openwrt: ["gcc", "binutils", "make", "pkgconf"],
                   void: ["base-devel", "pkgconf", "kernel-libc-headers"]),
        // `node` itself is handled by AlpineNodeCompat (Alpine) and cityiscoding-node-lts (official Node.js 22 with
        // npm, yarn and typescript on Debian / Ubuntu); only what sits on top of it on Alpine is listed here.
        Definition(id: "node", viTitle: "Node.js + npm + yarn", enTitle: "Node.js + npm + yarn",
                   minProfile: .minimal,
                   // nodejs-dev: headers for native modules, so node-gyp does not download them each time.
                   alpine: ["npm", "yarn", "nodejs-dev"],
                   debian: [],
                   void: ["nodejs", "yarn"]),
        Definition(id: "cpp", viTitle: "C / C++ nâng cao (clang, cmake, gdb)", enTitle: "C / C++ extras (clang, cmake, gdb)",
                   minProfile: .recommended,
                   alpine: ["cmake", "samurai", "autoconf", "automake", "libtool", "bison", "flex", "gdb", "clang", "lld"],
                   debian: ["cmake", "ninja-build", "autoconf", "automake", "libtool", "bison", "flex", "gdb", "clang", "lld"],
                   openwrt: ["autoconf", "automake", "bison", "flex", "gdb"],
                   void: ["cmake", "ninja", "autoconf", "automake", "libtool", "bison", "flex", "gdb", "clang", "lld"]),
        Definition(id: "go", viTitle: "Go", enTitle: "Go",
                   minProfile: .recommended,
                   alpine: ["go"],
                   debian: ["golang-go"],
                   void: ["go"]),
        Definition(id: "ruby", viTitle: "Ruby + Bundler", enTitle: "Ruby + Bundler",
                   minProfile: .recommended,
                   alpine: ["ruby", "ruby-dev", "ruby-bundler"],
                   debian: ["ruby", "ruby-dev", "ruby-bundler"],
                   openwrt: ["ruby", "ruby-dev", "ruby-bundler"],
                   void: ["ruby", "ruby-devel"]),
        Definition(id: "php", viTitle: "PHP 8", enTitle: "PHP 8",
                   minProfile: .recommended,
                   alpine: ["php83", "php83-phar", "php83-mbstring", "php83-openssl", "php83-curl", "php83-tokenizer",
                            "php83-xml", "php83-dom", "php83-iconv", "php83-ctype"],
                   // phar, openssl, tokenizer, iconv and ctype are built into Debian's php-cli.
                   debian: ["php-cli", "php-mbstring", "php-curl", "php-xml"],
                   openwrt: ["php8-cli", "php8-mod-mbstring", "php8-mod-curl"],
                   void: ["php"]),
        Definition(id: "scripting", viTitle: "Lua + Perl", enTitle: "Lua + Perl",
                   minProfile: .recommended,
                   alpine: ["lua5.4", "perl"],
                   debian: ["lua5.4", "perl"],
                   openwrt: ["lua5.4", "perl"],
                   void: ["lua54", "perl"]),
        // ruff is not packaged by Debian 13 or Ubuntu 24.04 (pip installs it); typescript comes with the official Node.
        Definition(id: "devtools", viTitle: "Linter / formatter (shellcheck, shfmt, clang-format, ruff…)", enTitle: "Linters / formatters (shellcheck, shfmt, clang-format, ruff…)",
                   minProfile: .recommended,
                   alpine: ["shellcheck", "shfmt", "clang-extra-tools", "cppcheck", "ctags", "editorconfig", "ruff",
                            "py3-flake8", "py3-mypy", "typescript"],
                   debian: ["shellcheck", "shfmt", "clang-format", "clang-tidy", "cppcheck", "universal-ctags", "editorconfig",
                            "flake8", "mypy"],
                   void: ["shellcheck", "shfmt", "clang-tools-extra", "cppcheck", "universal-ctags", "ruff", "python3-flake8",
                          "mypy"]),
        Definition(id: "rust", viTitle: "Rust + Cargo", enTitle: "Rust + Cargo",
                   minProfile: .full,
                   alpine: ["rust", "cargo"],
                   debian: ["rustc", "cargo"],
                   void: ["rust", "cargo"]),
        Definition(id: "java", viTitle: "Java (OpenJDK) + Maven", enTitle: "Java (OpenJDK) + Maven",
                   minProfile: .full,
                   alpine: ["openjdk17-jdk", "maven"],
                   debian: ["default-jdk-headless", "maven"],
                   void: ["openjdk17", "apache-maven"]),
        Definition(id: "more", viTitle: "Ngôn ngữ khác (OCaml, Elixir, Nim)", enTitle: "More languages (OCaml, Elixir, Nim)",
                   minProfile: .full,
                   alpine: ["ocaml", "elixir", "nim"],
                   // Debian 13 has no nim.
                   debian: ["ocaml", "elixir"],
                   ubuntu: ["ocaml", "elixir", "nim"],
                   void: ["ocaml", "elixir", "nim"]),
    ]

    /// The groups of `profile` (and every lighter profile) with the package names of `system`.
    public static func groups(for system: ToolchainSystem, profile: AlpineProvisionProfile) -> [AlpineToolGroup] {
        definitions.filter { $0.minProfile.rank <= profile.rank }.map {
            AlpineToolGroup(id: $0.id, viTitle: $0.viTitle, enTitle: $0.enTitle, packages: $0.packages(for: system),
                            minProfile: $0.minProfile)
        }
    }

    /// Packages that pull in Alpine's `nodejs` as a dependency: held back while Node itself does not run.
    public static let nodeDependentPackages: Set<String> = ["npm", "yarn", "nodejs-dev", "typescript"]
}

/// One package transaction run as a job inside the guest: started detached (`nohup`), so a dropped SSH connection,
/// the app going to the background or a slow emulated CPU never cut an install short or report it as failed. The app
/// follows its log and reads `result` when `done` appears.
public enum ToolchainJob {
    public static let directory = "/var/lib/3012/toolchain"
    /// Process name of the detached job, so a launch can tell its own job from a recycled PID.
    static let processTag = "cityiscoding-toolchain"

    public enum Status: String {
        case ok
        /// The package mirrors could not be reached from inside the VM.
        case network
        case failed
    }

    public struct Outcome: Equatable {
        public var status: Status
        public var unavailable: [String]
        /// The package manager's own error line (or the last line it printed).
        public var error: String
        public var exitCode: Int?
    }

    /// The job: installs `packages` with the system's package manager, reports names the system does not have instead
    /// of failing on them, and writes `result` (status, unavailable names, error line) for the app.
    public static func script(system: ToolchainSystem, packages: [String], lowPriority: Bool) -> String {
        let names = packages.filter { $0.allSatisfy { $0.isLetter || $0.isNumber || "+-._".contains($0) } }
        return """
        #!/bin/sh
        # cityiscoding-toolchain v1 (\(system.rawValue))
        D=${A3012_TOOLCHAIN_DIR:-\(directory)}
        SYS=\(system.manager)
        PKGS='\(names.joined(separator: " "))'
        LOW=\(lowPriority ? 1 : 0)

        """ + jobBody
    }

    private static let jobBody = #"""
    export DEBIAN_FRONTEND=noninteractive LC_ALL=C NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l
    mkdir -p "$D"
    OUT=$D/step.out
    RUN=
    [ "$LOW" = 1 ] && command -v nice >/dev/null 2>&1 && RUN="nice -n 19"
    status=ok; unavailable=; error=
    say() { echo "Cityiscoding: $*"; }
    # Streams one command to the log (stdout) and keeps a copy to read its errors from; returns its exit code.
    step() {
      { "$@" 2>&1; echo $? > "$D/step.rc"; } | tee "$OUT"
      return "$(cat "$D/step.rc" 2>/dev/null || echo 1)"
    }
    # Only the package manager's error and warning lines say whether the mirrors were unreachable: progress lines name
    # packages such as bind9-dnsutils, which must not read as a DNS problem.
    net_error() {
      grep -E '^(E:|Err:|W:|ERROR|WARNING)' "$1" 2>/dev/null |
        grep -qiE 'temporary (error|failure)|network (error|is unreachable)|could not resolve|failed to fetch|unable to connect|connection (timed out|refused|reset|failed)|no route to host|dns lookup|resolving|operation timed out|could not connect'
    }
    first_error() {
      line=$(grep -E '^(E:|ERROR)' "$1" 2>/dev/null | head -n 1)
      [ -n "$line" ] || line=$(grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1)
      printf '%s' "$line" | tr -d '\r' | cut -c1-240
    }
    # $1 without the names in $2.
    without() {
      kept=
      for p in $1; do case " $2 " in *" $p "*) ;; *) kept="$kept $p" ;; esac; done
      echo $kept
    }
    fail_step() {
      if net_error "$OUT"; then status=network; else status=failed; fi
      error=$(first_error "$OUT")
    }

    if [ "$SYS" = apk ]; then
      # --no-cache downloaded both indexes again for every call; keep them and refresh at most every 6 hours (OpenWrt
      # keeps them in RAM, so a reboot refreshes them).
      [ -n "$(find /var/cache/apk /etc/apk/cache /lib/apk/db -name 'APKINDEX*' -mmin -360 2>/dev/null | head -n 1)" ] ||
        step $RUN apk --wait 300 update
      n=0
      while [ -n "$PKGS" ] && [ $n -lt 6 ]; do
        n=$((n + 1))
        step $RUN apk --wait 300 add --no-progress $PKGS && break
        # "  foo (no such package):" — skip the names this release does not have and install the rest.
        miss=$(sed -n 's/^[[:space:]]*\([^[:space:]]*\) (no such package).*/\1/p' "$OUT" | sort -u | tr '\n' ' ')
        miss=$(without "$miss" "")
        if [ -n "$miss" ]; then
          unavailable="$unavailable $miss"
          PKGS=$(without "$PKGS" "$miss")
          continue
        fi
        fail_step
        break
      done
    elif [ "$SYS" = xbps ]; then
      n=0
      while [ -n "$PKGS" ] && [ $n -lt 6 ]; do
        n=$((n + 1))
        step $RUN xbps-install -Sy $PKGS && break
        # "ERROR: Package 'foo' not found in repository pool." — skip the names Void does not have and install the rest.
        miss=$(sed -n "s/^.*Package '\([^']*\)' not found in repository pool.*/\1/p" "$OUT" | sort -u | tr '\n' ' ')
        miss=$(without "$miss" "")
        if [ -n "$miss" ]; then
          unavailable="$unavailable $miss"
          PKGS=$(without "$PKGS" "$miss")
          continue
        fi
        fail_step
        break
      done
    else
      APT="apt-get -y -o DPkg::Lock::Timeout=900 -o Dpkg::Use-Pty=0 -o Acquire::Retries=3"
      LISTS=${A3012_APT_LISTS:-/var/lib/apt/lists}
      HEAL=${A3012_APT_HEAL:-/usr/local/sbin/cityiscoding-apt-heal}
      lists() { ls "$LISTS"/*_Packages* >/dev/null 2>&1; }
      update() {
        say "cập nhật danh sách gói / updating package lists"
        if [ -x "$HEAL" ]; then step $RUN "$HEAL"
        else step $RUN $APT update; fi
      }
      # A setup cut short (app closed, VM stopped) leaves dpkg half configured, and then every install fails.
      step $RUN dpkg --configure -a
      STAMP=${A3012_APT_STAMP:-/var/lib/apt/3012-updated}
      fresh=
      if [ ! -e "$STAMP" ] || [ -n "$(find "$STAMP" -mmin +360 2>/dev/null)" ] || ! lists; then
        if update; then touch "$STAMP"; fresh=1; elif ! lists; then fail_step; PKGS=; fi
      fi
      # Names this release does not have are reported, not failed on (one apt-cache call for all of them).
      if [ -n "$PKGS" ]; then
        have=$(apt-cache policy $PKGS 2>/dev/null |
          awk '/^[^ ].*:$/ { name = substr($0, 1, length($0) - 1) } /^  Candidate:/ && $2 != "(none)" { print name }' | tr '\n' ' ')
        for p in $PKGS; do
          case " $have " in *" $p "*) ;; *) unavailable="$unavailable $p" ;; esac
        done
        PKGS=$(without "$PKGS" "$unavailable")
      fi
      if [ -n "$PKGS" ] && ! step $RUN $APT install --no-install-recommends $PKGS; then
        # Lists from earlier may name versions the mirrors have replaced: update once and try again.
        if [ -z "$fresh" ] && update; then
          touch "$STAMP"
          step $RUN $APT install --no-install-recommends $PKGS || fail_step
        else
          fail_step
        fi
      fi
    fi
    unavailable=$(echo $unavailable)
    [ -n "$unavailable" ] && say "không có trên hệ thống này / not available here: $unavailable"
    { echo "status=$status"; echo "unavailable=$unavailable"; echo "error=$error"; } > "$D/result.tmp" && mv "$D/result.tmp" "$D/result"
    [ "$status" = ok ]
    """#

    /// Starts `job` detached, or reports that an earlier job is still running (it is then waited for, not doubled).
    /// Prints `tc-started` or `tc-joined`.
    public static func launchScript(job: String, directory: String = ToolchainJob.directory) -> String {
        let encoded = Data(job.utf8).base64EncodedString()
        return """
        D=\(directory); mkdir -p "$D" || { echo tc-nodir; exit 1; }
        P=$(cat "$D/pid" 2>/dev/null)
        if [ -n "$P" ] && kill -0 "$P" 2>/dev/null && grep -qa \(processTag) "/proc/$P/cmdline" 2>/dev/null; then
          echo tc-joined
        else
          printf %s '\(encoded)' | base64 -d > "$D/job.sh" || { echo tc-write-failed; exit 1; }
          rm -f "$D/done" "$D/result"; : > "$D/log"
          A3012_TOOLCHAIN_DIR="$D" nohup sh -c 'sh "$A3012_TOOLCHAIN_DIR/job.sh" > "$A3012_TOOLCHAIN_DIR/log" 2>&1; echo $? > "$A3012_TOOLCHAIN_DIR/done"' \(processTag) </dev/null >/dev/null 2>&1 &
          echo $! > "$D/pid"
          echo tc-started
        fi
        """
    }

    /// One look at the running job: exit code once finished, whether it is alive, the result file, and the log bytes
    /// from `offset` on (at most `chunk`), with the offset to ask from next time. Liveness is read before `done`: the
    /// job writes `done` before it exits, so "not alive and no `done`" can only mean it was killed.
    public static func pollScript(offset: Int, chunk: Int = 65536, directory: String = ToolchainJob.directory) -> String {
        """
        D=\(directory); O=\(max(offset, 0))
        P=$(cat "$D/pid" 2>/dev/null); if [ -n "$P" ] && kill -0 "$P" 2>/dev/null; then echo __ALIVE; fi
        printf '__DONE:%s\\n' "$(cat "$D/done" 2>/dev/null)"
        S=$(wc -c < "$D/log" 2>/dev/null || echo 0); S=$((S + 0))
        [ "$S" -lt "$O" ] && O=0
        N=$((S - O)); [ "$N" -gt \(chunk) ] && N=\(chunk)
        echo "__NEXT:$((O + N))"
        echo __RESULT; cat "$D/result" 2>/dev/null
        echo __LOG; tail -c +$((O + 1)) "$D/log" 2>/dev/null | head -c "$N"; printf '\\n__TC_END__'
        """
    }

    public struct Poll: Equatable {
        public var exitCode: Int?
        public var alive: Bool
        public var next: Int
        public var result: String
        public var log: String
    }

    /// nil when the text is not the whole answer of `pollScript` (connection lost half way). The log chunk sits between
    /// `__LOG` and the closing `__TC_END__`: VMGuestSSH.run trims newlines at both ends of an answer, so without the
    /// closing marker an empty chunk (apt quiet for a moment, or the job just finished) lost the line break after
    /// `__LOG`, the answer did not parse, and the install looked like a lost connection that never finished.
    public static func parsePoll(_ text: String) -> Poll? {
        guard let end = text.range(of: "__TC_END__", options: .backwards),
              let resultRange = text.range(of: "__RESULT\n"),
              let logRange = text.range(of: "__LOG\n", range: resultRange.upperBound..<end.lowerBound),
              let nextRange = text.range(of: "__NEXT:") else { return nil }
        let head = String(text[..<resultRange.lowerBound])
        let doneLine = head.components(separatedBy: "\n").first { $0.hasPrefix("__DONE:") }
        let exitCode = doneLine.flatMap { Int($0.dropFirst("__DONE:".count).trimmingCharacters(in: .whitespaces)) }
        let next = Int(text[nextRange.upperBound...].prefix { $0.isNumber }) ?? 0
        return Poll(exitCode: exitCode, alive: head.contains("__ALIVE"), next: next,
                    result: String(text[resultRange.upperBound..<logRange.lowerBound]),
                    log: String(String(text[logRange.upperBound..<end.lowerBound]).dropLast()))
    }

    /// The job's `result` file; a job that ended without one failed with `exitCode`.
    public static func parseResult(_ text: String, exitCode: Int?, logTail: String = "") -> Outcome {
        var fields: [String: String] = [:]
        for line in text.components(separatedBy: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            fields[String(line[..<equals])] = String(line[line.index(after: equals)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let unavailable = (fields["unavailable"] ?? "").split(separator: " ").map(String.init)
        guard let raw = fields["status"], let status = Status(rawValue: raw) else {
            return Outcome(status: .failed, unavailable: unavailable, error: lastLine(of: logTail), exitCode: exitCode)
        }
        return Outcome(status: status, unavailable: unavailable, error: fields["error"] ?? "", exitCode: exitCode)
    }

    /// The last non-empty line of `text`, shortened for one line of UI.
    public static func lastLine(of text: String) -> String {
        let line = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty } ?? ""
        return String(line.prefix(200))
    }
}
