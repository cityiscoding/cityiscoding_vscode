import Foundation

/// The part of graphify's code graph (`graphify-out/graph.json`) that matters for one request, read on the device:
/// the nodes whose names match the request and their direct neighbours, with file and line. The agent then opens only
/// those places instead of being sent whole files or grepping, which is what saves tokens.
/// The same idea as `graphify query`, without a round trip to the terminal VM.
public enum GraphContext {
    public struct Node {
        let label: String
        let file: String
        let location: String
        let tokens: Set<String>
    }

    public final class Graph {
        let nodes: [String: Node]
        /// Node id → (neighbour id, relation, outgoing).
        let neighbours: [String: [(String, String, Bool)]]

        init(nodes: [String: Node], neighbours: [String: [(String, String, Bool)]]) {
            self.nodes = nodes
            self.neighbours = neighbours
        }

        public var nodeCount: Int { nodes.count }
    }

    /// Parses graph.json (networkx node-link: `nodes` + `links`, or `edges`). nil when it is not a graph.
    public static func load(_ data: Data) -> Graph? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawNodes = object["nodes"] as? [[String: Any]] else { return nil }
        var nodes: [String: Node] = [:]
        for raw in rawNodes {
            guard let id = raw["id"] as? String else { continue }
            let label = raw["label"] as? String ?? id
            let file = raw["source_file"] as? String ?? ""
            let location = raw["source_location"] as? String ?? ""
            let stem = ((file as NSString).lastPathComponent as NSString).deletingPathExtension
            nodes[id] = Node(label: label, file: file, location: location, tokens: Set(tokens(label + " " + stem)))
        }
        var neighbours: [String: [(String, String, Bool)]] = [:]
        for raw in (object["links"] as? [[String: Any]]) ?? (object["edges"] as? [[String: Any]]) ?? [] {
            guard let source = raw["source"] as? String, let target = raw["target"] as? String,
                  nodes[source] != nil, nodes[target] != nil, source != target else { continue }
            let relation = raw["relation"] as? String ?? "related"
            neighbours[source, default: []].append((target, relation, true))
            neighbours[target, default: []].append((source, relation, false))
        }
        return Graph(nodes: nodes, neighbours: neighbours)
    }

    static let stopWords: Set<String> = [
        "the", "and", "for", "with", "this", "that", "from", "into", "you", "your", "are", "was", "will", "can", "use",
        "how", "what", "why", "does", "add", "fix", "make", "file", "code", "function", "please",
        "của", "và", "cho", "các", "những", "này", "một", "là", "có", "không", "được", "trong", "với", "để", "khi",
        "hãy", "giúp", "tôi", "mình", "bạn", "thì", "nào", "như", "làm", "sửa", "thêm", "lỗi"
    ]

    /// Lower-case words of `text`, camelCase and snake_case split, stop words and 1–2 letter words dropped.
    static func tokens(_ text: String) -> [String] {
        var spaced = ""
        var previousLower = false
        for ch in text {
            if ch.isUppercase && previousLower { spaced.append(" ") }
            spaced.append(ch.isLetter || ch.isNumber ? ch : " ")
            previousLower = ch.isLowercase || ch.isNumber
        }
        return spaced.lowercased().split(separator: " ").map(String.init).filter { $0.count >= 3 && !stopWords.contains($0) }
    }

    /// Standard-library types: a link to one says nothing about the project.
    static let commonTypes: Set<String> = [
        "String", "Int", "Int32", "Int64", "UInt8", "UInt64", "Bool", "Double", "Float", "CGFloat", "Data", "URL", "Date",
        "UUID", "Array", "Dictionary", "Set", "Any", "AnyObject", "Void", "Error", "Character", "Optional", "Never",
        "TimeInterval", "NSString", "NSRange", "str", "int", "bool", "float", "dict", "list", "object", "string",
        "number", "boolean", "void", "any", "None", "Promise"
    ]
    /// Links that say most about how code fits together come first.
    static let relationOrder: [String: Int] = ["calls": 0, "method": 1, "inherits": 1, "implements": 1, "contains": 2, "imports": 3]

    /// A project symbol: it has a source file and is not a standard type.
    static func isProjectNode(_ node: Node) -> Bool { !node.file.isEmpty && !commonTypes.contains(node.label) }

    /// Up to `seeds` best-matching nodes and their neighbours as lines for a prompt, at most `maxChars`.
    public static func query(_ graph: Graph, prompt: String, seeds: Int = 6, maxChars: Int = 2400) -> String {
        let wanted = Set(tokens(prompt))
        guard !wanted.isEmpty else { return "" }
        let scored = graph.nodes.compactMap { id, node -> (String, Int, Int)? in
            guard isProjectNode(node) else { return nil }
            let hits = node.tokens.intersection(wanted).count
            return hits == 0 ? nil : (id, hits, graph.neighbours[id]?.count ?? 0)
        }
        // Most matched words first, then the better connected node (a type over one of its members).
        let picked = scored.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : ($0.2 != $1.2 ? $0.2 > $1.2 : $0.0 < $1.0) }.prefix(seeds)
        guard !picked.isEmpty else { return "" }
        func place(_ node: Node) -> String {
            let location = node.location.isEmpty ? "" : " " + node.location
            return node.file.isEmpty ? "" : " [\(node.file)\(location)]"
        }
        var lines: [String] = []
        var used = 0
        for (id, _, _) in picked {
            guard let node = graph.nodes[id] else { continue }
            var block = ["• \(node.label)\(place(node))"]
            func rank(_ link: (String, String, Bool)) -> (Int, String) {
                (relationOrder[link.1] ?? 4, graph.nodes[link.0]?.label ?? "")
            }
            let links = (graph.neighbours[id] ?? []).filter { graph.nodes[$0.0].map(isProjectNode) ?? false }
                .sorted { rank($0) < rank($1) }
            for (other, relation, outgoing) in links.prefix(8) {
                guard let neighbour = graph.nodes[other] else { continue }
                block.append(outgoing ? "    --\(relation)--> \(neighbour.label)\(place(neighbour))"
                                      : "    <--\(relation)-- \(neighbour.label)\(place(neighbour))")
            }
            let text = block.joined(separator: "\n")
            if used + text.count > maxChars { break }
            lines.append(text)
            used += text.count + 1
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - graphify in the terminal VM

    /// Where musl VMs (Alpine, Alpine Tiny, OpenWrt) get graphify's compiled tree-sitter packages: PyPI has no
    /// musllinux aarch64 wheels for them and their source packages lack tree_sitter/parser.h, so this project's CI
    /// builds them (.github/workflows/graphify-wheels.yml) and publishes them with a manifest of their SHA-256 sums and
    /// the graphifyy version they belong to.
    public static let muslWheelsURL = "https://github.com/cityiscoding/cityiscoding_vscode/releases/download/graphify-musl-wheels"

    /// Installs graphify once (uv + `graphifyy`) and prints nothing when it is there. Runs on its own as soon as a
    /// terminal VM is ready (ProjectMapService.installGraphifyIfNeeded) and first in every `vmScript`. graphify needs
    /// Python ≥ 3.11.5: the distribution's own is used when it is recent enough (Alpine, Ubuntu 24.04, Void), otherwise
    /// uv downloads one (Debian 12 / DietPi, Ubuntu 22.04). uv is its static musl build from GitHub, checked against its
    /// published SHA-256, so it runs on every guest.
    /// musl (Alpine, Alpine Tiny, OpenWrt): wheels only (`--no-build`), from PyPI and the `muslWheelsURL` manifest (each
    /// file checked against its SHA-256), with graphifyy pinned to the version they were built for. A package the CI
    /// could not build is dropped (an override no platform matches), and graphify then skips files in that language.
    /// Building there is never tried: the parsers' source packages lack tree_sitter/parser.h.
    public static var installScript: String {
        """
        export PATH="$HOME/.local/bin:$PATH"
        get() { curl -fsSL --retry 3 -o "$1" "$2" 2>/dev/null || wget -q -O "$1" "$2"; }
        devtools() {
          if command -v dpkg >/dev/null 2>&1; then
            DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends build-essential python3-dev
          elif command -v xbps-install >/dev/null 2>&1; then xbps-install -Sy base-devel python3-devel
          elif command -v apk >/dev/null 2>&1; then apk --wait 600 add --no-progress build-base python3-dev
          fi >/dev/null 2>&1
        }
        uvtool() { nice -n 10 uv tool install --python-preference system "$@" 2>&1 | tail -n 6; }
        # Fails (1) when the manifest or one of its wheels cannot be had.
        muslwheels() {
          W=$(mktemp -d) || return 1
          R=\(muslWheelsURL)
          V=""
          if get "$W/manifest" "$R/manifest-$(uname -m).txt"; then
            : > "$W/overrides.txt"
            while read -r kind a b c; do
              case "$kind" in
                graphifyy) V=$a ;;
                wheel)
                  case "$b" in *.whl) ;; *) V=""; break ;; esac
                  case "$b" in */* | .*) V=""; break ;; esac
                  if ! get "$W/$b" "$R/$b" || [ "$(sha256sum "$W/$b" | cut -d ' ' -f 1)" != "$a" ]; then
                    echo "graphify: gói dựng sẵn lỗi / prebuilt wheel failed: $b"; V=""; break
                  fi ;;
                exclude) echo "$a ; sys_platform == 'never'" >> "$W/overrides.txt" ;;
              esac
            done < "$W/manifest"
          fi
          [ -n "$V" ] || { rm -rf "$W"; return 1; }
          echo "graphify: gói dựng sẵn cho musl / prebuilt musl wheels (graphifyy $V)"
          if [ -s "$W/overrides.txt" ]; then
            uvtool --no-build --find-links "$W" --overrides "$W/overrides.txt" "graphifyy==$V"
          else
            uvtool --no-build --find-links "$W" "graphifyy==$V"
          fi
          rm -rf "$W"
        }
        if ! command -v graphify >/dev/null 2>&1; then
          echo "graphify: cài lần đầu / first install (uv + graphifyy)"
          if command -v dpkg >/dev/null 2>&1; then :
          elif command -v xbps-install >/dev/null 2>&1; then xbps-install -Sy python3 >/dev/null 2>&1
          elif command -v apk >/dev/null 2>&1; then apk --wait 600 add --no-progress python3 >/dev/null 2>&1
          fi
          if ! command -v uv >/dev/null 2>&1; then
            A=uv-$(uname -m)-unknown-linux-musl
            T=$(mktemp -d)
            get "$T/$A.tar.gz" "https://github.com/astral-sh/uv/releases/latest/download/$A.tar.gz" &&
              get "$T/$A.tar.gz.sha256" "https://github.com/astral-sh/uv/releases/latest/download/$A.tar.gz.sha256" &&
              (cd "$T" && sha256sum -c "$A.tar.gz.sha256" >/dev/null) && tar -xzf "$T/$A.tar.gz" -C "$T" &&
              mkdir -p "$HOME/.local/bin" && mv "$T/$A/uv" "$HOME/.local/bin/uv"
            rm -rf "$T"
          fi
          command -v uv >/dev/null 2>&1 || { echo "graphify: không tải được uv / could not download uv"; exit 3; }
          if ls /lib/ld-musl-*.so.1 >/dev/null 2>&1; then
            # Straight from PyPI only when the prebuilt set cannot be had (it works once PyPI has musl wheels).
            muslwheels || uvtool --no-build graphifyy
          else
            uvtool graphifyy
            # No prebuilt wheel for a grammar on this system: build it from source.
            if ! command -v graphify >/dev/null 2>&1; then
              echo "graphify: cần trình biên dịch / building from source"
              devtools
              uvtool graphifyy
            fi
          fi
          command -v graphify >/dev/null 2>&1 || { echo "graphify: cài không thành công / install failed"; exit 4; }
        fi
        """
    }

    /// Installs graphify if needed (`installScript`) and brings `graphify-out/` of the project at `guestPath` up to
    /// date. `graphify update` is AST only (no LLM, no key) and re-reads only the files that changed, and builds the
    /// graph from scratch when there is none yet.
    public static func vmScript(guestPath: String) -> String {
        let quoted = "'" + guestPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return installScript + """

        cd \(quoted) || exit 2
        OUT=$(PYTHONHASHSEED=0 nice -n 15 graphify update . 2>&1); RC=$?
        printf '%s\\n' "$OUT" | grep -v -i -E 'gemini|^$' | tail -n 4
        [ "$RC" = 0 ] && [ -s graphify-out/graph.json ] || exit 5
        """
    }
}
