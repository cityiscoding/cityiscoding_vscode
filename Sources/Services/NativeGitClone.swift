import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(zlib)
import zlib
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// Native git clone: the whole `git clone --depth 1` done by the app itself, with no VM involved. The VM's clone was
// slow for reasons the VM cannot fix: the emulated CPU (TCG) resolves every delta of the pack, its network goes
// through user-mode NAT, and every file crosses the 9p share. Here one HTTPS request brings the pack (git protocol
// v2, `deepen 1`), the native CPU indexes it (deltas resolved on every core), the files are written straight onto
// the iPhone storage (which the VM sees as /root) and git's index is written with each file's stat data, so the
// VM's `git status` finds a clean tree without reading a single file. This file has no app dependencies: the Linux
// regression tool (Tools/ci/native-git-regression) builds it against a real git.

// MARK: - POSIX calls

// At file scope these names are the C functions; inside the checkout they would be its own methods.
private func posixOpen(_ path: String, _ flags: Int32, _ mode: mode_t) -> Int32 { path.withCString { open($0, flags, mode) } }
private func posixWrite(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { write(fd, bytes, count) }
private func posixSymlink(_ target: UnsafePointer<CChar>, _ path: String) -> Int32 { symlink(target, path) }
private func posixRename(_ from: String, _ to: String) -> Int32 { rename(from, to) }

// MARK: - Object ids

/// A git object id (SHA-1), kept as three integers so that hundreds of thousands of them hash and sort cheaply.
struct GitOID: Hashable, Comparable, Sendable, CustomStringConvertible {
    var a: UInt64
    var b: UInt64
    var c: UInt32

    init(_ raw: UnsafeRawPointer) {
        a = UInt64(bigEndian: raw.loadUnaligned(as: UInt64.self))
        b = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        c = UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
    }

    init<S: Sequence>(digest: S) where S.Element == UInt8 {
        var bytes = Array(digest)
        if bytes.count < 20 { bytes += [UInt8](repeating: 0, count: 20 - bytes.count) }
        self = bytes.withUnsafeBytes { GitOID($0.baseAddress!) }
    }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count == 40 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 20)
        for i in 0..<20 {
            guard let high = Self.nibble(chars[2 * i]), let low = Self.nibble(chars[2 * i + 1]) else { return nil }
            bytes[i] = high << 4 | low
        }
        self = bytes.withUnsafeBytes { GitOID($0.baseAddress!) }
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 97...102: return c - 87
        case 65...70: return c - 55
        default: return nil
        }
    }

    var bytes: [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(20)
        withUnsafeBytes(of: a.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: b.bigEndian) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: c.bigEndian) { out.append(contentsOf: $0) }
        return out
    }

    var hex: String {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(40)
        for byte in bytes {
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 15)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    var description: String { hex }
    var firstByte: Int { Int(a >> 56) }

    static func < (lhs: GitOID, rhs: GitOID) -> Bool {
        if lhs.a != rhs.a { return lhs.a < rhs.a }
        if lhs.b != rhs.b { return lhs.b < rhs.b }
        return lhs.c < rhs.c
    }
}

// MARK: - Hashing, checksums, inflating

enum GitObjectKind {
    static func name(_ type: UInt8) -> String {
        switch type {
        case 1: return "commit"
        case 2: return "tree"
        case 3: return "blob"
        case 4: return "tag"
        default: return "?"
        }
    }

    static func header(_ type: UInt8, _ size: Int) -> [UInt8] { Array("\(name(type)) \(size)\u{0}".utf8) }

    static func id(_ type: UInt8, _ body: UnsafeRawBufferPointer) -> GitOID {
        var hasher = Insecure.SHA1()
        hasher.update(data: header(type, body.count))
        hasher.update(bufferPointer: body)
        return GitOID(digest: hasher.finalize())
    }
}

enum GitCRC32 {
    static func checksum(_ bytes: UnsafeRawBufferPointer) -> UInt32 {
        #if canImport(zlib)
        guard let base = bytes.baseAddress, !bytes.isEmpty else { return 0 }
        var crc: uLong = 0
        var offset = 0
        while offset < bytes.count {
            let count = min(bytes.count - offset, 1 << 30)
            crc = zlib.crc32(crc, base.advanced(by: offset).assumingMemoryBound(to: Bytef.self), uInt(count))
            offset += count
        }
        return UInt32(truncatingIfNeeded: crc)
        #else
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes { crc = table[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
        #endif
    }

    #if !canImport(zlib)
    private static let table: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 != 0 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }
    #endif
}

/// One zlib stream at a time (each object of a pack is its own stream). Not thread-safe: one per worker.
final class GitInflater {
    #if canImport(zlib)
    private var stream = z_stream()
    private var live = false

    init() throws {
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw NativeGit.Failure(stage: "zlib", message: "inflateInit")
        }
        live = true
    }

    deinit { if live { inflateEnd(&stream) } }

    private func begin(_ input: UnsafeRawBufferPointer) throws {
        guard let base = input.baseAddress, !input.isEmpty, inflateReset(&stream) == Z_OK else {
            throw NativeGit.Failure(stage: "zlib", message: "dữ liệu rỗng")
        }
        stream.next_in = UnsafeMutablePointer(mutating: base.assumingMemoryBound(to: Bytef.self))
        stream.avail_in = uInt(min(input.count, Int(UInt32.max)))
    }

    /// Inflates a whole stream into `output`, which must have room for one byte more than the result (a stream
    /// longer than the size the pack declared is then caught). Returns the input bytes used and the output size.
    func inflate(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) throws -> (used: Int, produced: Int) {
        try begin(input)
        guard let out = output.baseAddress else { throw NativeGit.Failure(stage: "zlib", message: "bộ đệm rỗng") }
        stream.next_out = out.assumingMemoryBound(to: Bytef.self)
        stream.avail_out = uInt(min(output.count, Int(UInt32.max)))
        let status = zlib.inflate(&stream, Z_FINISH)
        guard status == Z_STREAM_END else { throw NativeGit.Failure(stage: "zlib", message: "inflate \(status)") }
        return (Int(stream.total_in), Int(stream.total_out))
    }

    /// Inflates a whole stream in pieces of at most `chunk.count` bytes, handing each to `body`.
    func inflate(_ input: UnsafeRawBufferPointer, chunk: UnsafeMutableRawBufferPointer,
                 _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> (used: Int, produced: Int) {
        try begin(input)
        guard let out = chunk.baseAddress else { throw NativeGit.Failure(stage: "zlib", message: "bộ đệm rỗng") }
        while true {
            stream.next_out = out.assumingMemoryBound(to: Bytef.self)
            stream.avail_out = uInt(chunk.count)
            let status = zlib.inflate(&stream, Z_NO_FLUSH)
            let produced = chunk.count - Int(stream.avail_out)
            if produced > 0 { try body(UnsafeRawBufferPointer(start: out, count: produced)) }
            if status == Z_STREAM_END { break }
            guard status == Z_OK else { throw NativeGit.Failure(stage: "zlib", message: "inflate \(status)") }
            if produced == 0 && stream.avail_in == 0 { throw NativeGit.Failure(stage: "zlib", message: "dữ liệu bị cụt") }
        }
        return (Int(stream.total_in), Int(stream.total_out))
    }
    #else
    init() throws { throw NativeGit.Failure(stage: "zlib", message: "thiếu zlib") }

    func inflate(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer) throws -> (used: Int, produced: Int) {
        throw NativeGit.Failure(stage: "zlib", message: "thiếu zlib")
    }

    func inflate(_ input: UnsafeRawBufferPointer, chunk: UnsafeMutableRawBufferPointer,
                 _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> (used: Int, produced: Int) {
        throw NativeGit.Failure(stage: "zlib", message: "thiếu zlib")
    }
    #endif
}

// MARK: - Deltas

enum GitDelta {
    /// git's delta format: source size, target size (varints), then copy-from-base and insert instructions.
    /// Every bound is checked: the data comes from the network.
    static func apply(base: UnsafeRawBufferPointer, delta: UnsafeRawBufferPointer) throws -> [UInt8] {
        let bad = NativeGit.Failure(stage: "delta", message: "delta hỏng")
        var i = 0
        let n = delta.count
        func varint() throws -> Int {
            var result = 0
            var shift = 0
            while true {
                guard i < n, shift <= 56 else { throw bad }
                let byte = delta[i]
                i += 1
                result |= Int(byte & 0x7F) << shift
                shift += 7
                if byte & 0x80 == 0 { return result }
            }
        }
        guard try varint() == base.count else { throw bad }
        let size = try varint()
        guard size >= 0, size <= 1 << 32 else { throw bad }
        var out = [UInt8](repeating: 0, count: size)
        var o = 0
        try out.withUnsafeMutableBytes { target in
            while i < n {
                let op = delta[i]
                i += 1
                if op & 0x80 != 0 {
                    var offset = 0
                    var length = 0
                    for (bit, shift) in [(UInt8(0x01), 0), (0x02, 8), (0x04, 16), (0x08, 24)] where op & bit != 0 {
                        guard i < n else { throw bad }
                        offset |= Int(delta[i]) << shift
                        i += 1
                    }
                    for (bit, shift) in [(UInt8(0x10), 0), (0x20, 8), (0x40, 16)] where op & bit != 0 {
                        guard i < n else { throw bad }
                        length |= Int(delta[i]) << shift
                        i += 1
                    }
                    if length == 0 { length = 0x10000 }
                    guard offset + length <= base.count, o + length <= size,
                          let from = base.baseAddress, let to = target.baseAddress else { throw bad }
                    to.advanced(by: o).copyMemory(from: from.advanced(by: offset), byteCount: length)
                    o += length
                } else if op != 0 {
                    let length = Int(op)
                    guard i + length <= n, o + length <= size,
                          let from = delta.baseAddress, let to = target.baseAddress else { throw bad }
                    to.advanced(by: o).copyMemory(from: from.advanced(by: i), byteCount: length)
                    i += length
                    o += length
                } else {
                    throw bad
                }
            }
        }
        guard o == size else { throw bad }
        return out
    }
}

// MARK: - Pack indexing

/// Where resolved blobs go (the checkout). Called from several threads at once.
protocol GitBlobSink: AnyObject {
    func wants(_ id: GitOID) -> Bool
    func write(_ id: GitOID, data: UnsafeRawBufferPointer) throws
    /// A big blob that is nobody's delta base: written as it is inflated, never held whole in memory.
    func writeStreaming(_ id: GitOID, size: Int, produce: ((UnsafeRawBufferPointer) throws -> Void) throws -> Void) throws
}

/// `git index-pack`: finds every object of a pack, resolves the deltas and names each object by its SHA-1.
/// The pack stays memory-mapped; deltas are resolved per base chain on several threads.
final class GitPackIndexer: @unchecked Sendable {
    struct Object {
        var offset: Int
        var dataOffset: Int
        var end: Int
        /// Size of the inflated data at `dataOffset` (for a delta: of the delta instructions).
        var size: Int
        /// The base's index (OFS_DELTA), else -1.
        var base: Int
        var baseID: GitOID?
        var crc: UInt32
        /// Type in the pack: 1 commit, 2 tree, 3 blob, 4 tag, 6 OFS_DELTA, 7 REF_DELTA.
        var type: UInt8
        /// The object's own type once known (1...4).
        var kind: UInt8
        var id: GitOID?
    }

    let pack: UnsafeRawBufferPointer
    let keepTrees: Bool
    private(set) var objects: [Object] = []
    /// Commit, tree and tag bodies (only with `keepTrees`), by object index.
    private(set) var retained: [Int: [UInt8]] = [:]
    private var ofsChildren: [Int: [Int]] = [:]
    private var refChildren: [GitOID: [Int]] = [:]
    /// Blobs from this size on that have no delta children are streamed to the checkout.
    static let streamThreshold = 1 << 20

    init(pack: UnsafeRawBufferPointer, keepTrees: Bool) {
        self.pack = pack
        self.keepTrees = keepTrees
    }

    var checksum: [UInt8] { pack.count >= 20 ? Array(pack[(pack.count - 20)...]) : [] }

    private func fail(_ message: String) -> NativeGit.Failure { NativeGit.Failure(stage: "index-pack", message: message) }

    /// First pass, in pack order: object boundaries (each zlib stream inflated once), CRC32, and the SHA-1 of every
    /// object that is not a delta.
    func scan(progress: (Int, Int) -> Void) throws {
        guard pack.count >= 32, pack[0] == 0x50, pack[1] == 0x41, pack[2] == 0x43, pack[3] == 0x4B else {
            throw fail("không phải gói git")
        }
        let version = UInt32(bigEndian: pack.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        guard version == 2 || version == 3 else { throw fail("gói phiên bản \(version)") }
        let count = Int(UInt32(bigEndian: pack.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
        let end = pack.count - 20
        guard count <= (end - 12) / 2 else { throw fail("số đối tượng không hợp lệ") }
        objects = []
        objects.reserveCapacity(count)
        var indexAtOffset: [Int: Int] = [:]
        indexAtOffset.reserveCapacity(count)
        let inflater = try GitInflater()
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 18, alignment: 16)
        defer { chunk.deallocate() }
        var offset = 12
        for index in 0..<count {
            guard offset < end else { throw fail("gói bị cụt") }
            var p = offset
            var byte = pack[p]
            p += 1
            let type = (byte >> 4) & 7
            var size = Int(byte & 0x0F)
            var shift = 4
            while byte & 0x80 != 0 {
                guard p < end, shift <= 53 else { throw fail("đầu đối tượng hỏng") }
                byte = pack[p]
                p += 1
                size |= Int(byte & 0x7F) << shift
                shift += 7
            }
            var base = -1
            var baseID: GitOID?
            switch type {
            case 1, 2, 3, 4:
                break
            case 6:
                guard p < end else { throw fail("gói bị cụt") }
                byte = pack[p]
                p += 1
                var distance = Int(byte & 0x7F)
                while byte & 0x80 != 0 {
                    guard p < end, distance < Int.max >> 8 else { throw fail("khoảng cách delta hỏng") }
                    byte = pack[p]
                    p += 1
                    distance = ((distance + 1) << 7) | Int(byte & 0x7F)
                }
                guard distance > 0, distance <= offset, let found = indexAtOffset[offset - distance] else {
                    throw fail("delta trỏ tới đối tượng không có")
                }
                base = found
            case 7:
                guard p + 20 <= end, let start = pack.baseAddress else { throw fail("gói bị cụt") }
                baseID = GitOID(start.advanced(by: p))
                p += 20
            default:
                throw fail("loại đối tượng \(type)")
            }
            let input = UnsafeRawBufferPointer(rebasing: pack[p..<end])
            let used: Int
            var id: GitOID?
            if type <= 4 {
                var hasher = Insecure.SHA1()
                hasher.update(data: GitObjectKind.header(type, size))
                var body: [UInt8]? = (keepTrees && type != 3) ? [] : nil
                body?.reserveCapacity(min(size, 1 << 24))
                let result = try inflater.inflate(input, chunk: chunk) { piece in
                    hasher.update(bufferPointer: piece)
                    body?.append(contentsOf: piece)
                }
                guard result.produced == size else { throw fail("kích thước đối tượng sai") }
                used = result.used
                id = GitOID(digest: hasher.finalize())
                if let body { retained[index] = body }
            } else {
                let result = try inflater.inflate(input, chunk: chunk) { _ in }
                guard result.produced == size else { throw fail("kích thước delta sai") }
                used = result.used
            }
            let next = p + used
            let crc = GitCRC32.checksum(UnsafeRawBufferPointer(rebasing: pack[offset..<next]))
            indexAtOffset[offset] = index
            objects.append(Object(offset: offset, dataOffset: p, end: next, size: size, base: base, baseID: baseID,
                                  crc: crc, type: type, kind: type <= 4 ? type : 0, id: id))
            offset = next
            if index & 255 == 0 { progress(index, count) }
        }
        guard offset == end else { throw fail("thừa dữ liệu cuối gói") }
        progress(count, count)
        ofsChildren = [:]
        refChildren = [:]
        for (index, object) in objects.enumerated() {
            if object.type == 6 {
                ofsChildren[object.base, default: []].append(index)
            } else if object.type == 7, let baseID = object.baseID {
                refChildren[baseID, default: []].append(index)
            }
        }
    }

    /// Indexes of the non-delta objects of these types (the bases every delta chain starts from).
    func roots(kinds: Set<UInt8>, withChildrenOnly: Bool = false) -> [Int] {
        objects.indices.filter { index in
            let object = objects[index]
            guard object.type <= 4, kinds.contains(object.type) else { return false }
            guard withChildrenOnly else { return true }
            return ofsChildren[index] != nil || (object.id.map { refChildren[$0] != nil } ?? false)
        }
    }

    private final class Shared: @unchecked Sendable {
        let lock = NSLock()
        var next = 0
        var failure: Error?
        var kept: [Int: [UInt8]] = [:]
        var resolved = 0
    }

    /// Second pass: every chain starting at `roots`, `workers` chains at a time. Blobs go to `sink`; with `keep`,
    /// resolved commits/trees/tags are kept (the checkout walks them).
    func resolve(roots: [Int], workers: Int, keep: Bool, sink: GitBlobSink?, progress: ((Int) -> Void)?) throws {
        let ofs = ofsChildren
        let ref = refChildren
        let shared = Shared()
        let pack = self.pack
        let retained = self.retained
        let workerCount = max(1, min(workers, roots.count))
        objects.withUnsafeMutableBufferPointer { buffer in
            let objects = buffer
            let work: (Int) -> Void = { _ in
                do {
                    let inflater = try GitInflater()
                    let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 18, alignment: 16)
                    defer { chunk.deallocate() }
                    while true {
                        shared.lock.lock()
                        guard shared.failure == nil, shared.next < roots.count else { shared.lock.unlock(); return }
                        let root = roots[shared.next]
                        shared.next += 1
                        shared.lock.unlock()
                        try Self.resolveChain(root, objects: objects, pack: pack, retained: retained, ofs: ofs, ref: ref,
                                              inflater: inflater, chunk: chunk, keep: keep, sink: sink, shared: shared,
                                              progress: progress)
                    }
                } catch {
                    shared.lock.lock()
                    if shared.failure == nil { shared.failure = error }
                    shared.lock.unlock()
                }
            }
            if workerCount == 1 {
                work(0)
            } else {
                DispatchQueue.concurrentPerform(iterations: workerCount, execute: work)
            }
        }
        if let failure = shared.failure { throw failure }
        if keep { for (index, body) in shared.kept { self.retained[index] = body } }
    }

    private static func body(_ index: Int, objects: UnsafeMutableBufferPointer<Object>, pack: UnsafeRawBufferPointer,
                             retained: [Int: [UInt8]], inflater: GitInflater) throws -> [UInt8] {
        if let kept = retained[index] { return kept }
        let object = objects[index]
        var out = [UInt8](repeating: 0, count: object.size + 1)
        let result = try out.withUnsafeMutableBytes {
            try inflater.inflate(UnsafeRawBufferPointer(rebasing: pack[object.dataOffset..<object.end]), into: $0)
        }
        guard result.produced == object.size else { throw NativeGit.Failure(stage: "index-pack", message: "kích thước sai") }
        out.removeLast()
        return out
    }

    private static func resolveChain(_ root: Int, objects: UnsafeMutableBufferPointer<Object>, pack: UnsafeRawBufferPointer,
                                     retained: [Int: [UInt8]], ofs: [Int: [Int]], ref: [GitOID: [Int]],
                                     inflater: GitInflater, chunk: UnsafeMutableRawBufferPointer, keep: Bool,
                                     sink: GitBlobSink?, shared: Shared, progress: ((Int) -> Void)?) throws {
        let kind = objects[root].type
        guard let rootID = objects[root].id else { return }
        func children(_ index: Int, _ id: GitOID) -> [Int] {
            let byOffset = ofs[index] ?? []
            guard let byID = ref[id] else { return byOffset }
            return byOffset + byID
        }
        let rootChildren = children(root, rootID)
        let blobSink = kind == 3 ? sink : nil
        if rootChildren.isEmpty {
            // Nothing is built on this object: only the checkout may want it.
            guard let blobSink, blobSink.wants(rootID) else { return }
            let object = objects[root]
            let input = UnsafeRawBufferPointer(rebasing: pack[object.dataOffset..<object.end])
            if object.size >= streamThreshold {
                try blobSink.writeStreaming(rootID, size: object.size) { body in
                    let result = try inflater.inflate(input, chunk: chunk, body)
                    guard result.produced == object.size else { throw NativeGit.Failure(stage: "index-pack", message: "kích thước sai") }
                }
            } else {
                let data = try body(root, objects: objects, pack: pack, retained: retained, inflater: inflater)
                try data.withUnsafeBytes { try blobSink.write(rootID, data: $0) }
            }
            return
        }
        let rootBody = try body(root, objects: objects, pack: pack, retained: retained, inflater: inflater)
        if let blobSink, blobSink.wants(rootID) { try rootBody.withUnsafeBytes { try blobSink.write(rootID, data: $0) } }
        struct Frame {
            let body: [UInt8]
            let children: [Int]
            var next: Int
        }
        // Depth-first with an explicit stack: one body per level of the chain is held at any time.
        var stack = [Frame(body: rootBody, children: rootChildren, next: 0)]
        var resolvedHere = 0
        while !stack.isEmpty {
            let top = stack.count - 1
            guard stack[top].next < stack[top].children.count else { stack.removeLast(); continue }
            let child = stack[top].children[stack[top].next]
            stack[top].next += 1
            guard objects[child].id == nil else { continue }
            let delta = try body(child, objects: objects, pack: pack, retained: [:], inflater: inflater)
            let result = try stack[top].body.withUnsafeBytes { base in
                try delta.withUnsafeBytes { try GitDelta.apply(base: base, delta: $0) }
            }
            let id = result.withUnsafeBytes { GitObjectKind.id(kind, $0) }
            objects[child].id = id
            objects[child].kind = kind
            if keep && kind != 3 {
                shared.lock.lock()
                shared.kept[child] = result
                shared.lock.unlock()
            }
            if let blobSink, blobSink.wants(id) { try result.withUnsafeBytes { try blobSink.write(id, data: $0) } }
            resolvedHere += 1
            let next = children(child, id)
            if !next.isEmpty {
                guard stack.count < 100_000 else { throw NativeGit.Failure(stage: "index-pack", message: "chuỗi delta quá sâu") }
                stack.append(Frame(body: result, children: next, next: 0))
            }
        }
        if let progress, resolvedHere > 0 {
            shared.lock.lock()
            shared.resolved += resolvedHere
            let total = shared.resolved
            shared.lock.unlock()
            progress(total)
        }
    }

    /// Every object has its id (a delta whose base is not in the pack would not).
    func verifyResolved() throws {
        let missing = objects.reduce(0) { $0 + ($1.id == nil ? 1 : 0) }
        guard missing == 0 else { throw fail("\(missing) delta thiếu đối tượng gốc") }
    }

    var deltaCount: Int { objects.reduce(0) { $0 + ($1.type >= 6 ? 1 : 0) } }

    /// Bodies of the kept commits and trees, by id (for the checkout).
    func treeBodies() -> [GitOID: (kind: UInt8, body: [UInt8])] {
        var out: [GitOID: (kind: UInt8, body: [UInt8])] = [:]
        for (index, body) in retained {
            guard let id = objects[index].id else { continue }
            out[id] = (objects[index].kind, body)
        }
        return out
    }

    func idxEntries() -> [(id: GitOID, offset: Int, crc: UInt32)] {
        objects.compactMap { object in object.id.map { ($0, object.offset, object.crc) } }
    }
}

/// The pack's `.idx` (version 2), byte for byte what `git index-pack` writes.
enum GitPackIndexFile {
    static func encode(_ input: [(id: GitOID, offset: Int, crc: UInt32)], packChecksum: [UInt8]) -> [UInt8] {
        let entries = input.sorted { $0.id < $1.id }
        var out: [UInt8] = [0xFF, 0x74, 0x4F, 0x63, 0, 0, 0, 2]
        out.reserveCapacity(8 + 1024 + entries.count * 28 + 40)
        var counts = [UInt32](repeating: 0, count: 256)
        for entry in entries { counts[entry.id.firstByte] += 1 }
        var running: UInt32 = 0
        for count in counts {
            running += count
            GitBytes.be32(&out, running)
        }
        for entry in entries { out += entry.id.bytes }
        for entry in entries { GitBytes.be32(&out, entry.crc) }
        var large: [UInt64] = []
        for entry in entries {
            if entry.offset < 0x8000_0000 {
                GitBytes.be32(&out, UInt32(entry.offset))
            } else {
                GitBytes.be32(&out, 0x8000_0000 | UInt32(large.count))
                large.append(UInt64(entry.offset))
            }
        }
        for value in large { GitBytes.be64(&out, value) }
        out += packChecksum
        var hasher = Insecure.SHA1()
        hasher.update(data: out)
        out += Array(hasher.finalize())
        return out
    }
}

enum GitBytes {
    static func be16(_ out: inout [UInt8], _ value: UInt16) {
        out.append(UInt8(value >> 8))
        out.append(UInt8(value & 0xFF))
    }

    static func be32(_ out: inout [UInt8], _ value: UInt32) {
        out.append(UInt8(value >> 24))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    static func be64(_ out: inout [UInt8], _ value: UInt64) {
        be32(&out, UInt32(value >> 32))
        be32(&out, UInt32(value & 0xFFFF_FFFF))
    }
}

// MARK: - Trees and checkout

struct GitTreeFile: Sendable {
    let path: [UInt8]
    let mode: UInt32
    let id: GitOID
}

enum GitTreeWalker {
    static let regular: UInt32 = 0o100644
    static let executable: UInt32 = 0o100755
    static let symlink: UInt32 = 0o120000
    static let gitlink: UInt32 = 0o160000
    static let directory: UInt32 = 0o040000

    /// Every file of the commit's tree, with git's own path checks (no "..", no ".git", no slash in a name).
    static func files(commit: GitOID, bodies: [GitOID: (kind: UInt8, body: [UInt8])]) throws -> [GitTreeFile] {
        let fail = { (message: String) in NativeGit.Failure(stage: "cây thư mục", message: message) }
        guard let head = bodies[commit], head.kind == 1 else { throw fail("không thấy commit \(commit.hex.prefix(7))") }
        let text = head.body.prefix(46)
        guard text.count == 46, text.starts(with: Array("tree ".utf8)),
              let root = GitOID(hex: String(decoding: text.dropFirst(5).prefix(40), as: UTF8.self)) else {
            throw fail("commit không có cây")
        }
        var files: [GitTreeFile] = []
        var pending: [(id: GitOID, prefix: [UInt8])] = [(root, [])]
        var visited = 0
        while let (treeID, prefix) = pending.popLast() {
            visited += 1
            guard visited < 1_000_000, let tree = bodies[treeID], tree.kind == 2 else { throw fail("thiếu cây \(treeID.hex.prefix(7))") }
            let body = tree.body
            var i = 0
            while i < body.count {
                var mode: UInt32 = 0
                while i < body.count, body[i] != 0x20 {
                    guard (48...55).contains(body[i]), mode < 0o1000000 else { throw fail("mode hỏng") }
                    mode = mode * 8 + UInt32(body[i] - 48)
                    i += 1
                }
                i += 1
                let nameStart = i
                while i < body.count, body[i] != 0 { i += 1 }
                guard i + 21 <= body.count else { throw fail("cây hỏng") }
                let name = Array(body[nameStart..<i])
                let id = body.withUnsafeBytes { GitOID($0.baseAddress!.advanced(by: i + 1)) }
                i += 21
                guard isSafeName(name) else { throw fail("tên tệp không an toàn trong repo") }
                let path = prefix.isEmpty ? name : prefix + [0x2F] + name
                switch mode {
                case directory:
                    pending.append((id, path))
                case regular, 0o100664:
                    files.append(GitTreeFile(path: path, mode: regular, id: id))
                case executable, symlink, gitlink:
                    files.append(GitTreeFile(path: path, mode: mode, id: id))
                default:
                    throw fail("mode \(String(mode, radix: 8)) lạ")
                }
                guard files.count < 2_000_000 else { throw fail("quá nhiều tệp") }
            }
        }
        return files
    }

    /// A single path component git itself would check out (verify_path, including the HFS+ spellings of ".git").
    static func isSafeName(_ name: [UInt8]) -> Bool {
        guard !name.isEmpty, name.count <= 255, !name.contains(0x2F), !name.contains(0),
              name != [0x2E], name != [0x2E, 0x2E],
              String(bytes: name, encoding: .utf8) != nil else { return false }
        // HFS+ ignores some zero-width code points: ".g\u{200C}it" would still be ".git" there.
        var visible: [UInt8] = []
        var i = 0
        while i < name.count {
            if i + 2 < name.count, name[i] == 0xE2,
               (name[i + 1] == 0x80 && ((0x8C...0x8F).contains(name[i + 2]) || (0xAA...0xAE).contains(name[i + 2])))
                || (name[i + 1] == 0x81 && (0xAA...0xAF).contains(name[i + 2])) {
                i += 3
                continue
            }
            if i + 2 < name.count, name[i] == 0xEF, name[i + 1] == 0xBB, name[i + 2] == 0xBF {
                i += 3
                continue
            }
            visible.append(name[i] >= 0x41 && name[i] <= 0x5A ? name[i] + 32 : name[i])
            i += 1
        }
        return visible != Array(".git".utf8)
    }
}

/// Writes the files of a tree (as the blobs arrive, from several threads) and collects git's index entries.
final class GitCheckout: GitBlobSink, @unchecked Sendable {
    let root: String
    let total: Int
    private let targets: [GitOID: [GitTreeFile]]
    private let lock = NSLock()
    private var placed: Set<GitOID> = []
    private(set) var entries: [GitIndexFile.Entry] = []
    private(set) var written = 0
    private(set) var bytes = 0
    private let progress: (Int, Int) -> Void

    init(root: URL, files: [GitTreeFile], progress: @escaping (Int, Int) -> Void) throws {
        self.root = root.path
        self.progress = progress
        var targets: [GitOID: [GitTreeFile]] = [:]
        var directories = Set<[UInt8]>()
        var links: [GitIndexFile.Entry] = []
        var count = 0
        for file in files {
            var parent = file.path
            while let slash = parent.lastIndex(of: 0x2F) {
                parent = Array(parent[..<slash])
                if !directories.insert(parent).inserted { break }
            }
            if file.mode == GitTreeWalker.gitlink {
                // A submodule: an empty folder, as `git clone` without --recurse-submodules leaves it.
                directories.insert(file.path)
                links.append(GitIndexFile.Entry(path: file.path, mode: file.mode, id: file.id, stat: GitIndexFile.Stat()))
            } else {
                targets[file.id, default: []].append(file)
                count += 1
            }
        }
        self.targets = targets
        self.total = count
        self.entries = links
        // Folders first, parents before children; files are then created with O_EXCL | O_NOFOLLOW, so nothing is
        // ever written through a link or over an existing file.
        for directory in directories.sorted(by: { $0.count < $1.count }) {
            let path = self.root + "/" + String(decoding: directory, as: UTF8.self)
            if mkdir(path, 0o755) != 0 {
                var info = stat()
                guard errno == EEXIST, lstat(path, &info) == 0, info.st_mode & 0o170000 == 0o040000 else {
                    throw Self.posix("mkdir")
                }
            }
        }
    }

    private static func posix(_ call: String) -> NativeGit.Failure {
        NativeGit.Failure(stage: "ghi tệp", message: "\(call): \(String(cString: strerror(errno)))")
    }

    func wants(_ id: GitOID) -> Bool { targets[id] != nil }

    private func claim(_ id: GitOID) -> [GitTreeFile]? {
        guard let files = targets[id] else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return placed.insert(id).inserted ? files : nil
    }

    func write(_ id: GitOID, data: UnsafeRawBufferPointer) throws {
        guard let files = claim(id) else { return }
        for file in files { try place(file, data) }
    }

    func writeStreaming(_ id: GitOID, size: Int, produce: ((UnsafeRawBufferPointer) throws -> Void) throws -> Void) throws {
        guard let files = claim(id) else { return }
        guard files.count == 1, files[0].mode != GitTreeWalker.symlink else {
            var whole = [UInt8]()
            whole.reserveCapacity(size)
            try produce { whole.append(contentsOf: $0) }
            try whole.withUnsafeBytes { data in for file in files { try place(file, data) } }
            return
        }
        let file = files[0]
        let fd = try openFile(file)
        defer { close(fd) }
        var length = 0
        try produce { piece in
            try Self.writeAll(fd, piece)
            length += piece.count
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.posix("fstat") }
        record(file, info, length)
    }

    private func path(_ file: GitTreeFile) -> String { root + "/" + String(decoding: file.path, as: UTF8.self) }

    private func openFile(_ file: GitTreeFile) throws -> Int32 {
        let mode: mode_t = file.mode == GitTreeWalker.executable ? 0o755 : 0o644
        let fd = posixOpen(path(file), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw Self.posix("open") }
        return fd
    }

    private static func writeAll(_ fd: Int32, _ data: UnsafeRawBufferPointer) throws {
        guard var cursor = data.baseAddress else { return }
        var left = data.count
        while left > 0 {
            let n = posixWrite(fd, cursor, left)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw posix("write") }
            cursor = cursor.advanced(by: n)
            left -= n
        }
    }

    private func place(_ file: GitTreeFile, _ data: UnsafeRawBufferPointer) throws {
        var info = stat()
        if file.mode == GitTreeWalker.symlink {
            guard !data.contains(0) else { throw NativeGit.Failure(stage: "ghi tệp", message: "liên kết hỏng") }
            var target = Array(data)
            target.append(0)
            let linked = target.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) { posixSymlink($0.baseAddress!, path(file)) }
            }
            guard linked == 0 else { throw Self.posix("symlink") }
            guard lstat(path(file), &info) == 0 else { throw Self.posix("lstat") }
        } else {
            let fd = try openFile(file)
            defer { close(fd) }
            try Self.writeAll(fd, data)
            guard fstat(fd, &info) == 0 else { throw Self.posix("fstat") }
        }
        record(file, info, data.count)
    }

    private func record(_ file: GitTreeFile, _ info: stat, _ length: Int) {
        lock.lock()
        entries.append(GitIndexFile.Entry(path: file.path, mode: file.mode, id: file.id, stat: GitIndexFile.Stat(info)))
        written += 1
        bytes += length
        let done = written
        lock.unlock()
        if done & 63 == 0 || done == total { progress(done, total) }
    }

    func verifyComplete() throws {
        guard written == total else {
            throw NativeGit.Failure(stage: "ghi tệp", message: "gói thiếu \(total - written) tệp của commit")
        }
    }
}

// MARK: - git's index

/// `.git/index` version 2 (DIRC). Each entry carries the stat data of the file as written, so `git status` in the
/// VM compares sizes and times instead of hashing every file through the 9p share.
enum GitIndexFile {
    struct Stat {
        var ctime: UInt32 = 0
        var ctimeNsec: UInt32 = 0
        var mtime: UInt32 = 0
        var mtimeNsec: UInt32 = 0
        var dev: UInt32 = 0
        var ino: UInt32 = 0
        var uid: UInt32 = 0
        var gid: UInt32 = 0
        var size: UInt32 = 0

        init() {}

        init(_ info: stat) {
            #if canImport(Darwin)
            ctime = UInt32(truncatingIfNeeded: info.st_ctimespec.tv_sec)
            ctimeNsec = UInt32(truncatingIfNeeded: info.st_ctimespec.tv_nsec)
            mtime = UInt32(truncatingIfNeeded: info.st_mtimespec.tv_sec)
            mtimeNsec = UInt32(truncatingIfNeeded: info.st_mtimespec.tv_nsec)
            #else
            ctime = UInt32(truncatingIfNeeded: info.st_ctim.tv_sec)
            ctimeNsec = UInt32(truncatingIfNeeded: info.st_ctim.tv_nsec)
            mtime = UInt32(truncatingIfNeeded: info.st_mtim.tv_sec)
            mtimeNsec = UInt32(truncatingIfNeeded: info.st_mtim.tv_nsec)
            #endif
            dev = UInt32(truncatingIfNeeded: info.st_dev)
            ino = UInt32(truncatingIfNeeded: info.st_ino)
            uid = UInt32(truncatingIfNeeded: info.st_uid)
            gid = UInt32(truncatingIfNeeded: info.st_gid)
            size = UInt32(truncatingIfNeeded: info.st_size)
        }
    }

    struct Entry {
        var path: [UInt8]
        var mode: UInt32
        var id: GitOID
        var stat: Stat
    }

    static func encode(_ input: [Entry]) -> [UInt8] {
        let entries = input.sorted { $0.path.lexicographicallyPrecedes($1.path) }
        var out: [UInt8] = Array("DIRC".utf8)
        out.reserveCapacity(32 + entries.count * 100)
        GitBytes.be32(&out, 2)
        GitBytes.be32(&out, UInt32(entries.count))
        for entry in entries {
            let start = out.count
            let s = entry.stat
            for value in [s.ctime, s.ctimeNsec, s.mtime, s.mtimeNsec, s.dev, s.ino, entry.mode, s.uid, s.gid, s.size] {
                GitBytes.be32(&out, value)
            }
            out += entry.id.bytes
            GitBytes.be16(&out, UInt16(min(entry.path.count, 0xFFF)))
            out += entry.path
            let length = out.count - start
            out += [UInt8](repeating: 0, count: ((length + 8) & ~7) - length)
        }
        var hasher = Insecure.SHA1()
        hasher.update(data: out)
        out += Array(hasher.finalize())
        return out
    }
}

// MARK: - Fetching (git protocol v2 over smart HTTP)

enum GitUploadPack {
    struct Request {
        var wants: [GitOID]
        var haves: [GitOID] = []
        var shallows: [GitOID] = []
        var deepen = 0
    }

    struct Response: Sendable {
        var shallow: [GitOID] = []
        var unshallow: [GitOID] = []
        var objects = 0
        var bytes = 0
        var checksum: [UInt8] = []
    }

    struct HTTPStatus: Error { let code: Int }

    static func pkt(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8)
        return Array(String(format: "%04x", bytes.count + 4).utf8) + bytes
    }

    /// The `fetch` command as git 2.4x sends it for `clone --depth 1` / `fetch --unshallow`; `done` is sent
    /// at once, so the answer is the shallow list and the pack, with no negotiation round.
    static func body(_ request: Request) -> Data {
        var out = pkt("command=fetch\n") + pkt("agent=git/2.45.0\n") + pkt("object-format=sha1\n") + Array("0001".utf8)
        out += pkt("ofs-delta\n")
        for id in request.shallows { out += pkt("shallow \(id.hex)\n") }
        if request.deepen > 0 { out += pkt("deepen \(request.deepen)\n") }
        for id in request.wants { out += pkt("want \(id.hex)\n") }
        for id in request.haves { out += pkt("have \(id.hex)\n") }
        out += pkt("done\n") + Array("0000".utf8)
        return Data(out)
    }

    /// Splits the response stream (pkt-lines, then the pack on side-band 1) as it arrives in arbitrary pieces.
    /// Pack bytes go to `packSink`; the pack's own trailing SHA-1 is checked at the end.
    struct Parser {
        private var buffer: [UInt8] = []
        private var cursor = 0
        private(set) var inPack = false
        private(set) var ended = false
        private(set) var shallow: [GitOID] = []
        private(set) var unshallow: [GitOID] = []
        private(set) var note = ""
        private(set) var packBytes = 0
        private(set) var objects = -1
        private var header: [UInt8] = []
        private var hasher = Insecure.SHA1()
        private var tail: [UInt8] = []

        private func fail(_ message: String) -> NativeGit.Failure { NativeGit.Failure(stage: "tải gói", message: message) }

        mutating func consume(_ data: UnsafeRawBufferPointer, packSink: (UnsafeRawBufferPointer) throws -> Void) throws {
            buffer.append(contentsOf: data)
            while buffer.count - cursor >= 4 {
                var length = 0
                for byte in buffer[cursor..<cursor + 4] {
                    let digit: Int
                    switch byte {
                    case 48...57: digit = Int(byte) - 48
                    case 97...102: digit = Int(byte) - 87
                    case 65...70: digit = Int(byte) - 55
                    default: throw fail("máy chủ trả dữ liệu không phải git")
                    }
                    length = length * 16 + digit
                }
                if length < 4 {
                    cursor += 4
                    if length == 0 && inPack { ended = true }
                    continue
                }
                guard buffer.count - cursor >= length else { break }
                let start = cursor + 4
                let end = cursor + length
                cursor = end
                if inPack {
                    switch buffer[start] {
                    case 1:
                        let piece = buffer[(start + 1)..<end]
                        try takePack(piece)
                        try piece.withUnsafeBytes { try packSink($0) }
                    case 2:
                        let text = String(decoding: buffer[(start + 1)..<end], as: UTF8.self)
                        if let last = text.split(whereSeparator: { $0 == "\r" || $0 == "\n" }).last {
                            note = last.trimmingCharacters(in: .whitespaces)
                        }
                    case 3:
                        throw fail("GitHub báo lỗi: " + String(decoding: buffer[(start + 1)..<end], as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines))
                    default:
                        throw fail("kênh side-band lạ")
                    }
                } else {
                    let line = String(decoding: buffer[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if line == "packfile" {
                        inPack = true
                    } else if line.hasPrefix("shallow "), let id = GitOID(hex: String(line.dropFirst(8))) {
                        shallow.append(id)
                    } else if line.hasPrefix("unshallow "), let id = GitOID(hex: String(line.dropFirst(10))) {
                        unshallow.append(id)
                    } else if line.hasPrefix("ERR ") {
                        throw fail("GitHub báo lỗi: " + line.dropFirst(4))
                    }
                }
            }
            if cursor == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            } else if cursor > 1 << 20 {
                buffer.removeFirst(cursor)
                cursor = 0
            }
        }

        private mutating func takePack(_ piece: ArraySlice<UInt8>) throws {
            if header.count < 12 {
                header.append(contentsOf: piece.prefix(12 - header.count))
                if header.count == 12 {
                    guard header.starts(with: Array("PACK".utf8)) else { throw fail("không phải gói git") }
                    objects = Int(header[8]) << 24 | Int(header[9]) << 16 | Int(header[10]) << 8 | Int(header[11])
                }
            }
            packBytes += piece.count
            // Everything but the last 20 bytes is hashed: those are the pack's own SHA-1.
            tail.append(contentsOf: piece)
            if tail.count > 1 << 16 {
                let count = tail.count - 20
                tail.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
                tail.removeFirst(count)
            }
        }

        /// After the last byte: the pack is complete and its checksum matches.
        mutating func finish() throws -> Response {
            guard inPack else { throw fail("GitHub không gửi gói git") }
            guard objects >= 0, tail.count >= 20 else { throw fail("gói bị cụt") }
            let count = tail.count - 20
            tail.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
            let trailer = Array(tail[count...])
            guard Array(hasher.finalize()) == trailer else { throw fail("gói hỏng (sai SHA-1)") }
            return Response(shallow: shallow, unshallow: unshallow, objects: objects, bytes: packBytes, checksum: trailer)
        }
    }

    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        var continuation: CheckedContinuation<Response, Error>?
        private var parser = Parser()
        private let file: FileHandle
        private var pending: [UInt8] = []
        private var failure: Error?
        private var status = 0
        private let progress: (Int, Int, String) -> Void
        private var lastReport = Date.distantPast

        init(file: FileHandle, progress: @escaping (Int, Int, String) -> Void) {
            self.file = file
            self.progress = progress
        }

        private func flush() throws {
            guard !pending.isEmpty else { return }
            try file.write(contentsOf: pending)
            pending.removeAll(keepingCapacity: true)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            if status == 0 {
                status = (dataTask.response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else {
                    failure = HTTPStatus(code: status)
                    dataTask.cancel()
                    return
                }
            }
            do {
                try data.withUnsafeBytes { raw in
                    try parser.consume(raw) { piece in pending.append(contentsOf: piece) }
                }
                if pending.count >= 1 << 20 { try flush() }
                let now = Date()
                if now.timeIntervalSince(lastReport) > 0.25 {
                    lastReport = now
                    progress(parser.packBytes, parser.objects, parser.note)
                }
            } catch {
                failure = error
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            // The token must not follow a redirect, and git's endpoint is not redirected for a valid repository.
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let result: Result<Response, Error>
            if let failure {
                result = .failure(failure)
            } else if let error {
                result = .failure(error)
            } else if let code = (task.response as? HTTPURLResponse)?.statusCode, code != 200 {
                result = .failure(HTTPStatus(code: code))
            } else {
                result = Result {
                    try flush()
                    return try parser.finish()
                }
            }
            try? file.close()
            progress(parser.packBytes, parser.objects, parser.note)
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    /// Fetches into `packURL`. A token GitHub refuses (401) is dropped once: a public repository still works.
    /// `background`: a fetch nobody waits for (older history), kept off Low Data Mode connections.
    static func fetch(slug: String, token: String, request: Request, to packURL: URL, background: Bool = false,
                      progress: @escaping @Sendable (Int, Int, String) -> Void) async throws -> Response {
        do {
            return try await fetchOnce(slug: slug, token: token, request: request, to: packURL, background: background,
                                       progress: progress)
        } catch let status as HTTPStatus where status.code == 401 && !token.isEmpty {
            return try await fetchOnce(slug: slug, token: "", request: request, to: packURL, background: background,
                                       progress: progress)
        }
    }

    private static func fetchOnce(slug: String, token: String, request: Request, to packURL: URL, background: Bool,
                                  progress: @escaping @Sendable (Int, Int, String) -> Void) async throws -> Response {
        guard let url = URL(string: "https://github.com/\(slug).git/git-upload-pack") else {
            throw NativeGit.Failure(stage: "tải gói", message: "địa chỉ repo")
        }
        _ = FileManager.default.createFile(atPath: packURL.path, contents: nil)
        let file = try FileHandle(forWritingTo: packURL)
        var http = URLRequest(url: url, timeoutInterval: 120)
        http.httpMethod = "POST"
        http.httpBody = body(request)
        http.setValue("application/x-git-upload-pack-request", forHTTPHeaderField: "Content-Type")
        http.setValue("application/x-git-upload-pack-result", forHTTPHeaderField: "Accept")
        http.setValue("version=2", forHTTPHeaderField: "Git-Protocol")
        http.setValue("git/2.45.0", forHTTPHeaderField: "User-Agent")
        if !token.isEmpty {
            http.setValue("Basic " + Data("x-access-token:\(token)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 3600
        #if canImport(Darwin)
        if background {
            configuration.allowsConstrainedNetworkAccess = false
            configuration.networkServiceType = .background
        }
        #endif
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let receiver = Receiver(file: file, progress: progress)
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: http)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.continuation = continuation
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

// MARK: - Clone

enum NativeGit {
    struct Failure: Error, CustomStringConvertible {
        let stage: String
        let message: String
        var description: String { stage + ": " + message }
    }

    enum Step: Sendable {
        case downloading(bytes: Int, objects: Int, note: String)
        case indexing(done: Int, total: Int)
        case writing(done: Int, total: Int)
    }

    struct Report: Sendable {
        var objects = 0
        var deltas = 0
        var packBytes = 0
        var files = 0
        var bytes = 0
        var download: TimeInterval = 0
        var index: TimeInterval = 0
        var checkout: TimeInterval = 0
        var total: TimeInterval = 0
    }

    /// One line for the log and the banner: this file's own failures as they are, network errors with their code.
    static func describe(_ error: Error) -> String {
        if let failure = error as? Failure { return failure.description }
        if let status = error as? GitUploadPack.HTTPStatus {
            switch status.code {
            case 401, 403: return "tải gói: GitHub từ chối (HTTP \(status.code)): token không còn hiệu lực hoặc thiếu quyền repo"
            case 404: return "tải gói: không thấy repo (HTTP 404): riêng tư mà chưa đăng nhập GitHub, hoặc sai tên"
            default: return "tải gói: HTTP \(status.code)"
            }
        }
        if error is CancellationError { return "đã huỷ" }
        let error = error as NSError
        if error.domain == NSURLErrorDomain { return "mạng: \(error.localizedDescription) (mã \(error.code))" }
        return "\(error.domain) \(error.code): \(error.localizedDescription)"
    }

    /// Delta chains resolved at once: every core, but at most four chains' bodies in memory.
    static var workers: Int { max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)) }

    static func isSafeSlug(_ slug: String) -> Bool {
        let parts = slug.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 100 && part != "." && part != ".." && !part.hasPrefix("-")
                && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }
        }
    }

    /// Branch names written into .git/config and refs/ as they are: anything git would have to quote is left
    /// to the VM's git (the caller falls back).
    static func isSafeBranch(_ branch: String) -> Bool {
        guard !branch.isEmpty, branch.count <= 200, !branch.hasPrefix("/"), !branch.hasSuffix("/"), !branch.hasSuffix("."),
              !branch.hasSuffix(".lock"), !branch.contains(".."), !branch.contains("//"), !branch.contains("@{"),
              !branch.hasPrefix("-") else { return false }
        return branch.split(separator: "/").allSatisfy { !$0.hasPrefix(".") }
            && branch.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_./+=@,".contains($0)) }
    }

    /// `git clone --depth 1 --branch <branch>` of `slug` at commit `head` into `destination` (which must not
    /// exist). Built in a temporary folder on the same volume and moved in at the end: a failed clone leaves nothing.
    static func clone(slug: String, branch: String, head: GitOID, isDefaultBranch: Bool, destination: URL, token: String,
                      excludes: [String], progress: @escaping @Sendable (Step) -> Void) async throws -> Report {
        guard isSafeSlug(slug) else { throw Failure(stage: "tham số", message: "tên repo lạ") }
        guard isSafeBranch(branch) else { throw Failure(stage: "tham số", message: "tên nhánh cần git trong máy ảo") }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw Failure(stage: "thư mục", message: "đã tồn tại") }
        let started = Date()
        let staging = fm.temporaryDirectory.appendingPathComponent("native-clone-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        let packDir = staging.appendingPathComponent(".git/objects/pack", isDirectory: true)
        try fm.createDirectory(at: packDir, withIntermediateDirectories: true)
        let incoming = packDir.appendingPathComponent("incoming.pack")
        let response = try await GitUploadPack.fetch(slug: slug, token: token, request: .init(wants: [head], deepen: 1),
                                                     to: incoming) { bytes, objects, note in
            progress(.downloading(bytes: bytes, objects: objects, note: note))
        }
        let downloaded = Date()
        try Task.checkCancellation()
        var report = try materialize(work: staging, pack: incoming, response: response, slug: slug, branch: branch,
                                     head: head, isDefaultBranch: isDefaultBranch, excludes: excludes, progress: progress)
        report.download = downloaded.timeIntervalSince(started)
        try Task.checkCancellation()
        do {
            try fm.moveItem(at: staging, to: destination)
        } catch {
            try? fm.removeItem(at: destination)
            throw Failure(stage: "chuyển vào thư mục dự án", message: error.localizedDescription)
        }
        report.total = Date().timeIntervalSince(started)
        return report
    }

    /// Everything after the download (no network): index the pack, check out the commit, write the .git folder.
    /// The regression tool calls this with packs made by git itself.
    static func materialize(work: URL, pack: URL, response: GitUploadPack.Response, slug: String, branch: String,
                            head: GitOID, isDefaultBranch: Bool, excludes: [String],
                            progress: @escaping @Sendable (Step) -> Void) throws -> Report {
        var report = Report()
        report.objects = response.objects
        report.packBytes = response.bytes
        let gitDir = work.appendingPathComponent(".git", isDirectory: true)
        let packDir = gitDir.appendingPathComponent("objects/pack", isDirectory: true)
        let indexStart = Date()
        let mapped = try Data(contentsOf: pack, options: .alwaysMapped)
        var checkoutStart = Date()
        let built: (entries: [GitIndexFile.Entry], files: Int, bytes: Int, idx: [UInt8], checksum: [UInt8], deltas: Int) =
            try mapped.withUnsafeBytes { raw in
                let indexer = GitPackIndexer(pack: raw, keepTrees: true)
                try indexer.scan { done, total in progress(.indexing(done: done, total: total)) }
                try indexer.resolve(roots: indexer.roots(kinds: [1, 2, 4], withChildrenOnly: true), workers: 1, keep: true,
                                    sink: nil, progress: nil)
                let files = try GitTreeWalker.files(commit: head, bodies: indexer.treeBodies())
                checkoutStart = Date()
                let checkout = try GitCheckout(root: work, files: files) { done, total in progress(.writing(done: done, total: total)) }
                try indexer.resolve(roots: indexer.roots(kinds: [3]), workers: workers, keep: false, sink: checkout, progress: nil)
                try indexer.verifyResolved()
                try checkout.verifyComplete()
                let idx = GitPackIndexFile.encode(indexer.idxEntries(), packChecksum: indexer.checksum)
                return (checkout.entries, checkout.written, checkout.bytes, idx, indexer.checksum, indexer.deltaCount)
            }
        report.index = checkoutStart.timeIntervalSince(indexStart)
        report.files = built.files
        report.bytes = built.bytes
        report.deltas = built.deltas
        let name = "pack-" + GitOID(digest: built.checksum).hex
        let fm = FileManager.default
        try fm.moveItem(at: pack, to: packDir.appendingPathComponent(name + ".pack"))
        try Data(built.idx).write(to: packDir.appendingPathComponent(name + ".idx"))
        try writeIndex(built.entries, to: gitDir.appendingPathComponent("index"))
        try writeLayout(gitDir: gitDir, slug: slug, branch: branch, head: head, shallow: response.shallow,
                        isDefaultBranch: isDefaultBranch, excludes: excludes)
        report.checkout = Date().timeIntervalSince(checkoutStart)
        return report
    }

    /// The index, dated after every file it lists: git treats an entry as "racily clean" (and reads the file again)
    /// when the file is not older than the index, and Linux git compares whole seconds.
    static func writeIndex(_ entries: [GitIndexFile.Entry], to url: URL) throws {
        try Data(GitIndexFile.encode(entries)).write(to: url)
        let newest = entries.map(\.stat.mtime).max() ?? 0
        let stamp = max(Date().timeIntervalSince1970, TimeInterval(newest) + 1.5)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: stamp)], ofItemAtPath: url.path)
    }

    static func writeLayout(gitDir: URL, slug: String, branch: String, head: GitOID, shallow: [GitOID],
                            isDefaultBranch: Bool, excludes: [String]) throws {
        let fm = FileManager.default
        func put(_ relative: String, _ text: String) throws {
            let url = gitDir.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        for folder in ["objects/info", "refs/tags", "info", "hooks"] {
            try fm.createDirectory(at: gitDir.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }
        try put("HEAD", "ref: refs/heads/\(branch)\n")
        // checkStat = minimal: the VM sees the files through 9p (other inode, device and owner numbers); size and
        // whole-second mtime still catch every edit. trustctime = false for the same reason.
        try put("config", """
        [core]
        \trepositoryformatversion = 0
        \tfilemode = true
        \tbare = false
        \tlogallrefupdates = true
        \tcheckStat = minimal
        \ttrustctime = false
        \tuntrackedCache = true
        [remote "origin"]
        \turl = https://github.com/\(slug).git
        \tfetch = +refs/heads/*:refs/remotes/origin/*
        [branch "\(branch)"]
        \tremote = origin
        \tmerge = refs/heads/\(branch)

        """)
        try put("description", "Unnamed repository; edit this file 'description' to name the repository.\n")
        try put("refs/heads/\(branch)", head.hex + "\n")
        try put("refs/remotes/origin/\(branch)", head.hex + "\n")
        if isDefaultBranch { try put("refs/remotes/origin/HEAD", "ref: refs/remotes/origin/\(branch)\n") }
        let shallowList = Set(shallow.isEmpty ? [head] : shallow).map(\.hex).sorted()
        try put("shallow", shallowList.joined(separator: "\n") + "\n")
        var exclude = "# git ls-files --others --exclude-from=.git/info/exclude\n"
            + "# Lines that start with '#' are comments.\n"
        if !excludes.isEmpty { exclude += excludes.joined(separator: "\n") + "\n" }
        try put("info/exclude", exclude)
    }

    // MARK: - History in the background

    struct DeepenReport: Sendable {
        var objects = 0
        var bytes = 0
        var seconds: TimeInterval = 0
    }

    /// `git fetch --unshallow` for a repository this file cloned: the older commits arrive as a second pack, indexed
    /// here, and `.git/shallow` is rewritten under git's own lock file. Nothing is changed if any step fails.
    static func deepen(repository: URL, slug: String, token: String) async throws -> DeepenReport {
        let started = Date()
        let fm = FileManager.default
        let gitDir = repository.appendingPathComponent(".git", isDirectory: true)
        let shallowURL = gitDir.appendingPathComponent("shallow")
        guard isSafeSlug(slug), let text = try? String(contentsOf: shallowURL, encoding: .utf8) else { return DeepenReport() }
        let current = text.split(separator: "\n").compactMap { GitOID(hex: String($0)) }
        guard !current.isEmpty else { return DeepenReport() }
        let packDir = gitDir.appendingPathComponent("objects/pack", isDirectory: true)
        let incoming = packDir.appendingPathComponent("incoming-\(UUID().uuidString).pack")
        defer { try? fm.removeItem(at: incoming) }
        let response = try await GitUploadPack.fetch(slug: slug, token: token,
                                                     request: .init(wants: current, haves: current, shallows: current,
                                                                    deepen: Int(Int32.max)),
                                                     to: incoming, background: true) { _, _, _ in }
        if response.objects > 0 {
            let mapped = try Data(contentsOf: incoming, options: .alwaysMapped)
            let idx: [UInt8] = try mapped.withUnsafeBytes { raw in
                let indexer = GitPackIndexer(pack: raw, keepTrees: false)
                try indexer.scan { _, _ in }
                try indexer.resolve(roots: indexer.roots(kinds: [1, 2, 3, 4], withChildrenOnly: true), workers: workers,
                                    keep: false, sink: nil, progress: nil)
                try indexer.verifyResolved()
                return GitPackIndexFile.encode(indexer.idxEntries(), packChecksum: indexer.checksum)
            }
            let name = "pack-" + GitOID(digest: response.checksum).hex
            let finalPack = packDir.appendingPathComponent(name + ".pack")
            if !fm.fileExists(atPath: finalPack.path) {
                // The pack first, then its index: git only uses a pack whose .idx exists.
                let temporaryIdx = packDir.appendingPathComponent("incoming-\(UUID().uuidString).idx")
                try Data(idx).write(to: temporaryIdx)
                try fm.moveItem(at: incoming, to: finalPack)
                try fm.moveItem(at: temporaryIdx, to: packDir.appendingPathComponent(name + ".idx"))
            }
        }
        // Same lock git takes for this file; if git holds it, git is changing the history itself.
        let lockURL = gitDir.appendingPathComponent("shallow.lock")
        let lockFD = posixOpen(lockURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        if lockFD >= 0 {
            close(lockFD)
            var remaining = Set(current).subtracting(response.unshallow)
            remaining.formUnion(response.shallow)
            do {
                if remaining.isEmpty {
                    try fm.removeItem(at: lockURL)
                    try? fm.removeItem(at: shallowURL)
                } else {
                    try Data((remaining.map(\.hex).sorted().joined(separator: "\n") + "\n").utf8).write(to: lockURL)
                    guard posixRename(lockURL.path, shallowURL.path) == 0 else {
                        throw Failure(stage: "shallow", message: String(cString: strerror(errno)))
                    }
                }
            } catch {
                try? fm.removeItem(at: lockURL)
                throw error
            }
        }
        return DeepenReport(objects: response.objects, bytes: response.bytes, seconds: Date().timeIntervalSince(started))
    }
}
