import Foundation
import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers

/// Pieces that let a VS Code extension's webview (createWebviewPanel / contributed webview views) appear as a tab.
/// The Node host in Alpine forwards `webviewCreate/Html/Post/Title/Dispose` events; the app shows each panel in a
/// WKWebView and sends the page's `postMessage` calls back through the host's inbox directory.
enum ExtensionWebview {
    /// Must start with a letter (WKWebView rejects other schemes). Matches `vscode.Uri` produced by `asWebviewUri`.
    static let scheme = "vscode-resource"
    static let baseURL = URL(string: "vscode-resource://local/")!
}

// MARK: - Guest path mapping (what the extension sees inside Alpine -> files on iOS)

struct ExtensionGuestPathMap {
    let extensionRoot: URL
    let workspaceRoot: URL
    /// The terminal VM's /root (= the projects folder), nil for the iSH emulator.
    var homeRoot: URL? = nil

    /// Only the extension folder (/opt/3012-ext) and the projects (/root in the VM, /workspace) are reachable.
    func hostURL(forGuestPath path: String) -> URL? {
        var parts: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." {
                if parts.isEmpty { return nil }
                parts.removeLast()
                continue
            }
            parts.append(String(part))
        }
        func join(_ root: URL, _ rest: ArraySlice<String>) -> URL {
            rest.reduce(root) { $0.appendingPathComponent($1) }
        }
        if parts.count >= 2, parts[0] == "opt", parts[1] == "3012-ext" {
            return join(extensionRoot, parts.dropFirst(2))
        }
        if parts.first == "workspace" {
            return join(homeRoot ?? workspaceRoot, parts.dropFirst(1))
        }
        if parts.first == "root", let homeRoot {
            return join(homeRoot, parts.dropFirst(1))
        }
        return nil
    }
}

// MARK: - vscode-resource:// handler

final class ExtensionResourceSchemeHandler: NSObject, WKURLSchemeHandler {
    private let map: ExtensionGuestPathMap

    init(map: ExtensionGuestPathMap) {
        self.map = map
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let guestPath = url.path.removingPercentEncoding ?? url.path
        guard let fileURL = map.hostURL(forGuestPath: guestPath),
              let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "text/plain", "Access-Control-Allow-Origin": "*"])
            if let response {
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(Data("Not found".utf8))
                urlSchemeTask.didFinish()
            } else {
                urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            }
            return
        }
        let headers = [
            "Content-Type": Self.mimeType(for: fileURL),
            "Content-Length": String(data.count),
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-cache"
        ]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            urlSchemeTask.didFailWithError(URLError(.cannotParseResponse))
            return
        }
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    // Requests are answered synchronously in `start`, so there is nothing to cancel.
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    static func mimeType(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs", "cjs": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "woff": return "font/woff"
        case "woff2": return "font/woff2"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "wasm": return "application/wasm"
        case "txt", "md": return "text/plain; charset=utf-8"
        default:
            if let type = UTType(filenameExtension: ext), let mime = type.preferredMIMEType { return mime }
            return "application/octet-stream"
        }
    }
}

// MARK: - Page bridge (acquireVsCodeApi) and VS Code theme variables

enum ExtensionWebviewScripts {
    static let bridge = #"""
(function () {
  if (window.__3012_bridge) return;
  window.__3012_bridge = true;
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.vscodeHost;
  function send(kind, data) {
    if (!handler) return;
    try { handler.postMessage(JSON.stringify({ kind: kind, data: data === undefined ? null : data })); } catch (e) {}
  }
  var state;
  var acquired = false;
  window.acquireVsCodeApi = function () {
    if (acquired) throw new Error('An instance of the VS Code API has already been acquired');
    acquired = true;
    return Object.freeze({
      postMessage: function (m) { send('message', m); },
      getState: function () { return state; },
      setState: function (s) { state = s; return s; }
    });
  };
  window.__3012_deliver = function (data) {
    window.dispatchEvent(new MessageEvent('message', { data: data }));
  };
  window.__3012_setTheme = function (css, dark) {
    var el = document.getElementById('__3012_theme');
    if (!el) {
      el = document.createElement('style');
      el.id = '__3012_theme';
      (document.head || document.documentElement).appendChild(el);
    }
    el.textContent = css;
    var apply = function () {
      var b = document.body;
      if (!b) return;
      b.classList.remove('vscode-dark', 'vscode-light', 'vscode-high-contrast');
      b.classList.add(dark ? 'vscode-dark' : 'vscode-light');
      b.setAttribute('data-vscode-theme-kind', dark ? 'vscode-dark' : 'vscode-light');
    };
    apply();
    if (!document.body) document.addEventListener('DOMContentLoaded', apply);
  };
  window.addEventListener('error', function (e) { send('log', 'Lỗi trong webview: ' + (e && e.message)); });
})();
"""#

    /// CSS variables that VS Code injects into every webview (subset), derived from the active editor palette.
    static func themeCSS(for p: IDEColorPalette) -> String {
        func c(_ value: String) -> String {
            let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.hasPrefix("#") ? t : "#" + t
        }
        let bg = c(p.editorBackground)
        let fg = c(p.foreground)
        let accent = c(p.accent)
        let side = c(p.sidebarBackground)
        let head = c(p.headerBackground)
        let muted = c(p.gutterForeground)
        let line = c(p.currentLineBackground)
        let sel = c(p.selectionBackground)
        let scheme = p.isDark ? "dark" : "light"
        return """
        :root {
          color-scheme: \(scheme);
          --vscode-font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
          --vscode-font-size: 13px;
          --vscode-font-weight: normal;
          --vscode-editor-font-family: Menlo, "SF Mono", Courier, monospace;
          --vscode-editor-font-size: 13px;
          --vscode-editor-font-weight: normal;
          --vscode-editor-background: \(bg);
          --vscode-editor-foreground: \(fg);
          --vscode-editor-selectionBackground: \(sel);
          --vscode-editor-lineHighlightBackground: \(line);
          --vscode-editorWidget-background: \(head);
          --vscode-editorWidget-border: \(line);
          --vscode-foreground: \(fg);
          --vscode-descriptionForeground: \(muted);
          --vscode-disabledForeground: \(muted);
          --vscode-focusBorder: \(accent);
          --vscode-widget-border: \(line);
          --vscode-contrastBorder: \(line);
          --vscode-sideBar-background: \(side);
          --vscode-sideBar-foreground: \(fg);
          --vscode-sideBar-border: \(line);
          --vscode-sideBarTitle-foreground: \(fg);
          --vscode-sideBarSectionHeader-background: \(head);
          --vscode-panel-background: \(bg);
          --vscode-panel-border: \(line);
          --vscode-tab-activeBackground: \(bg);
          --vscode-tab-inactiveBackground: \(head);
          --vscode-editorGroupHeader-tabsBackground: \(head);
          --vscode-textLink-foreground: \(accent);
          --vscode-textLink-activeForeground: \(accent);
          --vscode-textPreformat-foreground: \(accent);
          --vscode-textBlockQuote-background: \(line);
          --vscode-textBlockQuote-border: \(accent);
          --vscode-textCodeBlock-background: \(line);
          --vscode-textSeparator-foreground: \(line);
          --vscode-button-background: \(accent);
          --vscode-button-foreground: #ffffff;
          --vscode-button-hoverBackground: \(accent);
          --vscode-button-secondaryBackground: \(line);
          --vscode-button-secondaryForeground: \(fg);
          --vscode-button-secondaryHoverBackground: \(sel);
          --vscode-input-background: \(head);
          --vscode-input-foreground: \(fg);
          --vscode-input-border: \(line);
          --vscode-input-placeholderForeground: \(muted);
          --vscode-inputOption-activeBorder: \(accent);
          --vscode-dropdown-background: \(head);
          --vscode-dropdown-foreground: \(fg);
          --vscode-dropdown-border: \(line);
          --vscode-checkbox-background: \(head);
          --vscode-checkbox-border: \(line);
          --vscode-list-hoverBackground: \(line);
          --vscode-list-activeSelectionBackground: \(sel);
          --vscode-list-activeSelectionForeground: \(fg);
          --vscode-list-inactiveSelectionBackground: \(line);
          --vscode-list-focusBackground: \(sel);
          --vscode-badge-background: \(accent);
          --vscode-badge-foreground: #ffffff;
          --vscode-progressBar-background: \(accent);
          --vscode-scrollbarSlider-background: \(line);
          --vscode-scrollbarSlider-hoverBackground: \(sel);
          --vscode-errorForeground: #f14c4c;
          --vscode-editorError-foreground: #f14c4c;
          --vscode-editorWarning-foreground: #cca700;
          --vscode-editorInfo-foreground: #3794ff;
          --vscode-testing-iconPassed: #73c991;
          --vscode-testing-iconFailed: #f14c4c;
          --vscode-charts-red: #f14c4c;
          --vscode-charts-blue: #3794ff;
          --vscode-charts-yellow: #cca700;
          --vscode-charts-orange: #d18616;
          --vscode-charts-green: #89d185;
          --vscode-charts-purple: #b180d7;
        }
        html { background-color: var(--vscode-editor-background); }
        body {
          background-color: transparent;
          color: var(--vscode-editor-foreground);
          font-family: var(--vscode-font-family);
          font-weight: var(--vscode-font-weight);
          font-size: var(--vscode-font-size);
          margin: 0;
          padding: 0 20px;
        }
        img, video { max-width: 100%; max-height: 100%; }
        a, a code { color: var(--vscode-textLink-foreground); }
        a:hover { color: var(--vscode-textLink-activeForeground); }
        code { color: var(--vscode-textPreformat-foreground); font-family: var(--vscode-editor-font-family); }
        blockquote { background: var(--vscode-textBlockQuote-background); border-color: var(--vscode-textBlockQuote-border); }
        ::selection { background-color: var(--vscode-editor-selectionBackground); }
        """
    }
}

// MARK: - One webview tab

/// Owns the WKWebView so a tab keeps its page state while the user switches to another tab.
@MainActor
public final class ExtensionWebviewController: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView

    /// A message the page sent with `acquireVsCodeApi().postMessage(...)`.
    var onMessage: ((Any) -> Void)?
    /// A `command:` link inside the page (id, arguments).
    var onCommand: ((String, [Any]) -> Void)?
    /// Diagnostics from the page (JavaScript errors).
    var onLog: ((String) -> Void)?

    private var loaded = false
    private var queuedMessages: [Any] = []
    private var themeCSS = ""
    private var themeIsDark = true

    init(map: ExtensionGuestPathMap) {
        let configuration = WKWebViewConfiguration()
        let content = WKUserContentController()
        configuration.userContentController = content
        configuration.allowsInlineMediaPlayback = true
        configuration.setURLSchemeHandler(ExtensionResourceSchemeHandler(map: map), forURLScheme: ExtensionWebview.scheme)
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        content.add(WeakWebviewScriptProxy(target: self), name: "vscodeHost")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        installUserScripts()
    }

    /// Releases the page and the script handler (called when the tab is closed).
    func teardown() {
        onMessage = nil
        onCommand = nil
        onLog = nil
        webView.stopLoading()
        webView.configuration.userContentController.removeAllUserScripts()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "vscodeHost")
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    private static func jsString(_ text: String) -> String {
        guard let data = try? JSONEncoder().encode(text), let literal = String(data: data, encoding: .utf8) else { return "\"\"" }
        return literal
    }

    private func installUserScripts() {
        let content = webView.configuration.userContentController
        content.removeAllUserScripts()
        content.addUserScript(WKUserScript(source: ExtensionWebviewScripts.bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if !themeCSS.isEmpty {
            let call = "window.__3012_setTheme(\(Self.jsString(themeCSS)), \(themeIsDark ? "true" : "false"));"
            content.addUserScript(WKUserScript(source: call, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
    }

    /// Applies the editor palette as VS Code theme variables (new pages and the page that is already loaded).
    func applyTheme(_ palette: IDEColorPalette) {
        let css = ExtensionWebviewScripts.themeCSS(for: palette)
        guard css != themeCSS else { return }
        themeCSS = css
        themeIsDark = palette.isDark
        installUserScripts()
        if loaded {
            let call = "window.__3012_setTheme && window.__3012_setTheme(\(Self.jsString(css)), \(palette.isDark ? "true" : "false"));"
            webView.evaluateJavaScript(call, completionHandler: nil)
        }
    }

    /// `webview.html = ...`
    func loadHTML(_ html: String) {
        loaded = false
        webView.loadHTMLString(html, baseURL: ExtensionWebview.baseURL)
    }

    /// `webview.postMessage(...)`: delivered once the page has finished loading.
    func deliver(_ data: Any) {
        guard loaded else {
            queuedMessages.append(data)
            if queuedMessages.count > 200 { queuedMessages.removeFirst(queuedMessages.count - 200) }
            return
        }
        send(data)
    }

    private func send(_ data: Any) {
        webView.callAsyncJavaScript(
            "window.__3012_deliver && window.__3012_deliver(data);",
            arguments: ["data": data],
            in: nil,
            in: .page,
            completionHandler: nil
        )
    }

    // MARK: WKScriptMessageHandler

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "vscodeHost",
              let text = message.body as? String,
              let raw = text.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let kind = object["kind"] as? String else { return }
        switch kind {
        case "message":
            onMessage?(object["data"] ?? NSNull())
        case "log":
            if let line = object["data"] as? String { onLog?(line) }
        default:
            break
        }
    }

    // MARK: WKNavigationDelegate

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        let pending = queuedMessages
        queuedMessages.removeAll()
        for item in pending { send(item) }
    }

    public func webView(_ webView: WKWebView,
                        decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "command" {
            // command:some.id?["arg"] — run a command in the extension host.
            let rest = String(url.absoluteString.dropFirst("command:".count))
            let id = rest.split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
            var args: [Any] = []
            if let query = url.query?.removingPercentEncoding, let raw = query.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed]) {
                args = (parsed as? [Any]) ?? [parsed]
            }
            if !id.isEmpty { onCommand?(id, args) }
            decisionHandler(.cancel)
            return
        }
        if navigationAction.navigationType == .linkActivated, ["http", "https", "mailto", "tel"].contains(scheme) {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    // MARK: WKUIDelegate

    public func webView(_ webView: WKWebView,
                        createWebViewWith configuration: WKWebViewConfiguration,
                        for navigationAction: WKNavigationAction,
                        windowFeatures: WKWindowFeatures) -> WKWebView? {
        // target="_blank" / window.open: hand web links to the system browser.
        if let url = navigationAction.request.url, ["http", "https"].contains((url.scheme ?? "").lowercased()) {
            UIApplication.shared.open(url)
        }
        return nil
    }
}

/// Keeps the WKUserContentController from retaining the controller (it holds its handlers strongly).
private final class WeakWebviewScriptProxy: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?

    init(target: WKScriptMessageHandler) {
        self.target = target
        super.init()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

/// A tab opened by an extension in the editor tab bar.
@MainActor
public final class ExtensionWebviewPanel: ObservableObject, Identifiable {
    public let id: String
    let sessionID: String
    let hostPanelID: String
    public let extensionID: String
    public let extensionName: String
    public let viewType: String
    @Published public var title: String
    /// The Node host that drives this tab has stopped.
    @Published public var hostEnded = false
    let controller: ExtensionWebviewController

    init(sessionID: String, hostPanelID: String, extensionID: String, extensionName: String,
         viewType: String, title: String, map: ExtensionGuestPathMap) {
        self.id = sessionID + ":" + hostPanelID
        self.sessionID = sessionID
        self.hostPanelID = hostPanelID
        self.extensionID = extensionID
        self.extensionName = extensionName
        self.viewType = viewType
        self.title = title
        self.controller = ExtensionWebviewController(map: map)
    }
}

// MARK: - SwiftUI

struct ExtensionWebviewRepresentable: UIViewRepresentable {
    let controller: ExtensionWebviewController
    let palette: IDEColorPalette

    func makeUIView(context: Context) -> WKWebView {
        controller.applyTheme(palette)
        return controller.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        controller.applyTheme(palette)
    }
}

/// A chip in the horizontal tab bar for a tab an extension opened (same look as the file tabs).
struct ExtensionWebviewTabChip: View {
    @ObservedObject var panel: ExtensionWebviewPanel
    let isSelected: Bool
    let palette: IDEColorPalette
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(isSelected ? Color(hex: palette.accent) : Color.clear)
                .frame(height: 2.5)
            HStack(spacing: 5) {
                Image(systemName: panel.hostEnded ? "exclamationmark.triangle.fill" : "macwindow")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(panel.hostEnded ? .orange : Color(hex: palette.accent))
                Text(panel.title)
                    .font(.system(size: 12, weight: isSelected ? .bold : .regular))
                    .foregroundColor(Color(hex: isSelected ? palette.foreground : palette.gutterForeground))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
        }
        .background(isSelected ? Color(hex: palette.editorBackground) : Color(hex: palette.sidebarBackground).opacity(0.65))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isSelected ? Color(hex: palette.accent).opacity(0.45) : Color.white.opacity(0.06), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .opacity(isSelected ? 1.0 : 0.76)
        .onTapGesture(perform: onSelect)
    }
}

/// The content area shown instead of the code editor while a webview tab is selected.
struct ExtensionWebviewTabView: View {
    @ObservedObject var panel: ExtensionWebviewPanel
    let palette: IDEColorPalette

    var body: some View {
        ZStack(alignment: .top) {
            Color(hex: palette.editorBackground)
            ExtensionWebviewRepresentable(controller: panel.controller, palette: palette)
            if panel.hostEnded {
                Text("Tiến trình extension đã dừng — giao diện này không còn nhận phản hồi. Chạy lại lệnh trong Extensions để mở lại.")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(Color.orange.opacity(0.92))
            }
        }
    }
}
