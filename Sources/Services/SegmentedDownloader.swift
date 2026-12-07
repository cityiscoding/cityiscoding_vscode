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
///   `URLSession` (its own connection: one session would multiplex every range over one HTTP/2 connection);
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
    private let makeDigest: () -> StreamingDigest
    private let onProgress: @Sendable (Progress) -> Void
    private weak var handoff: PieceHandoff?
    private var stateURL: URL { partial.appendingPathExtension("state") }
    private static func stateURL(for partialPath: String) -> URL {
        URL(fileURLWithPath: partialPath).appendingPathExtension("state")
    }

    init(source: URL, partial: URL, connections: Int = 8, chunkSize: Int64 = 8 << 20, handoff: PieceHandoff? = nil,
         makeDigest: @escaping () -> StreamingDigest, onProgress: @escaping @Sendable (Progress) -> Void) {
        self.source = source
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

        let board = Board(total: total, chunk: chunkSize, done: done, received: resumed, streaming: !segmented)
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
                onProgress(Progress(received: bytes, total: total, bytesPerSecond: rate, connections: workers))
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

    /// One connection: takes the lowest piece nobody has, fetches it, repeats; waits while the app is in the
    /// background (pieces are with the background transfer) or while only pieces held elsewhere are left. A failed
    /// piece is retried with backoff on the same connection (up to 5 times) before the whole download fails.
    private func work(fd: Int32, url: URL, validator: String?, board: Board) async throws {
        let fetcher = PieceFetcher(fd: fd) { board.add($0) }
        track(fetcher, true)
        defer {
            track(fetcher, false)
            fetcher.close()
        }
        while true {
            let index: Int
            switch board.next() {
            case .finished: return
            case .wait:
                try await Task.sleep(nanoseconds: 300_000_000)
                continue
            case .piece(let claimed): index = claimed
            }
            let start = Int64(index) * chunkSize
            let end = min(start + chunkSize, board.total) - 1
            var attempt = 0
            var finished = false
            while !finished {
                try Task.checkCancellation()
                do {
                    let got = try await fetcher.fetch(url: url, range: start...end, ifRange: validator)
                    guard got == end - start + 1 else { throw Failure.shortPiece(expected: end - start + 1, got: got) }
                    finished = true
                } catch {
                    board.add(-fetcher.lastWritten)
                    // Stopped for the background hand-off (or the piece is no longer ours): not a failure.
                    if !board.ownedByForeground(index) { break }
                    attempt += 1
                    if case Failure.http(let code) = error, (400..<500).contains(code), code != 408, code != 429 { throw error }
                    if case Failure.badRange = error { throw error }
                    if error is CancellationError || Task.isCancelled || attempt >= 5 { throw error }
                    try await Task.sleep(nanoseconds: UInt64(attempt * attempt) * 500_000_000)
                }
            }
            if finished, board.complete(index, viaHandoff: false) { saveState(board, validator: validator) }
        }
    }

    /// The server ignores ranges (or gave no size): one plain stream, written in order.
    private func stream(fd: Int32, url: URL, board: Board) async throws {
        let fetcher = PieceFetcher(fd: fd) { written in
            board.add(written)
            board.advanceStream(by: written)
        }
        defer { fetcher.close() }
        _ = try await fetcher.fetch(url: url, range: nil, ifRange: nil)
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

/// Who has each piece, bytes received, the contiguous prefix the hasher may read. Thread-safe.
private final class Board: @unchecked Sendable {
    enum Owner { case nobody, foreground, background, done }
    enum Next { case piece(Int), wait, finished }

    let total: Int64
    let chunk: Int64
    /// One plain stream (no pieces): the readable prefix is what has been written.
    let streaming: Bool
    private let condition = NSCondition()
    private var owners: [Owner]
    private var paused = false
    private var frontierPiece = 0
    private var streamed: Int64 = 0
    private var streamFinished = false
    private var _received: Int64
    private var _failure: Error?

    init(total: Int64, chunk: Int64, done: [Bool], received: Int64, streaming: Bool) {
        self.total = total
        self.chunk = chunk
        self.streaming = streaming
        self.owners = done.map { $0 ? .done : .nobody }
        self._received = received
        advanceFrontier()
    }

    private func advanceFrontier() {
        while frontierPiece < owners.count, owners[frontierPiece] == .done { frontierPiece += 1 }
    }

    private func length(of index: Int) -> Int64 { min(chunk, total - Int64(index) * chunk) }

    var received: Int64 { condition.lock(); defer { condition.unlock() }; return _received }
    var failure: Error? { condition.lock(); defer { condition.unlock() }; return _failure }

    func add(_ bytes: Int64) {
        condition.lock(); _received += bytes; condition.unlock()
    }

    func next() -> Next {
        condition.lock(); defer { condition.unlock() }
        if _failure != nil || !owners.contains(where: { $0 != .done }) { return .finished }
        if paused { return .wait }
        guard let index = owners.firstIndex(of: .nobody) else { return .wait }
        owners[index] = .foreground
        return .piece(index)
    }

    func ownedByForeground(_ index: Int) -> Bool {
        condition.lock(); defer { condition.unlock() }
        return owners[index] == .foreground && !paused
    }

    /// Marks `index` done; true the first time. A piece from the background transfer adds its bytes here (foreground
    /// pieces count as they arrive).
    func complete(_ index: Int, viaHandoff: Bool) -> Bool {
        condition.lock(); defer { condition.unlock() }
        guard index >= 0, index < owners.count, owners[index] != .done else { return false }
        owners[index] = .done
        if viaHandoff { _received += length(of: index) }
        advanceFrontier()
        condition.broadcast()
        return true
    }

    func pause() {
        condition.lock(); paused = true; condition.unlock()
    }

    /// Every piece not done goes to the background transfer.
    func handOff() -> [Int] {
        condition.lock(); defer { condition.unlock() }
        var pieces: [Int] = []
        for index in owners.indices where owners[index] != .done {
            owners[index] = .background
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

/// One connection's worth of requests (its own session), batching small callbacks into disk writes.
private final class PieceFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let fd: Int32
    private let onWritten: (Int64) -> Void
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

    /// Bytes written by the last (possibly failed) fetch.
    var lastWritten: Int64 { lock.lock(); defer { lock.unlock() }; return written }

    init(fd: Int32, onWritten: @escaping (Int64) -> Void) {
        self.fd = fd
        self.onWritten = onWritten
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

    func fetch(url: URL, range: ClosedRange<Int64>?, ifRange: String?) async throws -> Int64 {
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
                if cancelled { task.cancel() }
                task.resume()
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
        do {
            try data.withUnsafeBytes { raw in
                var consumed = 0
                while consumed < raw.count {
                    let count = min(writeBufferSize - pending.count, raw.count - consumed)
                    pending.append(contentsOf: raw.bindMemory(to: UInt8.self)[consumed..<(consumed + count)])
                    consumed += count
                    if pending.count == writeBufferSize { try flushPending() }
                }
            }
        } catch {
            pending.removeAll(keepingCapacity: true)
            lock.lock(); failure = error; lock.unlock()
            dataTask.cancel()
        }
    }

    /// Publishes only bytes actually written, including a partial write before an I/O failure.
    private func flushPending() throws {
        guard !pending.isEmpty else { return }
        lock.lock(); let at = offset + written; lock.unlock()
        var done = 0
        defer {
            if done > 0 {
                lock.lock(); written += Int64(done); lock.unlock()
                onWritten(Int64(done))
            }
        }
        try pending.withUnsafeBytes { raw in
            while done < raw.count {
                let n = pwrite(fd, raw.baseAddress! + done, raw.count - done, off_t(at + Int64(done)))
                if n <= 0 {
                    if errno == EINTR { continue }
                    throw SegmentedDownloader.Failure.file(String(cString: strerror(errno)))
                }
                done += n
            }
        }
        pending.removeAll(keepingCapacity: true)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Flush the final short block only on success; failed/cancelled pieces are retried from their start.
        lock.lock(); let failed = failure != nil; lock.unlock()
        if error == nil && !failed {
            do { try flushPending() }
            catch { lock.lock(); failure = error; lock.unlock() }
        }
        pending.removeAll(keepingCapacity: true)
        lock.lock()
        let cont = continuation
        continuation = nil
        let result = written
        let problem = failure ?? error
        lock.unlock()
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
