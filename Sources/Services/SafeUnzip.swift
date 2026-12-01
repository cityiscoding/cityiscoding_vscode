import Foundation
import ZIPFoundation

/// Unpacks a repository archive. ZIPFoundation's `unzipItem` stops at the first symbolic link that points outside
/// the target folder ("ArchiveError error 14"), so one such link made a whole repository fail to download.
enum SafeUnzip {
    /// Extracts `archiveURL` into `destination` (which must exist). Links that stay below their own folder are kept;
    /// any other link becomes an ordinary file holding the link's target, so nothing can be written outside.
    /// Returns how many links were turned into files.
    @discardableResult
    static func extract(_ archiveURL: URL, to destination: URL) throws -> Int {
        let fm = FileManager.default
        let archive = try Archive(url: archiveURL, accessMode: .read, pathEncoding: nil)
        var links: [(url: URL, target: String)] = []
        var flattened = 0
        for entry in archive {
            let parts = entry.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard !parts.isEmpty, !entry.path.hasPrefix("/"), !parts.contains(".."), !parts.contains(".") else { continue }
            let url = parts.reduce(destination) { $0.appendingPathComponent($1) }
            switch entry.type {
            case .directory:
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            case .file:
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try archive.extract(entry, to: url)
            case .symlink:
                var data = Data()
                _ = try archive.extract(entry, consumer: { data.append($0) })
                links.append((url, String(decoding: data, as: UTF8.self)))
            }
        }
        // Links last, so no entry is ever written through one.
        for link in links {
            try fm.createDirectory(at: link.url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !link.target.hasPrefix("/"), !link.target.split(separator: "/").contains("..") {
                try? fm.createSymbolicLink(atPath: link.url.path, withDestinationPath: link.target)
            } else {
                try Data(link.target.utf8).write(to: link.url)
                flattened += 1
            }
        }
        return flattened
    }
}
