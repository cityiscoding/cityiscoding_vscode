import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The system-run part of a VM image download: pieces a `SegmentedDownloader` hands over when the app leaves the
/// screen go to a background `URLSession`. iOS's transfer daemon (nsurlsessiond) keeps fetching them while the app is
/// suspended, and even after iOS ended it for memory; it relaunches or wakes the app in the background when they are
/// done (`application(_:handleEventsForBackgroundURLSession:completionHandler:)`). Each finished piece is written into
/// the `.part` file right away and recorded (in the running download, or in its `.state` file), so the next run, or
/// the one still waiting, finds it done. A user who swipes the app away from the app switcher stops these transfers:
/// that is iOS's rule for background sessions.
final class BackgroundPieceService: NSObject, URLSessionDownloadDelegate, PieceHandoff, @unchecked Sendable {
    static let shared = BackgroundPieceService()
    static let identifier = "com.cityiscoding.vm-download"
    private static let pendingKey = "3012.download.backgroundPending"

    /// iOS's completion handler for the events of this session, from the app delegate; called once they are handled.
    private let lock = NSLock()
    private var eventsCompletion: (() -> Void)?
    /// Task identifiers whose piece was written (didCompleteWithError then must not drop it).
    private var written: Set<Int> = []

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        // Started while the app is still in front: the transfers run at once, not when the system finds it convenient.
        configuration.isDiscretionary = false
        #if os(iOS)
        configuration.sessionSendsLaunchEvents = true
        #endif
        configuration.httpMaximumConnectionsPerHost = 8
        configuration.allowsCellularAccess = true
        configuration.timeoutIntervalForResource = 24 * 3600
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.name = "3012.download.background"
        return URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }()

    private func log(_ text: String, level: String = "info") {
        AppDiagnosticLog.shared.record("download", text, level: level)
    }

    /// At launch: reconnects to transfers an earlier process left running, so their results are collected.
    func activateIfPending() {
        guard UserDefaults.standard.bool(forKey: Self.pendingKey) else { return }
        _ = session
    }

    /// From the app delegate: iOS woke or relaunched the app for this session's events.
    func handleEvents(completion: @escaping () -> Void) {
        lock.lock(); eventsCompletion = completion; lock.unlock()
        _ = session
    }

    // MARK: PieceHandoff

    func take(_ pieces: [PieceJob], of job: HandoffJob) {
        UserDefaults.standard.set(true, forKey: Self.pendingKey)
        for piece in pieces {
            var request = URLRequest(url: job.url)
            request.setValue("bytes=\(piece.start)-\(piece.start + piece.length - 1)", forHTTPHeaderField: "Range")
            request.setValue(job.validator, forHTTPHeaderField: "If-Range")
            let task = session.downloadTask(with: request)
            task.taskDescription = Self.describe(piece, job)
            task.countOfBytesClientExpectsToReceive = piece.length
            task.resume()
        }
        log("app in the background: \(pieces.count) piece(s) of \(URL(fileURLWithPath: job.partialPath).lastPathComponent) handed to iOS's background transfer")
    }

    func cancel(partialPath: String) {
        session.getAllTasks { tasks in
            for task in tasks where Self.decode(task.taskDescription)?.1.partialPath == partialPath { task.cancel() }
        }
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let (piece, job) = Self.decode(downloadTask.taskDescription) else { return }
        let http = downloadTask.response as? HTTPURLResponse
        // If-Range: a changed file comes back whole (200): never mixed into the old one.
        guard http?.statusCode == 206,
              let range = http?.value(forHTTPHeaderField: "Content-Range"),
              SegmentedDownloader.parseStart(range) == piece.start else {
            log("background piece \(piece.index): HTTP \(http?.statusCode ?? 0), dropped", level: "warning")
            SegmentedDownloader.handoffDropped(piece.index, of: job)
            return
        }
        do {
            // The file at `location` is gone when this returns: copied into place now.
            try SegmentedDownloader.writePiece(from: location, intoPartialAt: job.partialPath, offset: piece.start, length: piece.length)
            lock.lock(); written.insert(downloadTask.taskIdentifier); lock.unlock()
            SegmentedDownloader.handoffFinished(piece.index, of: job)
        } catch {
            log("background piece \(piece.index): \(error.localizedDescription)", level: "warning")
            SegmentedDownloader.handoffDropped(piece.index, of: job)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let wrote = written.remove(task.taskIdentifier) != nil; lock.unlock()
        guard !wrote, let (piece, job) = Self.decode(task.taskDescription) else { return }
        if let error = error as NSError?, error.code != NSURLErrorCancelled {
            log("background piece \(piece.index): \(error.localizedDescription)", level: "warning")
        }
        SegmentedDownloader.handoffDropped(piece.index, of: job)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            if tasks.isEmpty { UserDefaults.standard.set(false, forKey: Self.pendingKey) }
            self.lock.lock(); let completion = self.eventsCompletion; self.eventsCompletion = nil; self.lock.unlock()
            if let completion { DispatchQueue.main.async { completion() } }
        }
    }

    // MARK: Task descriptions (survive a relaunch: the session gives back the tasks, not our memory)

    private struct TaskInfo: Codable {
        let piece: PieceJob
        let job: HandoffJob
    }

    private static func describe(_ piece: PieceJob, _ job: HandoffJob) -> String? {
        (try? JSONEncoder().encode(TaskInfo(piece: piece, job: job))).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func decode(_ text: String?) -> (PieceJob, HandoffJob)? {
        guard let data = text?.data(using: .utf8), let info = try? JSONDecoder().decode(TaskInfo.self, from: data) else { return nil }
        return (info.piece, info.job)
    }
}
