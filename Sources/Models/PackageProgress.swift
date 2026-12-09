import Foundation

/// How far an `apk add` or `apt-get install` has got, read from its output as it arrives.
public struct PackageProgress: Equatable {
    public enum Stage: Equatable {
        case preparing, updatingLists, downloading, unpacking, configuring, installing
    }

    public private(set) var stage: Stage = .preparing
    /// Packages this transaction installs; 0 until the package manager says.
    public private(set) var total = 0
    public private(set) var downloaded = 0
    public private(set) var unpacked = 0
    public private(set) var configured = 0
    public private(set) var package = ""
    /// "123 MB", from apt's "Need to get".
    public private(set) var downloadSize = ""
    private var partial = ""

    public init() {}

    /// Output arrives in pieces that may end in the middle of a line. Returns the finished lines.
    @discardableResult
    public mutating func consume(_ text: String) -> [String] {
        var lines = (partial + text).components(separatedBy: .newlines)
        partial = String(lines.removeLast().suffix(2000))
        let complete = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for line in complete { read(line) }
        return complete
    }

    /// 0…1 of this transaction, nil while the number of packages is unknown.
    public var fraction: Double? {
        guard total > 0 else { return nil }
        if stage == .installing { return min(Double(configured) / Double(total), 1) }
        // apt: downloading, unpacking and configuring each go through every package.
        return min(Double(min(downloaded, total) + min(unpacked, total) + min(configured, total)) / Double(3 * total), 1)
    }

    /// "Giải nén 45/133 · python3-dev"
    public var summary: String {
        let name = package.isEmpty ? "" : " · " + package
        switch stage {
        case .preparing: return "Đang tính danh sách gói cần cài…"
        case .updatingLists: return "Đang cập nhật danh sách gói…"
        case .downloading:
            let size = downloadSize.isEmpty ? "" : " (\(downloadSize))"
            return "Đang tải \(min(downloaded, total))/\(total)\(size)\(name)"
        case .unpacking: return "Giải nén \(min(unpacked, total))/\(total)\(name)"
        case .configuring:
            // `dpkg --configure -a` finishing an install that was cut short prints "Setting up" with no count first.
            if total == 0 { return "Cấu hình nốt gói còn dở (\(configured))\(name)" }
            return "Cấu hình \(min(configured, total))/\(total)\(name)"
        case .installing: return "Cài \(configured)/\(total)\(name)"
        }
    }

    private mutating func read(_ line: String) {
        // apk: "(12/87) Installing python3 (3.12.1-r0)"
        if line.hasPrefix("("), let close = line.firstIndex(of: ")") {
            let numbers = line[line.index(after: line.startIndex)..<close].split(separator: "/")
            if numbers.count == 2, let done = Int(numbers[0]), let all = Int(numbers[1]), all > 0 {
                stage = .installing
                configured = done
                total = all
                package = word(1, of: line[line.index(after: close)...])
                return
            }
        }
        // apt: "3 upgraded, 120 newly installed, 0 to remove and 0 not upgraded."
        if line.contains(" newly installed, ") {
            let parts = line.split(separator: " ")
            var count = 0
            for (index, part) in parts.enumerated() where index > 0 {
                if part == "upgraded," || part == "newly" { count += Int(parts[index - 1]) ?? 0 }
            }
            total = count
            downloaded = 0
            unpacked = 0
            configured = 0
            stage = .downloading
            package = ""
            return
        }
        if line.hasPrefix("Need to get ") {
            let rest = line.dropFirst("Need to get ".count)
            if let end = rest.range(of: " of archives") {
                downloadSize = String(rest[..<end.lowerBound]).components(separatedBy: "/").first ?? ""
            }
            return
        }
        // The tools job says so before apt prints anything ("Cityiscoding: cập nhật danh sách gói / updating package lists").
        if total == 0, line.hasSuffix("updating package lists") {
            stage = .updatingLists
            return
        }
        if line.hasPrefix("Get:") || line.hasPrefix("Hit:") || line.hasPrefix("fetch ") {
            if total == 0 {
                stage = .updatingLists
            } else if line.hasPrefix("Get:") {
                downloaded += 1
                stage = .downloading
                // "Get:1 http://deb.debian.org/debian trixie/main arm64 git arm64 1:2.47 [4 MB]"
                package = word(4, of: line[...])
            }
            return
        }
        if line.hasPrefix("Unpacking ") {
            unpacked += 1
            // Everything is on disk once unpacking starts (packages already cached print no "Get:").
            downloaded = max(downloaded, total)
            stage = .unpacking
            package = word(1, of: line[...])
        } else if line.hasPrefix("Setting up ") {
            configured += 1
            stage = .configuring
            package = word(2, of: line[...])
        }
    }

    private func word(_ index: Int, of text: Substring) -> String {
        let words = text.split(separator: " ")
        guard words.indices.contains(index) else { return "" }
        return String(words[index]).components(separatedBy: ":").first ?? ""
    }
}
