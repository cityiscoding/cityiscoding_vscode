import Foundation
import UIKit
import SwiftTerm

/// Underlines web links inline in terminal output.
///
/// SwiftTerm only draws a permanent underline under *explicit* links (OSC 8 hyperlinks, `linkHighlightMode =
/// .always`); plain `https://…` text is only underlined while the pointer hovers it, which never happens on a
/// touch screen. This filter sits between the shell and the terminal view and wraps every plain http(s) URL it sees
/// in an OSC 8 hyperlink, so SwiftTerm underlines it and a tap reports it (`requestOpenLink`: copy / open).
///
/// It works on bytes, never splits a UTF-8 sequence, leaves escape sequences untouched (CSI, OSC, DCS…), does not
/// re-wrap links a program already marked with OSC 8, and stays out of full-screen programs (alternate screen).
/// A URL cut between two output chunks is held back briefly (≤ 40 ms) so it is still recognised.
final class TerminalLinkDecorator {
    private enum State { case text, esc, csi, osc, oscEsc, dcs, dcsEsc, charset }

    private var state: State = .text
    private var oscBuffer: [UInt8] = []
    private var insideExplicitLink = false
    private var held: [UInt8] = []
    private var flushWork: DispatchWorkItem?
    var enabled = true

    private static let esc: UInt8 = 0x1B
    private static let openPrefix: [UInt8] = [0x1B, 0x5D, 0x38, 0x3B, 0x3B] // ESC ] 8 ; ;
    private static let terminator: [UInt8] = [0x1B, 0x5C]                   // ESC \
    private static let schemes: [[UInt8]] = [Array("https://".utf8), Array("http://".utf8)]

    /// Transforms one chunk of output. `deliver` receives held-back bytes later when no more output follows.
    func process(_ input: [UInt8], alternateScreen: Bool, deliver: @escaping ([UInt8]) -> Void) -> [UInt8] {
        flushWork?.cancel()
        flushWork = nil
        guard enabled else {
            let out = held + input
            held.removeAll()
            return out
        }
        var out: [UInt8] = []
        out.reserveCapacity(input.count + 64)
        var run: [UInt8] = held
        held.removeAll()

        func flushRun() {
            guard !run.isEmpty else { return }
            out += (alternateScreen || insideExplicitLink) ? run : Self.decorate(run)
            run.removeAll(keepingCapacity: true)
        }

        for byte in input {
            switch state {
            case .text:
                if byte == Self.esc {
                    flushRun()
                    out.append(byte)
                    state = .esc
                } else {
                    run.append(byte)
                }
            case .esc:
                out.append(byte)
                switch byte {
                case 0x5B: state = .csi                       // [
                case 0x5D: state = .osc; oscBuffer.removeAll() // ]
                case 0x50: state = .dcs                       // P
                case 0x28, 0x29, 0x2A, 0x2B: state = .charset // ( ) * +
                default: state = .text
                }
            case .csi:
                out.append(byte)
                if byte >= 0x40 && byte <= 0x7E { state = .text }
            case .osc:
                out.append(byte)
                if byte == 0x07 {
                    endOSC()
                    state = .text
                } else if byte == Self.esc {
                    state = .oscEsc
                } else if oscBuffer.count < 8192 {
                    oscBuffer.append(byte)
                }
            case .oscEsc:
                out.append(byte)
                if byte == 0x5C {
                    endOSC()
                    state = .text
                } else {
                    state = .osc
                }
            case .dcs:
                out.append(byte)
                if byte == Self.esc { state = .dcsEsc }
            case .dcsEsc:
                out.append(byte)
                state = byte == 0x5C ? .text : .dcs
            case .charset:
                out.append(byte)
                state = .text
            }
        }

        // The chunk may end in the middle of a URL: keep its tail for the next chunk (or a short timer).
        if state == .text, !run.isEmpty, !alternateScreen, !insideExplicitLink {
            var start = run.count
            while start > 0, Self.isURLByte(run[start - 1]) { start -= 1 }
            let tail = Array(run[start...])
            if tail.count >= 4, tail.count < 2048, Self.mayContinueURL(tail) {
                held = tail
                run.removeLast(tail.count)
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.held.isEmpty else { return }
                    let rest = self.held
                    self.held.removeAll()
                    deliver(Self.decorate(rest))
                }
                flushWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04, execute: work)
            }
        }
        flushRun()
        return out
    }

    private func endOSC() {
        // OSC 8 ; params ; URI — an empty URI closes the link.
        guard oscBuffer.count >= 2, oscBuffer[0] == 0x38, oscBuffer[1] == 0x3B else { return }
        let rest = oscBuffer.dropFirst(2)
        if let semicolon = rest.firstIndex(of: 0x3B) {
            insideExplicitLink = semicolon + 1 < oscBuffer.endIndex
        }
    }

    // MARK: - URL detection on bytes (URLs are ASCII; everything else passes through untouched)

    static func isURLByte(_ b: UInt8) -> Bool {
        guard b > 0x20, b < 0x7F else { return false }
        switch b {
        case 0x22, 0x27, 0x3C, 0x3E, 0x5C, 0x5E, 0x60, 0x7B, 0x7C, 0x7D: return false // " ' < > \ ^ ` { | }
        default: return true
        }
    }

    /// A prefix of "http(s)://" or a URL that may still continue.
    private static func mayContinueURL(_ tail: [UInt8]) -> Bool {
        let lower = tail.map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
        for scheme in schemes {
            if lower.count <= scheme.count, Array(scheme.prefix(lower.count)) == lower { return true }
            if lower.starts(with: scheme) { return true }
        }
        // "…xhttps://…" inside a longer token
        return (0..<lower.count).contains { i in schemes.contains { lower[i...].starts(with: $0) } }
    }

    static func decorate(_ bytes: [UInt8]) -> [UInt8] {
        guard bytes.count >= 10, bytes.contains(0x3A) else { return bytes } // ":"
        var out: [UInt8] = []
        var i = 0
        var copiedUpTo = 0
        let n = bytes.count
        while i < n {
            guard bytes[i] == 0x68 || bytes[i] == 0x48 else { i += 1; continue } // h / H
            var matched: [UInt8]?
            for scheme in schemes where i + scheme.count < n {
                let slice = bytes[i..<(i + scheme.count)].map { $0 >= 0x41 && $0 <= 0x5A ? $0 + 32 : $0 }
                if slice.elementsEqual(scheme) { matched = scheme; break }
            }
            guard let scheme = matched, i == 0 || !isAlnum(bytes[i - 1]) else { i += 1; continue }
            var end = i + scheme.count
            while end < n, isURLByte(bytes[end]) { end += 1 }
            // Trailing punctuation belongs to the sentence, not the URL.
            let opens = bytes[i..<end].filter { $0 == 0x28 }.count
            var closes = bytes[i..<end].filter { $0 == 0x29 }.count
            while end > i + scheme.count {
                let last = bytes[end - 1]
                if [0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F, 0x5D].contains(last) { end -= 1; continue } // . , ; : ! ? ]
                if last == 0x29, closes > opens { closes -= 1; end -= 1; continue }
                break
            }
            guard end > i + scheme.count else { i += scheme.count; continue }
            let url = Array(bytes[i..<end])
            out += bytes[copiedUpTo..<i]
            out += openPrefix + url + terminator
            out += url
            out += openPrefix + terminator
            copiedUpTo = end
            i = end
        }
        guard copiedUpTo > 0 else { return bytes }
        out += bytes[copiedUpTo...]
        return out
    }

    private static func isAlnum(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }
}

/// What a tap on a terminal link does. A web link opens in Safari right away (and is copied, so it can be pasted
/// elsewhere); other links get a small menu. Long URLs printed by CLIs (OAuth sign-in pages) are the main case.
@MainActor
enum TerminalLinkActions {
    /// Tap on a link. `fromVM`: the link was printed inside the terminal VM, so a loopback OAuth callback
    /// (`redirect_uri=http://127.0.0.1:PORT/…`) is bridged into the VM before Safari opens.
    static func open(_ link: String, from view: UIView?, fromVM: Bool) {
        guard let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            if let view { present(link, from: view) }
            return
        }
        UIPasteboard.general.string = link
        // A server inside the VM prints 0.0.0.0 or [::]; Safari needs 127.0.0.1.
        let target = fromVM ? TerminalLoopbackBridge.reachable(url) : url
        Task { @MainActor in
            if fromVM { await TerminalLoopbackBridge.prepare(for: target) }
            _ = await UIApplication.shared.open(target)
        }
    }

    /// Copy / open menu (non-web links, and the "Link" key's list).
    static func present(_ link: String, from view: UIView) {
        let alert = UIAlertController(title: nil, message: link, preferredStyle: .actionSheet)
        alert.addAction(UIAlertAction(title: "Sao chép liên kết / Copy link", style: .default) { _ in
            UIPasteboard.general.string = link
        })
        if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            alert.addAction(UIAlertAction(title: "Mở trong Safari / Open", style: .default) { _ in
                UIApplication.shared.open(url)
            })
        }
        alert.addAction(UIAlertAction(title: "Huỷ / Cancel", style: .cancel))
        show(alert, from: view)
    }

    static func show(_ alert: UIAlertController, from view: UIView) {
        if let popover = alert.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        }
        var top = view.window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        top?.present(alert, animated: true)
    }
}

/// CLIs in the VM that sign in through the browser (copilot `/login`, gh, gcloud…) listen on the VM's own
/// 127.0.0.1:PORT and send Safari there after the login. Safari runs on the iPhone, so that address would be the
/// iPhone. This forwards iPhone 127.0.0.1:PORT → the VM (QEMU `hostfwd_add` over QMP) and starts a short-lived
/// relay in the guest from its network address to its loopback, so the callback reaches the CLI.
@MainActor
enum TerminalLoopbackBridge {
    static func callbackPort(in url: URL) -> Int? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        for item in items where ["redirect_uri", "redirect_url", "callback", "callback_url"].contains(item.name.lowercased()) {
            guard let value = item.value, let target = URL(string: value), let host = target.host?.lowercased(),
                  ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host), let port = target.port else { continue }
            return port
        }
        return nil
    }

    /// Port of a web server running inside the VM that the link points at (dev servers started by Run).
    static func serverPort(of url: URL) -> Int? {
        guard let host = url.host?.lowercased(), ["127.0.0.1", "localhost", "0.0.0.0", "::1", "::"].contains(host) else { return nil }
        return url.port
    }

    static func reachable(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(), ["0.0.0.0", "::"].contains(host),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.host = "127.0.0.1"
        return components.url ?? url
    }

    static func prepare(for url: URL) async {
        guard AlpineRuntimeService.shared.usesVM, let port = serverPort(of: url) ?? callbackPort(in: url) else { return }
        _ = await VirtualMachineService.shared.bridgeLoopbackPort(port)
    }
}

/// Collects the links a terminal printed (plain URLs and OSC 8 hyperlinks, newest last) for the "Link" key, and
/// the URLs programs asked to open through the guest's `xdg-open` / `$BROWSER` shim (OSC 777 `cityiscoding-open`).
struct TerminalLinkHarvester {
    private(set) var links: [String] = []
    private var tail = ""
    private static let urlRegex = try? NSRegularExpression(pattern: #"https?://[^\s\u001B\u0007"'<>`]+"#)
    private static let openRegex = try? NSRegularExpression(pattern: #"\u001B\]777;cityiscoding-open;([^\u0007\u001B]+)(?:\u0007|\u001B\\)"#)

    /// Returns the URLs a program asked to open in this chunk.
    mutating func feed(_ bytes: [UInt8]) -> [String] {
        let chunk = String(decoding: bytes, as: UTF8.self)
        let interesting = chunk.contains("http") || chunk.contains("777;") || tail.hasSuffix("\u{1B}") || !tail.isEmpty
        guard interesting else { return [] }
        var text = tail + chunk
        var opens: [String] = []
        if let regex = Self.openRegex {
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                opens.append(ns.substring(with: match.range(at: 1)))
            }
            if !opens.isEmpty {
                text = regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            }
        }
        if chunk.contains("http") || !opens.isEmpty, let regex = Self.urlRegex {
            let ns = text as NSString
            for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                var link = ns.substring(with: match.range)
                while let last = link.last, ".,;:)]}>".contains(last) { link.removeLast() }
                guard link.count > 10 else { continue }
                // A URL cut by the chunk end grows in the next scan: replace its shorter prefix.
                links.removeAll { $0 == link || link.hasPrefix($0) }
                links.append(link)
            }
            if links.count > 20 { links.removeFirst(links.count - 20) }
        }
        for link in opens where !links.contains(link) { links.append(link) }
        // Keep only the end (a URL or escape sequence may continue in the next chunk).
        tail = String(text.suffix(4096))
        if !tail.contains("http") && !tail.contains("\u{1B}]") { tail = "" }
        return opens
    }
}
