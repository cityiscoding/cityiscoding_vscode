import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

// Checks Sources/Services/NativeGitClone.swift against git itself, with no network: git makes a repository and
// packs of it (OFS_DELTA and REF_DELTA), the app's code indexes and checks them out, and git judges the result
// (fsck, ls-files, diff-files with full stat checks, the .idx byte for byte). The response parser is fed a
// protocol v2 answer in random pieces.

@discardableResult
func sh(_ command: String, in directory: URL? = nil, input: Data? = nil) -> (code: Int32, out: String, data: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    if let directory { process.currentDirectoryURL = directory }
    var env = ProcessInfo.processInfo.environment
    env["GIT_AUTHOR_NAME"] = "Test"
    env["GIT_AUTHOR_EMAIL"] = "test@example.invalid"
    env["GIT_COMMITTER_NAME"] = "Test"
    env["GIT_COMMITTER_EMAIL"] = "test@example.invalid"
    env["GIT_AUTHOR_DATE"] = "2026-01-01T00:00:00Z"
    env["GIT_COMMITTER_DATE"] = "2026-01-01T00:00:00Z"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["HOME"] = directory?.path ?? NSTemporaryDirectory()
    process.environment = env
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    let stdin = Pipe()
    process.standardInput = stdin
    try! process.run()
    if let input { stdin.fileHandleForWriting.write(input) }
    try? stdin.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self), data)
}

func check(_ condition: Bool, _ message: String) {
    if !condition {
        print("FAIL: " + message)
        exit(1)
    }
}

let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("native-git-\(UUID().uuidString)")
let src = base.appendingPathComponent("src")
try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: base) }

// A repository with what a checkout must get right.
check(sh("git init -q -b main . && git config core.autocrlf false", in: src).code == 0, "git init")
var text = ""
for line in 0..<4000 { text += "line \(line): the quick brown fox jumps over the lazy dog \(line * 7919 % 1000)\n" }
func put(_ path: String, _ content: String) {
    let url = src.appendingPathComponent(path)
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(content.utf8).write(to: url)
}
put("README.md", "# fixture\n")
put("src/a.txt", text)
put("src/b.txt", text.replacingOccurrences(of: "line 1000:", with: "LINE ONE THOUSAND:"))
for index in 0..<24 { put("variants/v\(index).txt", text.replacingOccurrences(of: "line \(index * 100):", with: "changed \(index):")) }
put("docs/ünïcødé ✓.md", "unicode name\n")
put("deep/nested/dirs/x.txt", "deep\n")
put("empty.txt", "")
put("bin/run.sh", "#!/bin/sh\necho hi\n")
check(chmod(src.appendingPathComponent("bin/run.sh").path, 0o755) == 0, "chmod")
var random = [UInt8](repeating: 0, count: 3 << 20)
var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
for index in random.indices {
    seed = seed &* 6364136223846793005 &+ 1442695040888963407
    random[index] = UInt8(truncatingIfNeeded: seed >> 33)
}
try Data(random).write(to: src.appendingPathComponent("data.bin"))
check(symlink("src/a.txt", src.appendingPathComponent("link").path) == 0, "symlink")
check(sh("git add -A && git update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,vendor/sub && git commit -q -m fixture",
         in: src).code == 0, "commit")
let headHex = sh("git rev-parse HEAD", in: src).out.trimmingCharacters(in: .whitespacesAndNewlines)
guard let head = GitOID(hex: headHex) else { check(false, "head"); exit(1) }
let expectedFiles = sh("git ls-files -s", in: src).out

// Pure checks.
check(!GitTreeWalker.isSafeName(Array(".git".utf8)) && !GitTreeWalker.isSafeName(Array(".GiT".utf8))
      && !GitTreeWalker.isSafeName(Array(".g\u{200C}it".utf8)) && !GitTreeWalker.isSafeName(Array("..".utf8))
      && !GitTreeWalker.isSafeName(Array("a/b".utf8)) && GitTreeWalker.isSafeName(Array("ünïcødé ✓.md".utf8))
      && GitTreeWalker.isSafeName(Array(".github".utf8)), "path checks")
check(NativeGit.isSafeBranch("main") && NativeGit.isSafeBranch("feature/x-1.2") && !NativeGit.isSafeBranch("a..b")
      && !NativeGit.isSafeBranch("x.lock") && !NativeGit.isSafeBranch("bad name") && !NativeGit.isSafeBranch("-x")
      && !NativeGit.isSafeBranch("a/.hidden") && !NativeGit.isSafeBranch("q\"uote"), "branch checks")
check(NativeGit.isSafeSlug("octocat/Spoon-Knife") && !NativeGit.isSafeSlug("a/b/c") && !NativeGit.isSafeSlug("../x")
      && !NativeGit.isSafeSlug("a b/c"), "slug checks")
var sha = Insecure.SHA1()
sha.update(data: Array("abc".utf8))
check(GitOID(digest: sha.finalize()).hex == "a9993e364706816aba3e25717850c26c9cd0d89d", "sha1 shim")

let excludes = ["# cityiscoding: caches", ".npm/", ".cache/"]
var reports: [String] = []
for (name, flags) in [("ofs", "--delta-base-offset"), ("ref", "")] {
    let packed = sh("git pack-objects --revs --window=50 --depth=50 \(flags) --stdout", in: src, input: Data("HEAD\n".utf8))
    check(packed.code == 0 && packed.data.count > 32, "pack-objects \(name)")
    let packFile = base.appendingPathComponent("\(name).pack")
    try packed.data.write(to: packFile)
    let work = base.appendingPathComponent("out-\(name)")
    let packDir = work.appendingPathComponent(".git/objects/pack")
    try FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
    let incoming = packDir.appendingPathComponent("incoming.pack")
    try FileManager.default.copyItem(at: packFile, to: incoming)
    let bytes = [UInt8](packed.data)
    let count = Int(bytes[8]) << 24 | Int(bytes[9]) << 16 | Int(bytes[10]) << 8 | Int(bytes[11])
    let response = GitUploadPack.Response(shallow: [head], unshallow: [], objects: count, bytes: bytes.count,
                                          checksum: Array(bytes.suffix(20)))
    let started = Date()
    let report = try NativeGit.materialize(work: work, pack: incoming, response: response, slug: "fixture/repo",
                                           branch: "main", head: head, isDefaultBranch: true, excludes: excludes) { _ in }
    reports.append("\(name): \(report.objects) objects, \(report.deltas) deltas, \(report.files) files in \(String(format: "%.2f", Date().timeIntervalSince(started))) s")
    check(report.deltas > 0, "\(name): the pack has deltas")
    // Before any git command: `git status` rewrites the index (untracked cache) with its own date.
    let indexDate = try FileManager.default.attributesOfItem(atPath: work.appendingPathComponent(".git/index").path)[.modificationDate] as! Date
    let dataDate = try FileManager.default.attributesOfItem(atPath: work.appendingPathComponent("data.bin").path)[.modificationDate] as! Date
    check(floor(indexDate.timeIntervalSince1970) > floor(dataDate.timeIntervalSince1970), "\(name): index not newer than files")
    check(sh("git fsck --full --no-progress", in: work).code == 0, "\(name): fsck " + sh("git fsck --full", in: work).out)
    check(sh("git ls-files -s", in: work).out == expectedFiles, "\(name): ls-files")
    // Not refreshed: any stat field that differs from the file would list it (full checkStat on the same disk).
    let dirty = sh("git -c core.checkStat=default -c core.trustctime=true diff-files --name-only", in: work)
    check(dirty.code == 0 && dirty.out.isEmpty, "\(name): stat data " + dirty.out)
    check(sh("git status --porcelain", in: work).out.isEmpty, "\(name): status " + sh("git status --porcelain", in: work).out)
    // vendor/sub is a submodule: git clone leaves it an empty folder, the source repository has none.
    check(sh("diff -r --no-dereference -x .git -x vendor '\(src.path)' '\(work.path)'").code == 0, "\(name): tree differs")
    check(sh("git rev-parse HEAD", in: work).out.hasPrefix(headHex), "\(name): HEAD")
    check(sh("git config branch.main.merge", in: work).out == "refs/heads/main\n", "\(name): config")
    check(sh("test -x bin/run.sh && test -L link && test -d vendor/sub && grep -qx '# cityiscoding: caches' .git/info/exclude",
             in: work).code == 0, "\(name): modes")
    // The .idx git writes for the same pack.
    let ours = try FileManager.default.contentsOfDirectory(atPath: packDir.path).filter { $0.hasSuffix(".idx") }
    check(ours.count == 1, "\(name): one idx")
    check(sh("git index-pack -o '\(base.path)/\(name).idx' '\(packFile.path)'").code == 0, "\(name): git index-pack")
    let gitIdx = try Data(contentsOf: base.appendingPathComponent("\(name).idx"))
    let ourIdx = try Data(contentsOf: packDir.appendingPathComponent(ours[0]))
    check(gitIdx == ourIdx, "\(name): idx differs from git's")
}

// A protocol v2 answer in random pieces: shallow-info, progress on band 2, the pack on band 1.
let pack = [UInt8](try Data(contentsOf: base.appendingPathComponent("ofs.pack")))
var stream = GitUploadPack.pkt("shallow-info\n") + GitUploadPack.pkt("shallow \(headHex)\n") + Array("0001".utf8)
stream += GitUploadPack.pkt("packfile\n")
func band(_ number: UInt8, _ payload: ArraySlice<UInt8>) -> [UInt8] {
    Array(String(format: "%04x", payload.count + 5).utf8) + [number] + payload
}
stream += band(2, ArraySlice(Array("Enumerating objects: 30, done.\r".utf8)))
var offset = 0
var pieceSize = 1
while offset < pack.count {
    let end = min(pack.count, offset + pieceSize)
    stream += band(1, pack[offset..<end])
    offset = end
    pieceSize = pieceSize * 7 % 65_000 + 13
}
stream += Array("0000".utf8)
var parser = GitUploadPack.Parser()
var rebuilt: [UInt8] = []
offset = 0
var cut = 3
while offset < stream.count {
    let end = min(stream.count, offset + cut)
    try stream[offset..<end].withUnsafeBytes { piece in try parser.consume(piece) { rebuilt.append(contentsOf: $0) } }
    offset = end
    cut = cut * 5 % 9001 + 1
}
let parsed = try parser.finish()
check(rebuilt == pack && parsed.shallow == [head] && parsed.objects > 0 && parsed.checksum == Array(pack.suffix(20)), "parser")
check(parser.note.hasPrefix("Enumerating objects"), "progress note")
var corrupt = stream
corrupt[corrupt.count - 40] ^= 0xFF
var broken = GitUploadPack.Parser()
try corrupt.withUnsafeBytes { piece in try broken.consume(piece) { _ in } }
check((try? broken.finish()) == nil, "a corrupt pack must be refused")
check(GitUploadPack.body(.init(wants: [head], deepen: 1)).count > 50, "request body")

for line in reports { print(line) }
print("native git regression passed")
