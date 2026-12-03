import Foundation

/// Tells the explorer that the listing of a shown folder changed: a file added, removed or renamed by the agent, the
/// VM (its shared folders are written by this same process), a git command or the Files app. It uses the kernel's
/// vnode events on each folder (no polling), watches at most `limit` folders (the root and the ones on screen),
/// and calls `onChange` once per burst, after things have been quiet for `quiet` seconds.
final class WorkspaceTreeWatcher {
    private let queue = DispatchQueue(label: "3012.workspace.watch", qos: .utility)
    private var sources: [String: DispatchSourceFileSystemObject] = [:]
    private var pending: DispatchWorkItem?
    private let limit: Int
    private let quiet: TimeInterval
    private let onChange: () -> Void

    init(limit: Int = 64, quiet: TimeInterval = 0.7, onChange: @escaping () -> Void) {
        self.limit = limit
        self.quiet = quiet
        self.onChange = onChange
    }

    deinit {
        let open = sources
        queue.async { open.values.forEach { $0.cancel() } }
    }

    /// Watches exactly these folders (the first `limit` of them), keeping the ones already watched.
    func watch(_ paths: [String]) {
        let wanted = Array(paths.prefix(limit))
        queue.async { [weak self] in
            guard let self else { return }
            let keep = Set(wanted)
            for (path, source) in self.sources where !keep.contains(path) {
                source.cancel()
                self.sources[path] = nil
            }
            for path in wanted where self.sources[path] == nil {
                let fd = open(path, O_EVTONLY)
                guard fd >= 0 else { continue }
                let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                                                                       eventMask: [.write, .delete, .rename, .link, .extend],
                                                                       queue: self.queue)
                source.setEventHandler { [weak self] in self?.changed() }
                source.setCancelHandler { close(fd) }
                source.resume()
                self.sources[path] = source
            }
        }
    }

    func stop() { watch([]) }

    /// On the watch queue: restart the quiet period; report on the main queue when it ends.
    private func changed() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async { self.onChange() }
        }
        pending = work
        queue.asyncAfter(deadline: .now() + quiet, execute: work)
    }
}
