import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Hashes bytes handed to it in file order.
protocol StreamingDigest: AnyObject {
    func update(_ bytes: UnsafeRawBufferPointer)
    func hexDigest() -> String
}

/// A piece of the file, by index, as handed to a background transfer.
struct PieceJob: Codable, Sendable {
    let index: Int
    let start: Int64
    let length: Int64
}

/// What a background transfer needs to fetch pieces of one download on its own.
struct HandoffJob: Codable, Sendable {
    let url: URL
    let partialPath: String
    let total: Int64
    let chunk: Int64
    let validator: String
}

/// Takes pieces over while the app is in the background (iOS: a background `URLSession`, run by the system).
/// It reports each piece through `SegmentedDownloader.handoffFinished` / `handoffDropped`.
protocol PieceHandoff: AnyObject {
    func take(_ pieces: [PieceJob], of job: HandoffJob)
    /// Stops every piece of the download whose partial file is `partialPath`.
    func cancel(partialPath: String)
}

/// Downloads one large file (ISO, cloud image) over several HTTP connections at once, the way aria2 / download
/// managers do, and hashes it while it arrives.
///
/// Until 8.6.4 a VM image was one `URLSessionDownloadTask`: one connection (a CDN paces each connection, and one TCP
/// stream over a long path rarely fills a fast link), a restart from zero after any interruption, and the whole file
/// read again for its checksum only after the download. Here:
/// - the file is cut into `chunkSize` pieces handed out in order to `connections` workers, each with its own
///   `URLSession` (its own connection: one session would multiplex every range over one HTTP/2 connection); once
///   every piece has an owner, an idle worker takes the second half of the range with the most bytes left, so all
///   connections stay busy to the last byte (dynamic segmentation, as download managers do);
/// - a failed request continues from the last byte written;
/// - every piece is written in place (`pwrite`) into the `.part` file, sized up front;
/// - a hasher thread follows the contiguous downloaded prefix, so the digest is ready moments after the last byte;
/// - a `.state` file next to the `.part` file lists finished pieces: an interrupted download (app in the background,
///   network change) continues where it stopped, if the server still has the same file (size + ETag/Last-Modified);
/// - a server that does not answer a range request with 206 gets one plain stream (no resume);
/// - `enterBackground()` stops the connections and hands every unfinished piece to `handoff` (iOS: a background
///   `URLSession`, which the system keeps running while the app is suspended or even ended, and which wakes the app
///   when pieces are done); `enterForeground()` takes them back to the fast connections. A piece is written into the
///   `.part` file whoever fetched it, so the result is the same either way.
/// Every server the app downloads from answered `Range: bytes=0-0` with 206 on 2026-12-06 (dl-cdn.alpinelinux.org,
/// cloud-images.ubuntu.com, cloud.debian.org → its mirror, deb.debian.org, cdimage.debian.org, dietpi.com).
final class SegmentedDownloader: @unchecked Sendable {
    struct Progress: Sendable {
        let received: Int64
        /// -1 when the server did not say.
        let total: Int64
        let bytesPerSecond: Double
        let connections: Int
    }

    struct Outcome: Sendable {
        let digest: String
        let bytes: Int64
        let seconds: Double
        let connections: Int
        /// Bytes already on disk from an earlier, interrupted run.
        let resumedBytes: Int64
        let segmented: Bool
        /// Where the bytes came from after redirects.
        let finalURL: URL
    }

    enum Failure: LocalizedError {
        case http(Int)
        case badRange
        case shortPiece(expected: Int64, got: Int64)
        case file(String)

        var errorDescription: String? {
            switch self {
            case .http(let code): return "HTTP \(code)"
            case .badRange: return "Máy chủ trả sai đoạn dữ liệu được yêu cầu."
            case .shortPiece(let expected, let got): return "Một đoạn tải về thiếu dữ liệu (\(got)/\(expected) byte)."
            case .file(let text): return "Không ghi được file tải về: \(text)"
            }
        }
    }

    let source: URL
    let partial: URL
    let connections: Int
    let chunkSize: Int64
    /// The smallest half an idle connection takes over from a busy one.
    let minimumSplit: Int64
    private let makeDigest: () -> StreamingDigest
    private let onProgress: @Sendable (Progress) -> Void
    private weak var handoff: PieceHandoff?
    private var stateURL: URL { partial.appendingPathExtension("state") }
    private static func stateURL(for partialPath: String) -> URL {
        URL(fileURLWithPath: partialPath).appendingPathExtension("state")
    }

    init(source: URL, partial: URL, connections: Int = 8, chunkSize: Int64 = 8 << 20, minimumSplit: Int64 = 512 << 10,
         handoff: PieceHandoff? = nil,
         makeDigest: @escaping () -> StreamingDigest, onProgress: @escaping @Sendable (Progress) -> Void) {
        self.source = source
        self.minimumSplit = minimumSplit
        self.partial = partial
        self.connections = max(1, connections)
        self.chunkSize = max(1 << 20, chunkSize)
        self.handoff = handoff
        self.makeDigest = makeDigest
        self.onProgress = onProgress
    }

    // MARK: - Running downloads (for pieces that come back from the background transfer)

    private final class WeakBox { weak var value: SegmentedDownloader?; init(_ v: SegmentedDownloader) { value = v } }
    private static let liveLock = NSLock()
    private static var live: [String: WeakBox] = [:]

    private static func setRunning(_ downloader: SegmentedDownloader?, for partialPath: String) {
        liveLock.lock(); defer { liveLock.unlock() }
        live[partialPath] = downloader.map(WeakBox.init)
    }

    private func track(_ fetcher: PieceFetcher, _ on: Bool) {
        fetchersLock.lock(); defer { fetchersLock.unlock() }
        fetchers[ObjectIdentifier(fetcher)] = on ? fetcher : nil
    }

    private static func running(_ partialPath: String) -> SegmentedDownloader? {
        liveLock.lock(); defer { liveLock.unlock() }
        return live[partialPath]?.value
    }

    /// Set while `run()` works; read by the background transfer.
    private var board: Board?
    private var job: HandoffJob?
    private let fetchersLock = NSLock()
    private var fetchers: [ObjectIdentifier: PieceFetcher] = [:]

    // MARK: - Background hand-off

    /// The app leaves the screen: the connections stop and every unfinished piece goes to `handoff`. Without a
    /// handoff (or for a plain stream) nothing changes.
    func enterBackground() {
        guard let handoff, let board, let job, !board.streaming else { return }
        board.pause()
        fetchersLock.lock(); let current = Array(fetchers.values); fetchersLock.unlock()
        for fetcher in current { fetcher.cancelCurrent() }
        let pieces = board.handOff().map { index -> PieceJob in
            let start = Int64(index) * chunkSize
            return PieceJob(index: index, start: start, length: min(chunkSize, board.total - start))
        }
        if !pieces.isEmpty { handoff.take(pieces, of: job) }
    }

    /// Back on screen: the background transfer stops and its unfinished pieces go back to the fast connections.
    /// A piece it completes meanwhile still counts (written in place, same bytes).
    func enterForeground() {
        guard let board else { return }
        handoff?.cancel(partialPath: partial.path)
        board.resumeForeground()
    }

    /// The background transfer wrote piece `index` into `partialPath`. With the download running in this process the
    /// board takes it; otherwise (the app was ended meanwhile) the resume state on disk does, for the next run.
    static func handoffFinished(_ index: Int, of job: HandoffJob) {
        if let downloader = running(job.partialPath), let board = downloader.board {
            if board.complete(index, viaHandoff: true) {
                downloader.saveState(board, validator: job.validator)
            }
            return
        }
        let url = stateURL(for: job.partialPath)
        let saved = ResumeState.load(url)
        var done = Set(saved?.validator == job.validator && saved?.total == job.total && saved?.chunk == job.chunk ? saved!.done : [])
        done.insert(index)
        ResumeState(total: job.total, chunk: job.chunk, validator: job.validator, done: done.sorted()).save(url)
    }

    /// The background transfer gave piece `index` up (an error): it goes back to whoever runs next.
    static func handoffDropped(_ index: Int, of job: HandoffJob) {
        running(job.partialPath)?.board?.drop(index)
    }

    /// Copies a downloaded piece (a whole file of `length` bytes) into the partial file at `offset`.
    static func writePiece(from file: URL, intoPartialAt path: String, offset: Int64, length: Int64) throws {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard size == length else { throw Failure.shortPiece(expected: length, got: size) }
        let input = open(file.path, O_RDONLY)
        guard input >= 0 else { throw Failure.file(String(cString: strerror(errno))) }
        defer { close(input) }
        let output = open(path, O_RDWR)
        guard output >= 0 else { throw Failure.file(String(cString: strerror(errno))) }
        defer { close(output) }
        let blockSize = 1 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 16)
        defer { buffer.deallocate() }
        var copied: Int64 = 0
        while copied < length {
            let n = pread(input, buffer, blockSize, off_t(copied))
            if n <= 0 { throw Failure.file("read \(errno)") }
            var done = 0
            while done < n {
                let w = pwrite(output, buffer + done, n - done, off_t(offset + copied + Int64(done)))
                if w <= 0 { if errno == EINTR { continue }; throw Failure.file(String(cString: strerror(errno))) }
                done += w
            }
            copied += Int64(n)
        }
    }

    /// Removes the partial file and its resume state.
    func discard() {
        try? FileManager.default.removeItem(at: partial)
        try? FileManager.default.removeItem(at: stateURL)
    }

    // MARK: - Run

    func run() async throws -> Outcome {
        let started = Date()
        let probe = try await Self.probe(source)
        let segmented = probe.total > 0 && probe.ranges
        let total = probe.total
        let pieceCount = segmented ? Int((total + chunkSize - 1) / chunkSize) : 1

        // Resume only the same file: same final URL's size and validator, same piece size, file still that long.
        var done = [Bool](repeating: false, count: pieceCount)
        var resumed: Int64 = 0
        if segmented, let saved = ResumeState.load(stateURL), saved.total == total, saved.chunk == chunkSize,
           saved.validator == probe.validator, !(probe.validator ?? "").isEmpty,
           let size = (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value,
           size == total {
            for index in saved.done where index >= 0 && index < pieceCount {
                done[index] = true
                resumed += min(chunkSize, total - Int64(index) * chunkSize)
            }
        } else {
            discard()
        }

        let fd = open(partial.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw Failure.file(String(cString: strerror(errno))) }
        defer { close(fd) }
        if segmented, ftruncate(fd, off_t(total)) != 0 { throw Failure.file(String(cString: strerror(errno))) }

        let board = Board(total: total, chunk: chunkSize, done: done, received: resumed, streaming: !segmented,
                          minimumSplit: minimumSplit)
        // Pieces a background transfer of an earlier run may still fetch: this run fetches them itself.
        handoff?.cancel(partialPath: partial.path)
        self.board = board
        if segmented, let validator = probe.validator, !validator.isEmpty {
            job = HandoffJob(url: probe.finalURL, partialPath: partial.path, total: total, chunk: chunkSize, validator: validator)
        }
        Self.setRunning(self, for: partial.path)
        defer {
            Self.setRunning(nil, for: partial.path)
            self.board = nil
        }
        let workers = segmented ? min(connections, max(1, done.filter { !$0 }.count)) : 1
        let hasher = HashFollower(fd: fd, board: board, digest: makeDigest())
        hasher.start()
        let ticker = Task { [onProgress] in
            var last = (bytes: board.received, at: Date())
            var rate = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                let now = Date(), bytes = board.received
                let dt = now.timeIntervalSince(last.at)
                if dt > 0 {
                    let instant = Double(bytes - last.bytes) / dt
                    rate = rate == 0 ? instant : rate * 0.7 + instant * 0.3
                }
                last = (bytes, now)
                onProgress(Progress(received: bytes, total: total, bytesPerSecond: rate,
                                    connections: segmented ? board.activeSegments : workers))
            }
        }
        defer { ticker.cancel() }

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<workers {
                    group.addTask {
                        if segmented {
                            try await self.work(fd: fd, url: probe.finalURL, validator: probe.validator, board: board)
                        } else {
                            try await self.stream(fd: fd, url: probe.finalURL, board: board)
                        }
                    }
                }
                try await group.waitForAll()
            }
        } catch {
            board.fail(error)
            hasher.join()
            throw error
        }
        board.finishStream()
        hasher.join()
        if let error = board.failure { throw error }
        try? FileManager.default.removeItem(at: stateURL)
        let bytes = segmented ? total : board.received
        return Outcome(digest: hasher.result, bytes: bytes, seconds: Date().timeIntervalSince(started),
                       connections: workers, resumedBytes: resumed, segmented: segmented, finalURL: probe.finalURL)
    }

    /// One connection: takes the lowest piece nobody has; once every piece has an owner it takes the second half of
    /// the range with the most bytes still to come (`Board.next`), so no connection idles while a slow one holds the
    /// tail. Until 8.6.7 a connection with nothing left to claim waited, and the last pieces of a file came down over
    /// fewer and fewer connections (the speed fell towards the end). A failed request is retried from the last byte
    /// written (up to 5 times without progress, with backoff) instead of from the start of the piece.
    private func work(fd: Int32, url: URL, validator: String?, board: Board) async throws {
        let fetcher = PieceFetcher(fd: fd)
        track(fetcher, true)
        defer {
            track(fetcher, false)
            fetcher.close()
        }
        while true {
            let id: Int
            switch board.next() {
            case .finished: return
            case .wait:
                try await Task.sleep(nanoseconds: 300_000_000)
                continue
            case .segment(let claimed): id = claimed
            }
            let sink = SegmentSink(board: board, id: id) { [weak self] in self?.saveState(board, validator: validator) }
            var attempt = 0
            // nil: the range went to the background transfer.
            while let (position, end) = board.position(of: id), position < end {
                try Task.checkCancellation()
                do {
                    let got = try await fetcher.fetch(url: url, range: position...(end - 1), ifRange: validator, sink: sink)
                    if got > 0 { attempt = 0; continue }
                    attempt += 1
                    if attempt >= 5 { throw Failure.shortPiece(expected: end - position, got: 0) }
                } catch {
                    if board.position(of: id) == nil { break }
                    if fetcher.lastWritten > 0 { attempt = 0 }
                    attempt += 1
                    if case Failure.http(let code) = error, (400..<500).contains(code), code != 408, code != 429 { throw error }
                    if case Failure.badRange = error { throw error }
                    if case Failure.file = error { throw error }
                    if error is CancellationError || Task.isCancelled || attempt >= 5 { throw error }
                    try await Task.sleep(nanoseconds: UInt64(attempt * attempt) * 500_000_000)
                }
            }
            board.endSegment(id)
        }
    }

    /// The server ignores ranges (or gave no size): one plain stream, written in order.
    private func stream(fd: Int32, url: URL, board: Board) async throws {
        let fetcher = PieceFetcher(fd: fd)
        defer { fetcher.close() }
        _ = try await fetcher.fetch(url: url, range: nil, ifRange: nil, sink: StreamSink(board: board))
    }

    private let stateLock = NSLock()

    private func saveState(_ board: Board, validator: String?) {
        guard let validator, !validator.isEmpty else { return }
        stateLock.lock()
        defer { stateLock.unlock() }
        ResumeState(total: board.total, chunk: chunkSize, validator: validator, done: board.doneIndices()).save(stateURL)
    }

    // MARK: - Probe

    private struct ProbeResult {
        let finalURL: URL
        let total: Int64
        let ranges: Bool
        let validator: String?
    }

    /// `Range: bytes=0-0`: a 206 with `Content-Range: bytes 0-0/N` means pieces can be fetched; the URL after redirects
    /// is used for every piece (Debian's cloud images redirect to a mirror: no redirect per piece).
    private static func probe(_ url: URL) async throws -> ProbeResult {
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Inspect headers only: a server that ignores Range may send the entire image.
        let probe = HeaderProbe()
        let http = try await probe.fetch(request)
        let finalURL = http.url ?? url
        let validator = (http.value(forHTTPHeaderField: "ETag") ?? http.value(forHTTPHeaderField: "Last-Modified"))
        if http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
           let total = parseTotal(range), total > 0 {
            return ProbeResult(finalURL: finalURL, total: total, ranges: true, validator: validator)
        }
        guard http.statusCode == 200 else { throw Failure.http(http.statusCode) }
        return ProbeResult(finalURL: finalURL, total: http.expectedContentLength, ranges: false, validator: validator)
    }

    /// `bytes 0-0/12345` → 12345.
    static func parseTotal(_ contentRange: String) -> Int64? {
        guard let slash = contentRange.lastIndex(of: "/") else { return nil }
        return Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }

    /// `bytes 100-199/12345` → 100.
    static func parseStart(_ contentRange: String) -> Int64? {
        let trimmed = contentRange.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes "), let dash = trimmed.firstIndex(of: "-") else { return nil }
        return Int64(trimmed[trimmed.index(trimmed.startIndex, offsetBy: 6)..<dash].trimmingCharacters(in: .whitespaces))
    }
}

// MARK: - Shared state

/// Who has each piece, which byte ranges the connections are fetching, bytes received, the contiguous prefix the
/// hasher may read. Thread-safe.
///
/// Pieces (`chunk` bytes) are the unit of the resume state and of the background hand-off. In front, a connection
/// fetches a *segment*: a byte range that starts as one whole piece and can be cut in two (`next`), so an idle
/// connection takes over the second half of the slowest range. Bytes are counted per piece as they are written; a
/// piece is done when all of its bytes are.
private final class Board: @unchecked Sendable {
    enum Owner { case nobody, foreground, background, done }
    enum Next { case segment(Int), wait, finished }

    private struct Segment {
        /// Written up to here (absolute offset).
        var cursor: Int64
        /// Promised to a write in progress up to here (≥ cursor).
        var reserved: Int64
        /// Exclusive; lowered when the range is split.
        var end: Int64
    }

    let total: Int64
    let chunk: Int64
    /// A range is split only when both halves get at least this much.
    let minimumSplit: Int64
    /// One plain stream (no pieces): the readable prefix is what has been written.
    let streaming: Bool
    private let condition = NSCondition()
    private var owners: [Owner]
    private var written: [Int64]
    private var segments: [Int: Segment] = [:]
    private var nextSegmentID = 1
    private var paused = false
    private var frontierPiece = 0
    private var streamed: Int64 = 0
    private var streamFinished = false
    private var _received: Int64
    private var _failure: Error?

    init(total: Int64, chunk: Int64, done: [Bool], received: Int64, streaming: Bool, minimumSplit: Int64 = 512 << 10) {
        self.total = total
        self.chunk = chunk
        self.streaming = streaming
        self.minimumSplit = max(64 << 10, minimumSplit)
        self.owners = done.map { $0 ? .done : .nobody }
        self.written = []
        self._received = received
        self.written = done.indices.map { done[$0] ? length(of: $0) : 0 }
        advanceFrontier()
    }

    private func advanceFrontier() {
        while frontierPiece < owners.count, owners[frontierPiece] == .done { frontierPiece += 1 }
    }

    private func length(of index: Int) -> Int64 { min(chunk, total - Int64(index) * chunk) }

    var received: Int64 { condition.lock(); defer { condition.unlock() }; return _received }
    var failure: Error? { condition.lock(); defer { condition.unlock() }; return _failure }
    /// Connections fetching right now.
    var activeSegments: Int { condition.lock(); defer { condition.unlock() }; return segments.count }

    /// Plain stream only (no pieces).
    func add(_ bytes: Int64) {
        condition.lock(); _received += bytes; condition.unlock()
    }

    /// A whole free piece, else the second half of the range with the most bytes left, else wait.
    func next() -> Next {
        condition.lock(); defer { condition.unlock() }
        if _failure != nil || !owners.contains(where: { $0 != .done }) { return .finished }
        if paused { return .wait }
        if let index = owners.firstIndex(of: .nobody) {
            owners[index] = .foreground
            let start = Int64(index) * chunk
            return .segment(add(Segment(cursor: start, reserved: start, end: start + length(of: index))))
        }
        guard let (victim, segment) = segments.max(by: { $0.value.end - $0.value.reserved < $1.value.end - $1.value.reserved }),
              segment.end - segment.reserved >= 2 * minimumSplit else { return .wait }
        // Half of what is left, on a 64 KiB boundary.
        let middle = (segment.reserved + (segment.end - segment.reserved) / 2) & ~Int64((64 << 10) - 1)
        guard middle - segment.reserved >= minimumSplit / 2, segment.end - middle >= minimumSplit / 2 else { return .wait }
        segments[victim]!.end = middle
        return .segment(add(Segment(cursor: middle, reserved: middle, end: segment.end)))
    }

    private func add(_ segment: Segment) -> Int {
        let id = nextSegmentID
        nextSegmentID += 1
        segments[id] = segment
        return id
    }

    /// Where segment `id` continues and where it ends; nil when it is gone (handed to the background transfer).
    func position(of id: Int) -> (Int64, Int64)? {
        condition.lock(); defer { condition.unlock() }
        guard _failure == nil, let segment = segments[id] else { return nil }
        return (segment.cursor, segment.end)
    }

    func endSegment(_ id: Int) {
        condition.lock(); segments[id] = nil; condition.unlock()
    }

    /// How many of `count` bytes at the segment's write position may be written (0: its range is over or gone).
    func reserve(_ id: Int, _ count: Int) -> Int {
        condition.lock(); defer { condition.unlock() }
        guard _failure == nil, let segment = segments[id] else { return 0 }
        let allowed = Int(max(0, min(Int64(count), segment.end - segment.reserved)))
        segments[id]!.reserved += Int64(allowed)
        return allowed
    }

    /// A reservation that was not written (I/O error).
    func release(_ id: Int, _ count: Int) {
        condition.lock()
        if segments[id] != nil { segments[id]!.reserved -= Int64(count) }
        condition.unlock()
    }

    /// `count` bytes written at the segment's cursor. True when that finished a piece.
    func commit(_ id: Int, _ count: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard let segment = segments[id] else { return false }
        var from = segment.cursor
        let to = segment.cursor + Int64(count)
        segments[id]!.cursor = to
        var finished = false
        while from < to {
            let index = Int(from / chunk)
            let pieceEnd = min(Int64(index + 1) * chunk, total)
            let part = min(to, pieceEnd) - from
            // Bytes of a piece the background transfer already finished are not counted twice.
            if owners[index] != .done {
                written[index] += part
                _received += part
                if written[index] >= length(of: index) {
                    owners[index] = .done
                    finished = true
                }
            }
            from += part
        }
        if finished {
            advanceFrontier()
            condition.broadcast()
        }
        return finished
    }

    /// Marks `index` done; true the first time (background transfer: the bytes not counted yet are added).
    func complete(_ index: Int, viaHandoff: Bool) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard index >= 0, index < owners.count, owners[index] != .done else { return false }
        owners[index] = .done
        _received += length(of: index) - written[index]
        written[index] = length(of: index)
        advanceFrontier()
        condition.broadcast()
        return true
    }

    func pause() {
        condition.lock(); paused = true; condition.unlock()
    }

    /// Every piece not done goes to the background transfer, whole: its bytes written so far stop counting (the
    /// background transfer fetches the piece from its start) and every segment ends.
    func handOff() -> [Int] {
        condition.lock(); defer { condition.unlock() }
        segments.removeAll()
        var pieces: [Int] = []
        for index in owners.indices where owners[index] != .done {
            owners[index] = .background
            _received -= written[index]
            written[index] = 0
            pieces.append(index)
        }
        return pieces
    }

    func resumeForeground() {
        condition.lock()
        paused = false
        for index in owners.indices where owners[index] == .background { owners[index] = .nobody }
        condition.unlock()
    }

    func drop(_ index: Int) {
        condition.lock()
        if index >= 0, index < owners.count, owners[index] == .background { owners[index] = .nobody }
        condition.unlock()
    }

    func doneIndices() -> [Int] {
        condition.lock(); defer { condition.unlock() }
        return owners.indices.filter { owners[$0] == .done }
    }

    func advanceStream(by bytes: Int64) {
        condition.lock(); streamed += bytes; condition.broadcast(); condition.unlock()
    }

    func finishStream() {
        condition.lock(); streamFinished = true; condition.broadcast(); condition.unlock()
    }

    func fail(_ error: Error) {
        condition.lock(); if _failure == nil { _failure = error }; condition.broadcast(); condition.unlock()
    }

    /// Blocks until bytes past `offset` may be read: returns how far, or nil when there is nothing more (end or failure).
    func waitReadable(past offset: Int64) -> Int64? {
        condition.lock(); defer { condition.unlock() }
        while true {
            if _failure != nil { return nil }
            if streaming {
                if streamed > offset { return streamed }
                if streamFinished { return nil }
            } else {
                let limit = min(Int64(frontierPiece) * chunk, total)
                if limit > offset { return limit }
                if limit >= total { return nil }
            }
            condition.wait()
        }
    }
}

/// Where a fetcher's bytes go and how far it may write.
protocol ByteSink: AnyObject {
    /// How many of `count` bytes may be written at the current position (fewer: the range ends there).
    func reserve(_ count: Int) -> Int
    func commit(_ count: Int)
    /// Reserved, not written.
    func release(_ count: Int)
}

/// One segment of the board.
private final class SegmentSink: ByteSink {
    private let board: Board
    private let id: Int
    private let pieceFinished: () -> Void

    init(board: Board, id: Int, pieceFinished: @escaping () -> Void) {
        self.board = board
        self.id = id
        self.pieceFinished = pieceFinished
    }

    func reserve(_ count: Int) -> Int { board.reserve(id, count) }
    func commit(_ count: Int) { if board.commit(id, count) { pieceFinished() } }
    func release(_ count: Int) { board.release(id, count) }
}

/// The plain stream: no limit, the hasher follows what was written.
private final class StreamSink: ByteSink {
    private let board: Board
    init(board: Board) { self.board = board }
    func reserve(_ count: Int) -> Int { count }
    func commit(_ count: Int) {
        board.add(Int64(count))
        board.advanceStream(by: Int64(count))
    }
    func release(_ count: Int) {}
}

/// Reads the file from the start as far as the board allows and feeds the digest, on its own thread.
private final class HashFollower: @unchecked Sendable {
    private let fd: Int32
    private let board: Board
    private let digest: StreamingDigest
    private let finished = DispatchSemaphore(value: 0)
    private(set) var result = ""

    init(fd: Int32, board: Board, digest: StreamingDigest) {
        self.fd = fd
        self.board = board
        self.digest = digest
    }

    func start() {
        let thread = Thread { [self] in
            let size = 4 << 20
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            defer { buffer.deallocate() }
            var offset: Int64 = 0
            while let limit = board.waitReadable(past: offset) {
                while offset < limit {
                    let want = Int(min(Int64(size), limit - offset))
                    let n = pread(fd, buffer, want, off_t(offset))
                    if n <= 0 { board.fail(SegmentedDownloader.Failure.file("read \(errno)")); break }
                    digest.update(UnsafeRawBufferPointer(start: buffer, count: n))
                    offset += Int64(n)
                }
            }
            result = digest.hexDigest()
            finished.signal()
        }
        thread.name = "3012.download.hash"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func join() { finished.wait() }
}

/// A one-shot request that stops at headers, including when the server ignores Range.
private final class HeaderProbe: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var task: URLSessionDataTask?
    private var cancelled = false

    func fetch(_ request: URLRequest) async throws -> HTTPURLResponse {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if cancelled || Task.isCancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                continuation = cont
                let task = session.dataTask(with: request)
                self.task = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            cancelled = true
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }

    private func finish(_ result: Result<HTTPURLResponse, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let cancelled = self.cancelled
        lock.unlock()
        if cancelled { cont?.resume(throwing: CancellationError()) }
        else { cont?.resume(with: result) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        if let http = response as? HTTPURLResponse { finish(.success(http)) }
        else { finish(.failure(SegmentedDownloader.Failure.http(0))) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(.failure(error ?? SegmentedDownloader.Failure.http(0)))
    }
}

/// One connection's worth of requests (its own session), batching small callbacks into disk writes. Each write is
/// first reserved with the sink: when the sink's range has been cut short (another connection took its second half),
/// the write stops at the new end and the request is ended as a success.
private final class PieceFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let fd: Int32
    private var session: URLSession!
    private let lock = NSLock()
    private var offset: Int64 = 0
    private var written: Int64 = 0
    private var expectedStart: Int64?
    private var failure: Error?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var task: URLSessionDataTask?
    // Accessed only on the serial delegate queue. Unflushed bytes are never published to the board/hasher.
    private let writeBufferSize = 256 << 10
    private var pending = Data()
    private var sink: ByteSink?
    /// The sink's range ended inside this response: the rest is not needed.
    private var reachedEnd = false

    /// Bytes written by the last (possibly failed) fetch.
    var lastWritten: Int64 { lock.lock(); defer { lock.unlock() }; return written }

    init(fd: Int32) {
        self.fd = fd
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.timeoutIntervalForRequest = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        // A network change (Wi-Fi ↔ cellular) waits for the new path instead of failing the piece at once.
        #if canImport(Darwin)
        configuration.waitsForConnectivity = true
        #endif
        configuration.timeoutIntervalForResource = 600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "3012.download.piece"
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    /// Fetches `range` (or everything) into the file at the range's start; returns the bytes written.
    func fetch(url: URL, range: ClosedRange<Int64>?, ifRange: String?, sink: ByteSink) async throws -> Int64 {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
            // The file changed on the server since the probe: a 200 with the whole new file instead of a mixed file.
            if let ifRange, !ifRange.isEmpty { request.setValue(ifRange, forHTTPHeaderField: "If-Range") }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                offset = range?.lowerBound ?? 0
                expectedStart = range?.lowerBound
                written = 0
                failure = nil
                continuation = cont
                let task = session.dataTask(with: request)
                self.task = task
                let cancelled = Task.isCancelled
                lock.unlock()
                // `sink`, `reachedEnd` and `pending` belong to the delegate queue.
                session.delegateQueue.addOperation {
                    self.sink = sink
                    self.reachedEnd = false
                    self.pending.removeAll(keepingCapacity: true)
                    if cancelled { task.cancel() }
                    task.resume()
                }
            }
        } onCancel: {
            lock.lock(); let task = self.task; lock.unlock()
            task?.cancel()
        }
    }

    func close() { session.invalidateAndCancel() }

    /// Stops the request in flight (the background hand-off); `fetch` then throws.
    func cancelCurrent() {
        lock.lock(); let task = self.task; lock.unlock()
        task?.cancel()
    }

    /// For tests: the sink used by delegate calls made directly.
    func useSink(_ sink: ByteSink) {
        self.sink = sink
        reachedEnd = false
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        var problem: Error?
        lock.lock()
        if let start = expectedStart {
            if status != 206 {
                problem = (200..<300).contains(status) ? SegmentedDownloader.Failure.badRange : SegmentedDownloader.Failure.http(status)
            } else if let header = http?.value(forHTTPHeaderField: "Content-Range"),
                      SegmentedDownloader.parseStart(header) != start {
                problem = SegmentedDownloader.Failure.badRange
            }
        } else if !(200..<300).contains(status) {
            problem = SegmentedDownloader.Failure.http(status)
        }
        failure = problem
        lock.unlock()
        completionHandler(problem == nil ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !reachedEnd else { return }
        do {
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var consumed = 0
                while consumed < raw.count, !reachedEnd {
                    let count = min(writeBufferSize - pending.count, raw.count - consumed)
                    pending.append(UnsafeRawBufferPointer(rebasing: raw[consumed..<(consumed + count)]).bindMemory(to: UInt8.self))
                    consumed += count
                    if pending.count == writeBufferSize { try flushPending() }
                }
            }
        } catch {
            pending.removeAll(keepingCapacity: true)
            lock.lock(); failure = error; lock.unlock()
            dataTask.cancel()
            return
        }
        if reachedEnd { dataTask.cancel() }
    }

    /// Writes what the sink allows and publishes only bytes actually written, including a partial write before an
    /// I/O failure. Sets `reachedEnd` when the sink's range ends inside the buffer.
    private func flushPending() throws {
        guard !pending.isEmpty else { return }
        let allowed = sink?.reserve(pending.count) ?? pending.count
        if allowed < pending.count { reachedEnd = true }
        lock.lock(); let at = offset + written; lock.unlock()
        var done = 0
        defer {
            if done > 0 {
                lock.lock(); written += Int64(done); lock.unlock()
                sink?.commit(done)
            }
            if allowed > done { sink?.release(allowed - done) }
            pending.removeAll(keepingCapacity: true)
        }
        try pending.withUnsafeBytes { raw in
            while done < allowed {
                let n = pwrite(fd, raw.baseAddress! + done, allowed - done, off_t(at + Int64(done)))
                if n <= 0 {
                    if n < 0, errno == EINTR { continue }
                    throw SegmentedDownloader.Failure.file(String(cString: strerror(errno)))
                }
                done += n
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Flush the final short block on success; a failed/cancelled request is retried from the last written byte.
        lock.lock(); let failed = failure != nil; lock.unlock()
        if error == nil && !failed && !reachedEnd {
            do { try flushPending() }
            catch { lock.lock(); failure = error; lock.unlock() }
        }
        pending.removeAll(keepingCapacity: true)
        lock.lock()
        let cont = continuation
        continuation = nil
        let result = written
        // Cancelled by this fetcher because the range ended: a success.
        let problem = failure ?? (reachedEnd ? nil : error)
        lock.unlock()
        sink = nil
        if let problem { cont?.resume(throwing: problem) } else { cont?.resume(returning: result) }
    }
}

/// What survives an interruption: finished pieces of one exact file.
private struct ResumeState: Codable {
    let total: Int64
    let chunk: Int64
    let validator: String
    let done: [Int]

    static func load(_ url: URL) -> ResumeState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ResumeState.self, from: data)
    }

    func save(_ url: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
