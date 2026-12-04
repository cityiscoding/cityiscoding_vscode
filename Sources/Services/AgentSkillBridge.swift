import Foundation

/// The agent CLIs that find SKILL.md folders by themselves. The app's own agent (every API model, and Codex, Copilot
/// and Cursor when they run from the agent panel) gets every skill through its prompt instead.
public enum SkillAgent: String, CaseIterable, Codable, Hashable {
    case claudeCode, codex, copilot, cursor

    public var title: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .copilot: return "Copilot"
        case .cursor: return "Cursor"
        }
    }
}

/// Where each agent CLI looks for skills, and how one skill is made visible to all of them.
/// Folders, as documented on 2026-12-04:
/// - Claude Code: project `.claude/skills`; personal `~/.claude/skills`, or `$CLAUDE_CONFIG_DIR/skills` when that is
///   set (code.claude.com/docs/en/claude-directory). It does not read `.agents/skills`.
/// - Codex: `.agents/skills` from the working folder up to the repository root, and `$HOME/.agents/skills`
///   (developers.openai.com/codex/skills).
/// - Copilot CLI: `.github/skills`, `.claude/skills`, `.agents/skills`; `~/.copilot/skills`, `~/.agents/skills`
///   (docs.github.com, Copilot CLI "Adding agent skills").
/// - Cursor: `.agents/skills`, `.cursor/skills`, `.claude/skills`, `.codex/skills`, and the same folders under `~`
///   (cursor.com/docs/skills).
/// In the terminal VM the agent panel runs Claude Code with `CLAUDE_CONFIG_DIR` on the VM disk
/// (`/var/lib/cityiscoding-home/.claude`, one folder per extra account), and an extra Cursor account moves `HOME`:
/// none of those see the shared `~` folders unless the skills are linked there, which `script` does.
enum AgentSkillBridge {
    /// Project folders (relative to the project root) and the agents that read each one by themselves.
    static let projectFolders: [(path: String, readers: [SkillAgent])] = [
        (".claude/skills", [.claudeCode, .copilot, .cursor]),
        (".agents/skills", [.codex, .copilot, .cursor]),
        (".github/skills", [.copilot]),
        (".cursor/skills", [.cursor]),
        (".codex/skills", [.cursor])
    ]

    /// Personal folders (relative to the VM home, the iPhone's Files › Cityiscoding › root) and their readers before
    /// `script` links them everywhere.
    static let homeFolders: [(path: String, readers: [SkillAgent])] = [
        (".agents/skills", [.codex, .copilot, .cursor]),
        (".claude/skills", [.claudeCode, .cursor]),
        (".copilot/skills", [.copilot]),
        (".cursor/skills", [.cursor]),
        (".codex/skills", [.cursor])
    ]

    /// The VM disk folder of the agent CLIs' own configuration (AgentAccountStorage, ClaudeCodeSSHService).
    static let vmData = "/var/lib/cityiscoding-home"

    /// POSIX sh for the terminal VM (busybox ash, dash, bash). Every personal skill, wherever the app or an agent
    /// put it, is linked into each folder Claude Code, Codex, Copilot and Cursor read, for every account:
    /// 1. links whose skill is gone are removed (only links pointing into these skill folders);
    /// 2. a skill an agent saved on the VM disk (Claude Code's `$CLAUDE_CONFIG_DIR/skills`, an account's folder)
    ///    moves into the shared `~/.agents/skills`, and a link stays where it was, so the iPhone app sees it too;
    /// 3. each folder gets a link for every skill it lacks. A name already taken there is left alone, and a real
    ///    folder is never replaced. Links on the shared home are relative, so they also work on the iPhone.
    /// Prints `SKILLBRIDGE <linked> <adopted> <pruned> <skills in ~/.agents/skills>`.
    static func script(vmData: String = vmData) -> String {
        """
        H=${HOME:-/root}; V=\(vmData); C="$H/.agents/skills"
        linked=0; adopted=0; pruned=0
        mkdir -p "$C" 2>/dev/null
        prune() {
          [ -d "$1" ] || return 0
          for p in "$1"/*; do
            [ -L "$p" ] && [ ! -e "$p" ] || continue
            case $(readlink "$p") in
              "$H"/.*/skills/*|../../.*/skills/*|"$V"/*) rm -f "$p" && pruned=$((pruned + 1)) ;;
            esac
          done
        }
        adopt() {
          [ -d "$1" ] || return 0
          for s in "$1"/*; do
            [ -d "$s" ] && [ ! -L "$s" ] && [ -f "$s/SKILL.md" ] || continue
            n=${s##*/}
            case $n in .*) continue ;; esac
            if [ -e "$C/$n" ] || [ -L "$C/$n" ]; then continue; fi
            if cp -R "$s" "$C/.$n.adopt" 2>/dev/null && mv "$C/.$n.adopt" "$C/$n" && rm -rf "$s"; then
              ln -s "$C/$n" "$s" && adopted=$((adopted + 1))
            else
              rm -rf "$C/.$n.adopt"
            fi
          done
        }
        link_into() {
          dest=$1; shared=$2
          [ -d "$dest" ] || mkdir -p "$dest" 2>/dev/null || return 0
          for src in "$H/.cityiscoding/skills" "$C" "$H/.claude/skills" "$H/.copilot/skills" "$H/.cursor/skills" "$H/.codex/skills"; do
            [ "$src" = "$dest" ] && continue
            [ -d "$src" ] || continue
            for s in "$src"/*; do
              [ -f "$s/SKILL.md" ] || continue
              n=${s##*/}
              case $n in .*) continue ;; esac
              if [ -e "$dest/$n" ] || [ -L "$dest/$n" ]; then continue; fi
              t=$(readlink -f "$s" 2>/dev/null); [ -n "$t" ] || t=$s
              case $t in "$dest"/*) continue ;; esac
              if [ "$shared" = 1 ]; then
                case $t in "$H"/*/*/*) t="../../${t#"$H"/}" ;; esac
              fi
              ln -s "$t" "$dest/$n" 2>/dev/null && linked=$((linked + 1))
            done
          done
        }
        for d in "$C" "$H/.claude/skills" "$V/.claude/skills" "$V"/accounts/claude-*/skills "$V"/accounts/cursor-*/.agents/skills; do
          prune "$d"
        done
        for d in "$V/.claude/skills" "$V"/accounts/*/skills "$V"/accounts/cursor-*/.agents/skills "$V"/accounts/cursor-*/.cursor/skills; do
          adopt "$d"
        done
        link_into "$C" 1
        [ -d "$H/.claude" ] && link_into "$H/.claude/skills" 1
        [ -d "$V/.claude" ] && link_into "$V/.claude/skills" 0
        for a in "$V"/accounts/claude-*; do [ -d "$a" ] && link_into "$a/skills" 0; done
        for a in "$V"/accounts/cursor-*; do [ -d "$a" ] && link_into "$a/.agents/skills" 0; done
        total=0
        for s in "$C"/*; do [ -f "$s/SKILL.md" ] && total=$((total + 1)); done
        echo "SKILLBRIDGE $linked $adopted $pruned $total"
        """
    }

    /// Reads `SKILLBRIDGE linked adopted pruned total` from the script's output.
    static func parse(_ output: String) -> (linked: Int, adopted: Int, pruned: Int, total: Int)? {
        guard let line = output.split(whereSeparator: { $0.isNewline }).last(where: { $0.hasPrefix("SKILLBRIDGE ") }) else {
            return nil
        }
        let numbers = line.split(separator: " ").dropFirst().compactMap { Int($0) }
        guard numbers.count == 4 else { return nil }
        return (numbers[0], numbers[1], numbers[2], numbers[3])
    }

    /// Makes a project skill visible to every agent CLI, the way `npx skills add` lays it out: the real folder stays
    /// where it is, and `.agents/skills/<name>` (Codex, Copilot, Cursor) and `.claude/skills/<name>` (Claude Code)
    /// point to it with relative links. A name already taken there, even by a broken link, is left alone.
    /// Returns the links made, relative to the project.
    @discardableResult
    static func linkProjectSkill(_ folder: URL, projectRoot: URL, fileManager fm: FileManager = .default) -> [String] {
        let name = folder.lastPathComponent
        guard !name.isEmpty, !name.hasPrefix(".") else { return [] }
        let rootPath = projectRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let realPath = folder.resolvingSymlinksInPath().standardizedFileURL.path
        guard realPath.hasPrefix(rootPath + "/") else { return [] }
        let relative = String(realPath.dropFirst(rootPath.count + 1))
        var made: [String] = []
        for dir in [".agents/skills", ".claude/skills"] where relative != dir + "/" + name {
            let base = projectRoot.appendingPathComponent(dir, isDirectory: true)
            let link = base.appendingPathComponent(name)
            // attributesOfItem does not follow the last link: a broken link also counts as taken.
            if (try? fm.attributesOfItem(atPath: link.path)) != nil { continue }
            try? fm.createDirectory(at: base, withIntermediateDirectories: true)
            // Both folders are two levels below the project root.
            if (try? fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../../" + relative)) != nil {
                made.append(dir + "/" + name)
            }
        }
        return made
    }
}
