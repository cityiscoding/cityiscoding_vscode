import SwiftUI
import UIKit
import SwiftTerm

/// One Alpine Linux terminal tab: a SwiftTerm view bound to a process in the emulated kernel.
/// The session owns its TerminalView so scrollback survives tab switches.
@MainActor
public final class AlpineTerminalSession: NSObject, ObservableObject, Identifiable, TerminalViewDelegate {
    public let id = UUID()
    @Published public var title: String
    @Published public private(set) var isRunning = false
    public let terminalView: TerminalView
    private var process: AlpineProcess?
    private var ctrlSticky = false
    private weak var ctrlButton: UIButton?
    /// Wraps plain URLs in OSC 8 hyperlinks so they are underlined inline and tappable (copy / open).
    private let linkDecorator = TerminalLinkDecorator()
    /// Links this tab printed (for the LINK key) and browser-open requests from the guest's xdg-open shim.
    private var linkHarvester = TerminalLinkHarvester()
    private var started = false
    private var startTask: Task<Void, Never>?
    private var generation = 0
    /// Last folder the shell reported (OSC 7 from the prompt); saved so the tab re-opens in the same place.
    public private(set) var lastKnownCwd: String = "/root"
    /// Bumped on every chunk of output: lets readers such as the PiP window skip re-reading an unchanged screen.
    public private(set) var outputRevision = 0
    /// The codespace this tab's shell is connected to (`cityiscoding-cs shell`, which marks its start and end in the
    /// output), nil for a shell of the VM.
    @Published public private(set) var codespace: String?
    /// The tab's own name, shown again (and saved) when its codespace shell ends.
    public let plainTitle: String
    private var codespaceScanner = CodespaceMarkerScanner()
    /// Output of the previous run, replayed (dimmed) when the tab is restored after the app was closed.
    var restoredTranscript: String?
    var restoredAt: Date?
    /// Text written before the terminal had a real width: SwiftTerm does not reflow, so the previous-session
    /// transcript fed into the zero-frame view stayed wrapped at 1–2 columns. Held until `sizeChanged` reports a
    /// usable width (or the shell starts).
    private var pendingText: String?

    private func emit(_ text: String) {
        if pendingText == nil, terminalView.getTerminal().cols >= Self.minimumFeedCols {
            terminalView.feed(text: text)
        } else {
            pendingText = (pendingText ?? "") + text
        }
    }

    private func flushPendingText() {
        guard let text = pendingText else { return }
        pendingText = nil
        terminalView.feed(text: text)
    }

    private static let minimumFeedCols = 20

    private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd/MM HH:mm"
        return formatter
    }()

    /// tmux session that keeps this tab's shell and processes alive in the terminal VM.
    public let persistentName: String

    public init(title: String, persistentName: String? = nil) {
        self.title = title
        self.plainTitle = title
        self.persistentName = persistentName ?? ("t" + String(UUID().uuidString.prefix(8)).lowercased())
        self.terminalView = TerminalView(frame: .zero)
        super.init()
        terminalView.terminalDelegate = self
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        // SwiftTerm positions rows from contentOffset alone; automatic safe-area insets pushed the last rows (the
        // prompt) under the home indicator / panel edge.
        terminalView.contentInsetAdjustmentBehavior = .never
        // The key row is part of the terminal panel (AlpineTerminalHost), pinned right above the keyboard. As an
        // input accessory view it floated over the last rows on iOS 26 (the keyboard layout guide no longer counts
        // it). An empty accessory also removes SwiftTerm's own key row.
        terminalView.inputAccessoryView = UIView(frame: .zero)
        // Links: always underlined (the decorator marks plain URLs as explicit links); a tap offers copy / open.
        terminalView.linkHighlightMode = .always
        terminalView.linkReporting = .implicit
    }

    @MainActor
    public func start(cwd: String) {
        guard !started, !closing else { return }
        generation += 1
        let currentGeneration = generation
        started = true
        lastKnownCwd = cwd
        let tv = terminalView
        if let old = restoredTranscript, !old.isEmpty {
            let stamp = restoredAt.map { Self.stampFormatter.string(from: $0) } ?? ""
            let body = old.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n")
            emit("\u{001B}[2m" + body + "\r\n── " + stamp + " · phiên trước / previous session ──\u{001B}[0m\r\n")
        }
        restoredTranscript = nil
        let inVM = AlpineRuntimeService.shared.usesVM
        let system = inVM ? VirtualMachineService.shared.terminalDistro.name : "Alpine Linux"
        emit("\u{001B}[1;36m" + system + "\u{001B}[0m " + (inVM ? "(máy ảo QEMU, ổ đĩa riêng)" : "on Cityiscoding") + "\r\n")
        startTask = Task { @MainActor in
            let service = AlpineRuntimeService.shared
            let ok = await service.prepare { [weak self] message in
                self?.emit(message + "\r\n")
            }
            guard !Task.isCancelled, !self.closing, self.generation == currentGeneration else { return }
            guard ok else {
                var detail = "Alpine chưa sẵn sàng."
                if case .failed(let reason) = service.state { detail = reason }
                self.emit("\u{001B}[31m\(detail)\u{001B}[0m\r\n")
                self.started = false
                return
            }
            let term = tv.getTerminal()
            guard let p = service.startShell(cwd: cwd, cols: max(term.cols, 20), rows: max(term.rows, 5),
                                             persistentName: self.persistentName) else {
                self.emit("\u{001B}[31mKhông mở được shell Alpine.\u{001B}[0m\r\n")
                self.started = false
                return
            }
            self.process = p
            self.isRunning = true
            p.onOutput = { [weak self, weak tv] bytes in
                guard let tv else { return }
                guard let self else { tv.feed(byteArray: bytes[...]); return }
                self.flushPendingText()
                self.outputRevision &+= 1
                for event in self.codespaceScanner.feed(bytes) { self.codespaceEvent(event) }
                // A CLI asked to open a browser (xdg-open / $BROWSER shim in the VM): open Safari right away.
                for url in self.linkHarvester.feed(bytes) {
                    TerminalLinkActions.open(url, from: tv, fromVM: AlpineRuntimeService.shared.usesVM)
                }
                let alternate = tv.getTerminal().isCurrentBufferAlternate
                let out = self.linkDecorator.process(bytes, alternateScreen: alternate) { [weak tv] rest in
                    tv?.feed(byteArray: rest[...])
                }
                if !out.isEmpty { tv.feed(byteArray: out[...]) }
            }
            p.onExit = { [weak self, weak tv] status in
                guard let self else { return }
                self.isRunning = false
                self.process = nil
                self.started = false
                guard service.usesVM, !self.closing else {
                    tv?.feed(text: "\r\n\u{001B}[33m[Tiến trình đã thoát (mã \(status >> 8)) — chạm để mở lại]\u{001B}[0m\r\n")
                    return
                }
                // The SSH channel ended: if the tab's tmux session is still alive (connection dropped, app was in
                // the background), attach to it again so its processes keep going on screen.
                let name = self.persistentName
                Task { @MainActor in
                    let check = await VMGuestSSH.shared.run("tmux has-session -t \(name) 2>/dev/null && echo __alive__", timeout: 30)
                    self.reattaches = self.reattaches.filter { Date().timeIntervalSince($0) < 60 }
                    if check.output.contains("__alive__"), !self.closing, self.reattaches.count < 3 {
                        self.reattaches.append(Date())
                        tv?.feed(text: "\r\n\u{001B}[2m[đã kết nối lại phiên terminal]\u{001B}[0m\r\n")
                        self.start(cwd: self.lastKnownCwd)
                    } else {
                        tv?.feed(text: "\r\n\u{001B}[33m[Tiến trình đã thoát (mã \(status >> 8)) — chạm để mở lại]\u{001B}[0m\r\n")
                    }
                }
            }
        }
    }

    /// Types a command line once the shell is up (used to open interactive CLI screens, e.g. `claude "/agents"`).
    public func typeWhenReady(_ line: String, attempts: Int = 120) {
        guard !closing else { return }
        let currentGeneration = generation
        if let process, isRunning {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard !self.closing, self.generation == currentGeneration, self.process === process else { return }
                process.write(Array((line + "\r").utf8))
            }
            return
        }
        guard attempts > 0 else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !self.closing, self.generation == currentGeneration else { return }
            self.typeWhenReady(line, attempts: attempts - 1)
        }
    }

    /// Stops whatever is in the foreground (Ctrl+C) and runs `line`; used by the Run button's tab.
    public func runAgain(_ line: String) {
        guard let process, isRunning else {
            typeWhenReady(line)
            return
        }
        process.write([0x03])
        let currentGeneration = generation
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !self.closing, self.generation == currentGeneration, self.process === process else { return }
            process.write(Array(("clear\r" + line + "\r").utf8))
        }
    }

    @MainActor
    public func restart(cwd: String) {
        guard !isRunning else { return }
        start(cwd: cwd)
    }

    /// Recent automatic re-attaches (at most 3 a minute, so a broken session cannot loop).
    private var reattaches: [Date] = []

    /// Set when the user closes the tab: the tmux session is ended instead of re-attached.
    public private(set) var closing = false

    @MainActor
    public func terminate() {
        closing = true
        generation += 1
        startTask?.cancel()
        if AlpineRuntimeService.shared.usesVM {
            let name = persistentName
            Task { _ = await VMGuestSSH.shared.run("tmux kill-session -t \(name) 2>/dev/null; true", timeout: 20) }
        }
        process?.signal(9)
        process?.hangup()
    }

    /// Drops the tab's shell without killing its tmux session (the app is switching to another VM).
    public func detach() {
        closing = true
        generation += 1
        startTask?.cancel()
        process?.hangup()
    }

    /// Text of the shell's scrollback (normal buffer, so a full-screen editor does not hide it), newest last.
    public func transcriptTail(maxLines: Int = 300, maxChars: Int = 60_000) -> String {
        let data = terminalView.getTerminal().getBufferAsData(kind: .normal, encoding: .utf8)
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if lines.count > maxLines { lines = Array(lines.suffix(maxLines)) }
        var text = lines.joined(separator: "\n")
        if text.count > maxChars { text = String(text.suffix(maxChars)) }
        return text
    }

    /// `file://localhost/workspace/My%20Proj` (or a bare path) -> `/workspace/My Proj`.
    static func path(fromOSC7 value: String) -> String? {
        var text = value
        if text.hasPrefix("file://") {
            text.removeFirst("file://".count)
            guard let slash = text.firstIndex(of: "/") else { return nil }
            text = String(text[slash...])
        }
        guard text.hasPrefix("/") else { return nil }
        return text.removingPercentEncoding ?? text
    }

    public func applyTheme(background: UIColor, foreground: UIColor, caret: UIColor, fontSize: CGFloat) {
        terminalView.nativeBackgroundColor = background
        terminalView.nativeForegroundColor = foreground
        terminalView.caretColor = caret
        terminalView.font = UIFont.monospacedSystemFont(ofSize: max(11, min(fontSize - 1, 20)), weight: .regular)
        var white: CGFloat = 0
        background.getWhite(&white, alpha: nil)
        let dark = white < 0.5
        if dark != ansiPaletteIsDark {
            ansiPaletteIsDark = dark
            terminalView.installColors(Self.ansiPalette(dark: dark))
        }
    }

    private var ansiPaletteIsDark: Bool?

    /// Cityiscoding's 16 ANSI colours (VS Code terminal hues, tuned to the brand blue / violet / mint).
    static func ansiPalette(dark: Bool) -> [SwiftTerm.Color] {
        let hexes = dark
            ? ["#000000", "#CD3131", "#0DBC79", "#E5E510", "#2472C8", "#BC3FBC", "#11A8CD", "#E5E5E5",
               "#666666", "#F14C4C", "#23D18B", "#F5F543", "#3B8EEA", "#D670D6", "#29B8DB", "#FFFFFF"]
            : ["#1F2430", "#C62D3A", "#1B8A4F", "#9A6B00", "#1F6FEB", "#8A3FD1", "#0E7F9B", "#5B6478",
               "#8A93A6", "#E0434F", "#23A35F", "#B88300", "#3D8BFF", "#A35BEA", "#1497B8", "#1F2430"]
        return hexes.map { hex in
            let value = UInt32(hex.dropFirst(), radix: 16) ?? 0
            func channel(_ shift: UInt32) -> UInt16 { UInt16((value >> shift) & 0xFF) * 257 }
            return SwiftTerm.Color(red: channel(16), green: channel(8), blue: channel(0))
        }
    }

    // MARK: - Key bar (ESC / TAB / sticky CTRL / arrows / symbols)

    public func makeKeyBar() -> UIView {
        let bar = UIScrollView()
        bar.backgroundColor = UIColor.black.withAlphaComponent(0.28)
        bar.showsHorizontalScrollIndicator = false
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.spacing = 5
        stack.alignment = .center
        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: bar.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: bar.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: bar.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: bar.frameLayoutGuide.heightAnchor)
        ])
        let keys: [(String, [UInt8])] = [
            ("KB", []), ("COPY", []), ("PASTE", []), ("ESC", [0x1B]), ("TAB", [0x09]), ("CTRL", []),
            ("↑", [0x1B, 0x5B, 0x41]), ("↓", [0x1B, 0x5B, 0x42]), ("←", [0x1B, 0x5B, 0x44]), ("→", [0x1B, 0x5B, 0x43]),
            ("^C", [0x03]), ("LINK", []), ("^D", [0x04]), ("^L", [0x0C]), ("^Z", [0x1A]),
            ("-", Array("-".utf8)), ("/", Array("/".utf8)), ("|", Array("|".utf8)), ("~", Array("~".utf8)),
            ("&&", Array(" && ".utf8)), (">", Array(" > ".utf8))
        ]
        for (label, seq) in keys {
            var config = UIButton.Configuration.filled()
            config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
            config.cornerStyle = .fixed
            config.background.cornerRadius = 5
            config.baseBackgroundColor = UIColor.white.withAlphaComponent(0.14)
            config.baseForegroundColor = .white
            config.title = label
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = UIFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
                return outgoing
            }
            let button = UIButton(configuration: config)
            if label == "KB" {
                button.accessibilityLabel = "Ẩn bàn phím"
                button.configuration?.image = UIImage(systemName: "keyboard.chevron.compact.down")
                button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
                button.configuration?.title = nil
                button.translatesAutoresizingMaskIntoConstraints = false
                button.widthAnchor.constraint(equalToConstant: 38).isActive = true
                button.configuration?.baseBackgroundColor = UIColor.systemBlue.withAlphaComponent(0.45)
                button.addAction(UIAction { [weak self] _ in
                    TerminalKeyboardFocus.shared.toggleSoftwareKeyboard()
                    _ = self
                }, for: .touchUpInside)
            } else if label == "CTRL" {
                ctrlButton = button
                button.addAction(UIAction { [weak self] _ in self?.setCtrlSticky(!(self?.ctrlSticky ?? false)) }, for: .touchUpInside)
            } else if label == "PASTE" {
                // Pastes the clipboard (bracketed when the program asked for it), like CHÉP next to it.
                button.accessibilityLabel = "Dán"
                button.configuration?.image = UIImage(systemName: "doc.on.clipboard")
                button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                button.configuration?.imagePadding = 4
                button.configuration?.title = "DÁN"
                button.configuration?.baseBackgroundColor = UIColor.systemTeal.withAlphaComponent(0.45)
                button.addAction(UIAction { [weak self] _ in self?.pasteClipboard() }, for: .touchUpInside)
            } else if label == "LINK" {
                button.accessibilityLabel = "Liên kết gần đây"
                button.configuration?.baseBackgroundColor = UIColor.systemBlue.withAlphaComponent(0.45)
                button.addAction(UIAction { [weak self, weak button] _ in
                    guard let self, let button else { return }
                    self.showRecentLinks(from: button)
                }, for: .touchUpInside)
            } else if label == "COPY" {
                // Tap: the text in a selectable view. Hold: one-tap copies.
                button.accessibilityLabel = "Chọn và sao chép văn bản"
                button.configuration?.image = UIImage(systemName: "doc.on.doc")
                button.configuration?.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                button.configuration?.imagePadding = 4
                button.configuration?.title = "CHÉP"
                button.configuration?.baseBackgroundColor = UIColor.systemGreen.withAlphaComponent(0.45)
                button.addAction(UIAction { [weak self, weak button] _ in
                    guard let self, let button else { return }
                    self.showTextSheet(from: button)
                }, for: .touchUpInside)
                button.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(copyKeyHeld(_:))))
            } else {
                button.addAction(UIAction { [weak self] _ in self?.process?.write(seq) }, for: .touchUpInside)
            }
            stack.addArrangedSubview(button)
        }
        return bar
    }

    /// LINK key: the links this tab printed, newest first. A tap opens Safari (and copies the link).
    private func showRecentLinks(from view: UIView) {
        let links = Array(linkHarvester.links.suffix(6).reversed())
        let alert = UIAlertController(title: links.isEmpty ? "Chưa có liên kết nào trong terminal này" : "Liên kết gần đây",
                                      message: links.isEmpty ? nil : "Chạm để mở Safari (liên kết cũng được sao chép).",
                                      preferredStyle: .actionSheet)
        for link in links {
            let title = link.count > 60 ? String(link.prefix(57)) + "…" : link
            alert.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                TerminalLinkActions.open(link, from: self?.terminalView, fromVM: AlpineRuntimeService.shared.usesVM)
            })
        }
        if let newest = links.first {
            alert.addAction(UIAlertAction(title: "Sao chép liên kết mới nhất", style: .default) { _ in
                UIPasteboard.general.string = newest
            })
        }
        alert.addAction(UIAlertAction(title: "Huỷ", style: .cancel))
        TerminalLinkActions.show(alert, from: view)
    }

    /// What is on screen now, without the padding spaces of each row.
    private func screenText() -> String {
        let terminal = terminalView.getTerminal()
        let data = terminal.getBufferAsData(kind: .active, encoding: .utf8)
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        return lines.suffix(max(terminal.rows, 1))
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .joined(separator: "\n")
    }

    private func trimmedTranscript(maxLines: Int) -> String {
        transcriptTail(maxLines: maxLines, maxChars: 400_000).components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            .joined(separator: "\n")
    }

    /// COPY key: the terminal's text where selecting works like in any app.
    private func showTextSheet(from view: UIView) {
        let all = trimmedTranscript(maxLines: 3000)
        let content = TerminalTextSheet.Content(lastCommand: TerminalTextSheet.lastCommand(in: all), screen: screenText(), all: all)
        terminalView.resignFirstResponder()
        TerminalTextSheet.present(content, from: view)
    }

    /// COPY key held: copy without opening anything.
    @objc private func copyKeyHeld(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let view = gesture.view else { return }
        let alert = UIAlertController(title: "Sao chép nhanh", message: nil, preferredStyle: .actionSheet)
        let all = trimmedTranscript(maxLines: 200)
        let last = TerminalTextSheet.lastCommand(in: all)
        func add(_ title: String, _ text: String) {
            guard !text.isEmpty else { return }
            alert.addAction(UIAlertAction(title: title, style: .default) { _ in UIPasteboard.general.string = text })
        }
        add("Lệnh cuối và kết quả", last)
        add("Màn hình hiện tại", screenText())
        add("200 dòng cuối", all)
        add("Liên kết mới nhất", linkHarvester.links.last ?? "")
        alert.addAction(UIAlertAction(title: "Huỷ", style: .cancel))
        TerminalLinkActions.show(alert, from: view)
    }

    /// Pastes the clipboard into the shell (bracketed paste when the program asked for it, like a desktop terminal).
    public func pasteClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
        var bytes = Array(normalized.utf8)
        if terminalView.getTerminal().bracketedPasteMode {
            bytes = [0x1B, 0x5B, 0x32, 0x30, 0x30, 0x7E] + bytes + [0x1B, 0x5B, 0x32, 0x30, 0x31, 0x7E]
        }
        process?.write(bytes)
    }

    private func setCtrlSticky(_ on: Bool) {
        ctrlSticky = on
        ctrlButton?.configuration?.baseBackgroundColor = on
            ? UIColor.systemOrange.withAlphaComponent(0.55)
            : UIColor.white.withAlphaComponent(0.14)
    }

    // MARK: - TerminalViewDelegate

    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        var bytes = Array(data)
        if ctrlSticky, bytes.count == 1 {
            let b = bytes[0]
            if b >= 0x40 && b <= 0x7E { bytes = [b & 0x1F] }
            else if b >= 0x61 && b <= 0x7A { bytes = [b & 0x1F] }
            setCtrlSticky(false)
        }
        if let p = process {
            p.write(bytes)
        } else if !isRunning, bytes.contains(13) {
            let cwd = AlpineRuntimeService.shared.guestPath(for: nil)
            Task { @MainActor in self.restart(cwd: cwd) }
        }
    }

    /// Dragging a panel edge resizes the terminal every frame: only the size it ends at is sent, ~0.15 s later.
    /// Each size sent made the shell (and any full-screen program) redraw over the VM connection, which made the drag lag.
    private var resizeGeneration = 0
    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if newCols >= Self.minimumFeedCols { flushPendingText() }
        resizeGeneration &+= 1
        let generation = resizeGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard let self, generation == self.resizeGeneration else { return }
            self.process?.resize(cols: newCols, rows: newRows)
        }
    }

    /// Shows the tab as a terminal of codespace `name` (named `title`).
    public func bindCodespace(_ name: String, title: String) {
        codespace = name
        self.title = title
    }

    /// The codespace shell ended (or the codespace stopped): the tab is a shell of the VM again.
    public func releaseCodespace() {
        guard codespace != nil else { return }
        codespace = nil
        title = plainTitle
    }

    private func codespaceEvent(_ event: CodespaceMarkerScanner.Event) {
        switch event {
        case .began(let name):
            let display = CodespacesService.shared.codespaces.first { $0.name == name }?.displayName ?? name
            bindCodespace(name, title: display)
        case .ended(let name):
            guard codespace == name else { return }
            releaseCodespace()
        }
        AlpineTerminalManager.shared.codespaceTabsChanged()
    }

    public func setTerminalTitle(source: TerminalView, title: String) {}
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let directory, !directory.isEmpty, let path = Self.path(fromOSC7: directory) else { return }
        lastKnownCwd = path
    }
    public func scrolled(source: TerminalView, position: Double) {}
    public func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        TerminalLinkActions.open(link, from: source, fromVM: AlpineRuntimeService.shared.usesVM)
    }
    public func bell(source: TerminalView) {}
    public func clipboardCopy(source: TerminalView, content: Data) {
        if let str = String(data: content, encoding: .utf8) { UIPasteboard.general.string = str }
    }
    public func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// Owns the list of Alpine terminal tabs (VS Code-style: new / switch / close).
@MainActor
public final class AlpineTerminalManager: ObservableObject {
    public static let shared = AlpineTerminalManager()
    @Published public private(set) var sessions: [AlpineTerminalSession] = []
    /// nil = the built-in Workstation shell tab.
    @Published public var selectedID: UUID?
    public var selectedSession: AlpineTerminalSession? {
        sessions.first(where: { $0.id == selectedID }) ?? sessions.last
    }
    private var counter = 0
    /// Nothing is written to disk before the saved tabs of the previous run had their chance to be restored.
    private var hydrated = false

    private init() {}

    /// `codespace`: the tab is that codespace's terminal (named `title`) from the start.
    @discardableResult
    public func newSession(cwd: String, title: String? = nil, codespace: String? = nil) -> AlpineTerminalSession {
        counter += 1
        let name = AlpineRuntimeService.shared.usesVM ? VirtualMachineService.shared.terminalDistro.shortName : "Alpine"
        let session = AlpineTerminalSession(title: "\(name) \(counter)")
        if let codespace { session.bindCodespace(codespace, title: title ?? codespace) }
        sessions.append(session)
        selectedID = session.id
        session.start(cwd: cwd)
        hydrated = true
        persistSessions()
        return session
    }

    /// A new tab in `cwd` that runs `command` (the bottom panel is opened by the observer of `.cityiscodingRunInTerminal`).
    @discardableResult
    public func runInNewTab(_ command: String, cwd: String, title: String? = nil, codespace: String? = nil) -> AlpineTerminalSession {
        let session = newSession(cwd: cwd, title: title, codespace: codespace)
        session.typeWhenReady(command)
        if codespace != nil { codespaceTabsChanged() }
        return session
    }

    /// The tabs connected to codespace `name`, in tab order.
    public func tabs(ofCodespace name: String) -> [AlpineTerminalSession] {
        sessions.filter { $0.codespace == name }
    }

    /// Closes the tabs in `ids` (a codespace's terminals when the user stopped or deleted it in the app).
    public func close(ids: Set<UUID>) {
        for session in sessions where ids.contains(session.id) { close(session) }
    }

    /// The codespace stopped elsewhere (idle timeout, github.com): its tabs become VM shells and keep their output.
    public func releaseTabs(ofCodespace name: String) {
        let affected = tabs(ofCodespace: name)
        guard !affected.isEmpty else { return }
        affected.forEach { $0.releaseCodespace() }
        codespaceTabsChanged()
    }

    /// A tab connected to or left a codespace: saved, and while codespace tabs exist their codespaces are watched.
    func codespaceTabsChanged() {
        // A tab's codespace is its own property: lists of codespace tabs observe the manager.
        objectWillChange.send()
        persistSessions()
        if sessions.contains(where: { $0.codespace != nil }) { CodespacesService.shared.watchInUse() }
    }

    public func close(_ session: AlpineTerminalSession) {
        session.terminate()
        sessions.removeAll { $0.id == session.id }
        if selectedID == session.id { selectedID = sessions.last?.id }
        persistSessions()
    }

    /// Closes every tab when another VM becomes the terminal (their shells belong to the old one). The tabs are saved
    /// first and that record is kept: the next VM reopens them in the same folders (/root and the other shares are the
    /// same iPhone folders in every VM) with their earlier output on screen. Writing the empty list here used to
    /// throw all of that away.
    public func closeForMachineSwitch() {
        persistSessions()
        sessions.forEach { $0.detach() }
        sessions = []
        selectedID = nil
        counter = 0
        hydrated = false
    }

    /// "Resume": re-opens the tabs of the previous run in the same folders with their previous output on
    /// screen. Processes cannot survive the app being closed (they live in RAM), so fresh shells are started.
    @discardableResult
    public func restoreSavedSessions(fallbackCwd: String) -> Bool {
        defer { hydrated = true }
        guard sessions.isEmpty, AlpinePersistenceService.shared.restoreSessions,
              let state = AlpineTerminalStateStore.load(), !state.sessions.isEmpty else { return false }
        let alpine = AlpineRuntimeService.shared
        var chosen: AlpineTerminalSession?
        // Tabs saved under another VM take this one's name ("Ubuntu 24.04 Minimal 2" → "Alpine 2").
        let name = alpine.usesVM ? VirtualMachineService.shared.terminalDistro.shortName : "Alpine"
        for (index, saved) in state.sessions.prefix(6).enumerated() {
            var title = saved.title
            if let space = title.lastIndex(of: " "), Int(title[title.index(after: space)...]) != nil {
                title = name + title[space...]
            }
            let session = AlpineTerminalSession(title: title, persistentName: saved.tmux)
            session.restoredTranscript = saved.transcript.isEmpty ? nil : saved.transcript
            session.restoredAt = state.savedAt
            sessions.append(session)
            if index == state.selected { chosen = session }
            let number = Int(title.split(separator: " ").last ?? "") ?? 0
            counter = max(counter, number, sessions.count)
            session.start(cwd: alpine.existingGuestDirectory(saved.cwd) ?? fallbackCwd)
        }
        selectedID = (chosen ?? sessions.last)?.id
        persistSessions()
        return true
    }

    /// Writes the tab list (folder + scrollback) to disk; called on open/close and by `AlpinePersistenceService`.
    public func persistSessions() {
        guard hydrated, AlpinePersistenceService.shared.restoreSessions else { return }
        let slice = sessions.prefix(6)
        // A codespace tab is saved under its own name: after a restart it is a shell of the VM until it connects again.
        let items = slice.map { SavedTerminalSession(title: $0.plainTitle, cwd: $0.lastKnownCwd, transcript: $0.transcriptTail(), tmux: $0.persistentName) }
        let selected = slice.firstIndex(where: { $0.id == selectedID })
        AlpineTerminalStateStore.save(SavedTerminalState(savedAt: Date(), selected: selected, sessions: items))
    }
}

struct AlpineTerminalHost: UIViewRepresentable {
    let session: AlpineTerminalSession
    @ObservedObject var preferences: EditorPreferences

    func makeUIView(context: Context) -> UIView {
        let wrapper = UIView()
        wrapper.clipsToBounds = true
        let tv = session.terminalView
        tv.removeFromSuperview()
        wrapper.addSubview(tv)
        // Key row (ESC, TAB, CTRL, arrows, ^C, CHÉP / DÁN…) below the terminal, never on top of it: the terminal ends at the
        // row's top, and the row sits on the panel bottom or right above the software keyboard, whichever is higher.
        let bar = session.makeKeyBar()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.backgroundColor = UIColor.black.withAlphaComponent(0.22)
        wrapper.addSubview(bar)
        let barHeight: CGFloat = UIDevice.current.userInterfaceIdiom == .phone ? 40 : 44
        NSLayoutConstraint.activate([
            tv.topAnchor.constraint(equalTo: wrapper.topAnchor, constant: 2),
            tv.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            tv.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: barHeight),
            bar.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor)
        ])
        apply(to: wrapper)
        return wrapper
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        apply(to: uiView)
    }

    private func apply(to wrapper: UIView) {
        let palette = preferences.activePalette
        let bg = UIColor(hexString: palette.editorBackground)
        wrapper.backgroundColor = bg
        session.applyTheme(
            background: bg,
            foreground: UIColor(hexString: palette.foreground),
            caret: UIColor(hexString: palette.accent),
            fontSize: preferences.fontSize
        )
    }
}

/// Terminal tab strip. Alpine Linux is the default (and only local) terminal; an SSH tab appears while a VPS is connected.
struct TerminalTabsHost<SSHView: View>: View {
    @ObservedObject var manager = AlpineTerminalManager.shared
    @ObservedObject var alpine = AlpineRuntimeService.shared
    @ObservedObject var preferences: EditorPreferences
    let workspaceRoot: URL
    let sshConnected: Bool
    let onOpenSSH: () -> Void
    let sshView: SSHView
    @ObservedObject var provisioner = AlpineProvisioner.shared
    @ObservedObject var vms = VirtualMachineService.shared
    @ObservedObject private var pip = AppPiPService.shared
    @ObservedObject private var codespaces = CodespacesService.shared
    @State private var confirmJITSwitch = false
    @State private var showStorageSheet = false
    @State private var showProvisionSheet = false
    @State private var showVMSheet = false

    init(preferences: EditorPreferences, workspaceRoot: URL, sshConnected: Bool, onOpenSSH: @escaping () -> Void = {}, @ViewBuilder sshView: () -> SSHView) {
        self.preferences = preferences
        self.workspaceRoot = workspaceRoot
        self.sshConnected = sshConnected
        self.onOpenSSH = onOpenSSH
        self.sshView = sshView()
    }

    private var showingSSH: Bool { sshConnected && manager.selectedID == nil }

    /// iPhone ↔ Linux folder sharing is broken (checked after every boot).
    private var shareProblem: String? {
        switch vms.shareStatus {
        case .failed(let reason), .notShared(let reason): return reason
        default: return nil
        }
    }

    /// Running without JIT although StikDebug / StosDebug is installed (JIT failed earlier, e.g. with the VPN off, and
    /// automatic mode then waits 12 h): before, the banner only said so, with nothing to tap (device test 2026-12-09).
    private var canRelaunchForJIT: Bool {
        alpine.usesVM && vms.runningWithoutJIT && vms.runState.isActive && vms.jitCrashNote.isEmpty
            && JITStatusService.shared.activeEnabler != nil
    }

    /// JIT came on while the VM still runs the interpreter engine: one tap restarts it with JIT (same disk).
    @ViewBuilder
    private func jitUpgradeBar(palette: IDEColorPalette) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.fill").foregroundColor(.yellow)
            Text(vms.switchingToJIT
                 ? (vms.busyMessage.isEmpty ? preferences.tr("Đang chuyển sang JIT…", "Switching to JIT…") : vms.busyMessage)
                 : vms.jitUpgradeAvailable
                 ? preferences.tr("JIT đã bật nhưng máy ảo vẫn chạy chế độ không JIT. Khởi động lại máy ảo với JIT để nhanh hơn nhiều lần.",
                                  "JIT is on but the VM still runs without it. Restart the VM with JIT for a large speed-up.")
                 : preferences.tr("Máy ảo đang chạy không JIT (chậm). Bấm để mở lại qua StikDebug / StosDebug với JIT (cần LocalDevVPN bật).",
                                  "The VM runs without JIT (slow). Tap to reopen through StikDebug / StosDebug with JIT (LocalDevVPN must be on)."))
                .font(.system(size: 11))
                .foregroundColor(Color(hex: palette.foreground))
                .lineLimit(3)
            Spacer(minLength: 4)
            if vms.switchingToJIT {
                ProgressView().scaleEffect(0.7)
            } else {
                Button(preferences.tr("Chuyển sang JIT", "Use JIT")) { confirmJITSwitch = true }
                    .font(.system(size: 11, weight: .semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.yellow.opacity(0.12))
        .alert(preferences.tr("Khởi động lại với JIT?", "Restart with JIT?"), isPresented: $confirmJITSwitch) {
            Button(preferences.tr("Khởi động lại", "Restart")) { Task { await vms.switchToJIT() } }
            Button(preferences.tr("Để sau", "Later"), role: .cancel) {}
        } message: {
            Text(preferences.tr("Máy ảo sẽ tắt an toàn (lưu ổ đĩa, giữ tab terminal), rồi Cityiscoding mở lại qua StikDebug / StosDebug để chạy engine JIT. Các lệnh đang chạy trong terminal sẽ dừng. Nếu app chỉ đóng lại, hãy mở lại Cityiscoding.",
                                "The VM shuts down safely (disk saved, terminal tabs kept), then Cityiscoding reopens through StikDebug / StosDebug with the JIT engine. Running commands stop. If the app just closes, open it again."))
        }
    }

    var body: some View {
        let palette = preferences.activePalette
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if sshConnected {
                        chip(title: "SSH", icon: "network", selected: showingSSH, palette: palette) {
                            manager.selectedID = nil
                        }
                    }
                    ForEach(manager.sessions) { session in
                        AlpineTabChip(session: session, selected: manager.selectedID == session.id, palette: palette,
                                      onSelect: { manager.selectedID = session.id },
                                      onClose: { closeSession(session) })
                    }
                    Menu {
                        Section(preferences.tr("Terminal Alpine mới", "New Alpine terminal")) {
                            if alpine.usesVM {
                                Button {
                                    manager.newSession(cwd: "/root")
                                } label: {
                                    Label(preferences.tr("~ /root (tất cả repo)", "~ /root (all repos)"), systemImage: "house")
                                }
                                .disabled(!alpine.isAvailable)
                            }
                            Button {
                                manager.newSession(cwd: alpine.guestPath(for: workspaceRoot))
                            } label: {
                                Label(preferences.tr("Thư mục dự án", "Project folder"), systemImage: "shippingbox")
                            }
                            .disabled(!alpine.isAvailable)
                            Button {
                                manager.newSession(cwd: "/documents")
                            } label: {
                                Label("Documents", systemImage: "folder")
                            }
                            .disabled(!alpine.isAvailable)
                            Button {
                                manager.newSession(cwd: "/")
                            } label: {
                                Label(preferences.tr("Thư mục gốc /", "Root /"), systemImage: "externaldrive")
                            }
                            .disabled(!alpine.isAvailable)
                        }
                        if GitHubAccountService.shared.isSignedIn {
                            codespaceMenuSection
                        }
                        Section(preferences.tr("Khác", "Other")) {
                            Button {
                                showProvisionSheet = true
                            } label: {
                                Label(preferences.tr("Bộ công cụ lập trình…", "Programming toolchain…"), systemImage: "wrench.and.screwdriver")
                            }
                            Button {
                                showStorageSheet = true
                            } label: {
                                Label(preferences.tr("Nơi lưu dữ liệu Alpine…", "Alpine data location…"), systemImage: "externaldrive.badge.icloud")
                            }
                            Button {
                                onOpenSSH()
                            } label: {
                                Label(preferences.tr("SSH tới VPS…", "SSH to VPS…"), systemImage: "network")
                            }
                            Button {
                                showVMSheet = true
                            } label: {
                                Label(preferences.tr("Máy ảo (Linux, Windows)…", "Virtual machines (Linux, Windows)…"), systemImage: "desktopcomputer")
                            }
                        }
                        if !alpine.isAvailable {
                            Text(preferences.tr("Bản build này không kèm rootfs Alpine", "This build has no Alpine rootfs"))
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                            Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                        }
                        .font(.system(size: 12, weight: .bold))
                        .padding(6)
                        .foregroundColor(Color(hex: palette.accent))
                    }
                    if pip.isSupported {
                        // One tap before leaving the app: the floating window then stays while switching apps.
                        Button { pip.toggleNow() } label: {
                            Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                                .font(.system(size: 12, weight: .semibold))
                                .padding(6)
                                .foregroundColor(pip.isActive ? .green : Color(hex: palette.gutterForeground))
                        }
                        .accessibilityLabel(pip.isActive ? preferences.tr("Tắt PiP", "Stop PiP")
                                                         : preferences.tr("Mở PiP (cửa sổ nổi terminal)", "Open PiP (floating terminal)"))
                    }
                    if !provisioner.isRunning, alpine.state == .ready, case .failed(let reason) = provisioner.phase {
                        Button { showProvisionSheet = true } label: {
                            Label(preferences.tr("Cài gói lỗi: ", "Package install failed: ") + reason, systemImage: "exclamationmark.triangle")
                                .font(.system(size: 10.5))
                                .foregroundColor(.orange)
                                .lineLimit(1)
                        }
                    }
                    if alpine.state == .installing || alpine.state == .booting {
                        ProgressView().scaleEffect(0.7)
                        Text(alpine.state == .installing ? preferences.tr("Đang cài Alpine…", "Installing Alpine…") : preferences.tr("Đang khởi động…", "Booting…"))
                            .font(.system(size: 10.5))
                            .foregroundColor(Color(hex: palette.gutterForeground))
                    }
                    if case .failed(let reason) = alpine.state {
                        Label(reason, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 10.5))
                            .foregroundColor(.orange)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
            .background(Color(hex: palette.headerBackground))
            if provisioner.isRunning {
                ProvisionBanner(preferences: preferences) { showProvisionSheet = true }
            }
            if alpine.usesVM, let problem = shareProblem {
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.questionmark").foregroundColor(.orange)
                    Text(problem)
                        .font(.system(size: 10.5))
                        .foregroundColor(Color(hex: palette.foreground))
                        .lineLimit(3)
                    Spacer(minLength: 4)
                    if case .failed = vms.shareStatus {
                        Button(preferences.tr("Gắn lại", "Remount")) {
                            Task {
                                await VMGuestSetup.refreshGuestHooks()
                                await vms.checkShares(retry: false)
                            }
                        }
                        .font(.system(size: 11, weight: .semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.12))
            }
            if vms.jitUpgradeAvailable || vms.switchingToJIT || canRelaunchForJIT {
                jitUpgradeBar(palette: palette)
            } else if alpine.usesVM, vms.runningWithoutJIT, vms.runState.isActive {
                HStack(spacing: 6) {
                    Image(systemName: "tortoise.fill")
                    Text(vms.jitCrashNote.isEmpty
                         ? preferences.tr("Máy ảo đang chạy không JIT (chậm). Bật JIT bằng StikDebug / StosDebug để nhanh hơn nhiều lần.",
                                          "The VM runs without JIT (slow). Enable JIT with StikDebug / StosDebug for a large speed-up.")
                         : vms.jitCrashNote)
                        .lineLimit(vms.jitCrashNote.isEmpty ? 2 : 5)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 10.5))
                .foregroundColor(.orange)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
            }
            Divider().overlay(Color.white.opacity(0.08))
            ZStack {
                if sshConnected {
                    sshView
                        .opacity(showingSSH ? 1 : 0)
                        .allowsHitTesting(showingSSH)
                }
                if let session = manager.sessions.first(where: { $0.id == manager.selectedID }) {
                    AlpineTerminalHost(session: session, preferences: preferences)
                        .id(session.id)
                } else if !showingSSH {
                    placeholder(palette: palette)
                }
            }
        }
        .onAppear { ensureDefaultSession() }
        .task { await codespaces.refreshIfNeeded() }
        .onChange(of: sshConnected) { connected in
            if connected { manager.selectedID = nil } else { ensureDefaultSession() }
        }
        .onChange(of: alpine.isAvailable) { _ in ensureDefaultSession() }
        .sheet(isPresented: $showStorageSheet) {
            AlpineStorageSheet(preferences: preferences)
        }
        .sheet(isPresented: $showProvisionSheet) {
            AlpineProvisionSheet(preferences: preferences)
        }
        .sheet(isPresented: $showVMSheet) {
            VirtualMachinesSheet(preferences: preferences)
        }
    }

    /// Running codespaces: a new terminal in one, or its project in the Explorer. Their open tabs carry a cloud icon.
    @ViewBuilder
    private var codespaceMenuSection: some View {
        let running = codespaces.codespaces.filter(\.isRunning)
        Section("Codespace") {
            ForEach(running) { codespace in
                Menu {
                    Button {
                        Task { await codespaces.openTerminal(codespace) }
                    } label: {
                        Label(preferences.tr("Terminal mới", "New terminal"), systemImage: "terminal")
                    }
                    Button {
                        NotificationCenter.default.post(name: .cityiscodingOpenCodespaceProject, object: nil,
                                                        userInfo: ["codespace": codespace.name])
                    } label: {
                        Label(preferences.tr("Mở dự án trong Explorer", "Open project in Explorer"), systemImage: "folder")
                    }
                    let open = manager.tabs(ofCodespace: codespace.name)
                    if !open.isEmpty {
                        Section(preferences.tr("Đang mở", "Open")) {
                            ForEach(open) { tab in
                                Button { manager.selectedID = tab.id } label: { Label(tab.title, systemImage: "cloud") }
                            }
                        }
                    }
                } label: {
                    Label(codespace.displayName, systemImage: "cloud")
                }
            }
            Button {
                Task { await codespaces.refresh() }
            } label: {
                Label(running.isEmpty
                      ? preferences.tr("Tải codespace đang chạy", "Load running codespaces")
                      : preferences.tr("Tải lại danh sách", "Reload list"),
                      systemImage: "arrow.clockwise")
            }
        }
    }

    /// Alpine is the default terminal: open one as soon as the panel is shown.
    private func ensureDefaultSession() {
        guard !sshConnected || manager.sessions.isEmpty else { return }
        if manager.sessions.isEmpty {
            if alpine.isAvailable {
                // The first tab opens in /root, where every repo lives (`ls` shows them, `git clone` lands there).
                let cwd = alpine.usesVM ? "/root" : alpine.guestPath(for: workspaceRoot)
                if !manager.restoreSavedSessions(fallbackCwd: cwd) { manager.newSession(cwd: cwd) }
            }
        } else if manager.selectedID == nil || !manager.sessions.contains(where: { $0.id == manager.selectedID }) {
            if !sshConnected { manager.selectedID = manager.sessions.last?.id }
        }
    }

    private func closeSession(_ session: AlpineTerminalSession) {
        manager.close(session)
        if manager.sessions.isEmpty { ensureDefaultSession() }
    }

    @ViewBuilder
    private func placeholder(palette: IDEColorPalette) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal").font(.system(size: 30)).foregroundColor(Color(hex: palette.gutterForeground))
            Text(alpine.isAvailable
                 ? preferences.tr("Bấm + để mở terminal Alpine", "Tap + to open an Alpine terminal")
                 : preferences.tr("Bản build này không kèm Alpine Linux", "This build does not include Alpine Linux"))
                .font(.system(size: 13))
                .foregroundColor(Color(hex: palette.gutterForeground))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chip(title: String, icon: String, selected: Bool, palette: IDEColorPalette, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 10))
                Text(title).font(.system(size: 11.5, weight: selected ? .bold : .medium))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(selected ? Color(hex: palette.currentLineBackground) : Color.clear)
            .foregroundColor(selected ? Color(hex: palette.accent) : Color(hex: palette.gutterForeground))
            .cornerRadius(5)
        }
    }
}

private struct AlpineTabChip: View {
    @ObservedObject var session: AlpineTerminalSession
    let selected: Bool
    let palette: IDEColorPalette
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 4) {
                    Image(systemName: session.codespace == nil ? "shippingbox" : "cloud.fill").font(.system(size: 10))
                    Text(session.title)
                        .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                        .lineLimit(1)
                        .frame(maxWidth: 160)
                }
            }
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(selected ? Color(hex: palette.currentLineBackground) : Color.clear)
        .foregroundColor(selected ? Color(hex: palette.accent) : Color(hex: palette.gutterForeground))
        .cornerRadius(5)
    }
}
