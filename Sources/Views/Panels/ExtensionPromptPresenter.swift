import SwiftUI
import UIKit

/// Native dialogs for the prompts a VS Code extension opens (`showInputBox`, `showQuickPick`, message buttons,
/// `createQuickPick` / `createInputBox`). UIKit is used so a prompt can appear on top of whatever is on screen,
/// including the Extensions sheet the command was started from.
///
/// Answers: input → String, message → index of the button, quick pick → index (or [index] when picking many);
/// nil = cancelled (the extension receives `undefined`, as in VS Code).
@MainActor
enum ExtensionPromptPresenter {
    /// Prompts are shown one at a time, in the order the extensions asked (VS Code shows one input at a time too).
    /// Presenting a second alert while one is visible, or during a sheet transition, is silently ignored by UIKit and
    /// left the extension waiting forever (e.g. an input asking for a base URL that never appeared).
    private static var queueTail: Task<Void, Never>?

    static func present(_ request: [String: Any], extensionName: String) async -> Any? {
        let previous = queueTail
        let task = Task { @MainActor () -> Any? in
            _ = await previous?.value
            return await presentNow(request, extensionName: extensionName)
        }
        queueTail = Task { @MainActor in _ = await task.value }
        return await task.value
    }

    private static func presentNow(_ request: [String: Any], extensionName: String) async -> Any? {
        let kind = request["kind"] as? String ?? ""
        switch kind {
        case "input":
            return await input(request, extensionName: extensionName)
        case "message":
            return await message(request, extensionName: extensionName)
        case "quickPick":
            return await quickPick(request, extensionName: extensionName)
        default:
            return nil
        }
    }

    /// Presents `controller` on the top view controller, waiting for transitions to end and retrying when UIKit did
    /// not show it; after ~10 s it gives up so the extension gets `undefined` instead of hanging.
    private static func show(_ controller: UIViewController, attempt: Int = 0, onGiveUp: @escaping () -> Void) {
        func retry() {
            guard attempt < 40 else { onGiveUp(); return }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 250_000_000)
                show(controller, attempt: attempt + 1, onGiveUp: onGiveUp)
            }
        }
        if controller.presentingViewController != nil { return }
        guard let host = topViewController(), host !== controller else { retry(); return }
        if host.transitionCoordinator != nil || host.isBeingPresented || host.isBeingDismissed {
            retry()
            return
        }
        host.present(controller, animated: true)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            if controller.presentingViewController == nil && !controller.isBeingPresented { retry() }
        }
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let window = windows.first { $0.isKeyWindow } ?? windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }

    private static func text(_ request: [String: Any], _ key: String) -> String {
        (request[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: Input box

    private static func input(_ request: [String: Any], extensionName: String) async -> Any? {
        let title = text(request, "title")
        var body = text(request, "prompt")
        let validation = text(request, "validationMessage")
        if !validation.isEmpty { body += (body.isEmpty ? "" : "\n\n") + "⚠︎ " + validation }
        let alert = UIAlertController(title: title.isEmpty ? extensionName : title,
                                      message: body.isEmpty ? nil : body,
                                      preferredStyle: .alert)
        let password = request["password"] as? Bool ?? false
        alert.addTextField { field in
            field.placeholder = text(request, "placeHolder")
            field.text = request["value"] as? String
            field.isSecureTextEntry = password
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.spellCheckingType = .no
            field.clearButtonMode = .whileEditing
            if password { field.textContentType = .password }
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            var finished = false
            func finish(_ value: Any?) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
            }
            alert.addAction(UIAlertAction(title: tr("Hủy", "Cancel"), style: .cancel) { _ in finish(nil) })
            alert.addAction(UIAlertAction(title: "OK", style: .default) { [weak alert] _ in
                finish(alert?.textFields?.first?.text ?? "")
            })
            show(alert) { finish(nil) }
        }
    }

    // MARK: Message with buttons

    private static func message(_ request: [String: Any], extensionName: String) async -> Any? {
        let items = (request["items"] as? [String]) ?? []
        var body = text(request, "message")
        let detail = text(request, "detail")
        if !detail.isEmpty { body += "\n\n" + detail }
        let severity = request["severity"] as? String ?? "info"
        let prefix = severity == "error" ? "✖︎ " : (severity == "warning" ? "⚠︎ " : "")
        let alert = UIAlertController(title: prefix + extensionName, message: body, preferredStyle: .alert)
        return await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            var finished = false
            func finish(_ value: Any?) {
                guard !finished else { return }
                finished = true
                continuation.resume(returning: value)
            }
            for (index, item) in items.enumerated() {
                alert.addAction(UIAlertAction(title: item, style: .default) { _ in finish(index) })
            }
            alert.addAction(UIAlertAction(title: tr("Đóng", "Close"), style: .cancel) { _ in finish(nil) })
            show(alert) { finish(nil) }
        }
    }

    // MARK: Quick pick

    private static func quickPick(_ request: [String: Any], extensionName: String) async -> Any? {
        let rawItems = (request["items"] as? [[String: Any]]) ?? []
        let items = rawItems.enumerated().map { index, item in
            ExtensionQuickPickItem(index: index,
                                   label: item["label"] as? String ?? "",
                                   description: item["description"] as? String ?? "",
                                   detail: item["detail"] as? String ?? "",
                                   picked: item["picked"] as? Bool ?? false)
        }
        guard !items.isEmpty else { return nil }
        let title = text(request, "title")
        let placeholder = text(request, "placeHolder")
        let many = request["canPickMany"] as? Bool ?? false
        return await withCheckedContinuation { (continuation: CheckedContinuation<Any?, Never>) in
            var finished = false
            weak var controller: UIViewController?
            func finish(_ value: Any?) {
                guard !finished else { return }
                finished = true
                controller?.dismiss(animated: true)
                continuation.resume(returning: value)
            }
            let view = ExtensionQuickPickView(
                title: title.isEmpty ? extensionName : title,
                placeholder: placeholder,
                items: items,
                canPickMany: many,
                onDone: { finish($0) }
            )
            let hosting = UIHostingController(rootView: view)
            hosting.modalPresentationStyle = .formSheet
            // Swiping the sheet away would leave the extension waiting forever: use Cancel instead.
            hosting.isModalInPresentation = true
            controller = hosting
            show(hosting) { finish(nil) }
        }
    }

    private static func tr(_ vi: String, _ en: String) -> String {
        let code = Locale.preferredLanguages.first?.lowercased() ?? ""
        return code.hasPrefix("vi") ? vi : en
    }
}

struct ExtensionQuickPickItem: Identifiable {
    let index: Int
    let label: String
    let description: String
    let detail: String
    let picked: Bool
    var id: Int { index }
}

struct ExtensionQuickPickView: View {
    let title: String
    let placeholder: String
    let items: [ExtensionQuickPickItem]
    let canPickMany: Bool
    let onDone: (Any?) -> Void

    @State private var query = ""
    @State private var selection: Set<Int> = []

    private var filtered: [ExtensionQuickPickItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter { ($0.label + " " + $0.description + " " + $0.detail).lowercased().contains(q) }
    }

    var body: some View {
        NavigationView {
            List {
                if !placeholder.isEmpty {
                    Text(placeholder).font(.system(size: 12)).foregroundColor(.secondary)
                }
                ForEach(filtered) { item in
                    Button {
                        if canPickMany {
                            if selection.contains(item.index) { selection.remove(item.index) } else { selection.insert(item.index) }
                        } else {
                            onDone(item.index)
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            if canPickMany {
                                Image(systemName: selection.contains(item.index) ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(.accentColor)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.label).font(.system(size: 14, weight: .semibold)).foregroundColor(.primary)
                                    if !item.description.isEmpty {
                                        Text(item.description).font(.system(size: 12)).foregroundColor(.secondary)
                                    }
                                }
                                if !item.detail.isEmpty {
                                    Text(item.detail).font(.system(size: 11.5)).foregroundColor(.secondary).lineLimit(3)
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(Locale.preferredLanguages.first?.hasPrefix("vi") == true ? "Hủy" : "Cancel") { onDone(nil) }
                }
                // `if` around a ToolbarItem needs iOS 16; the condition goes inside the item instead.
                ToolbarItem(placement: .confirmationAction) {
                    if canPickMany {
                        Button("OK") { onDone(selection.sorted()) }
                    }
                }
            }
            .onAppear { selection = Set(items.filter { $0.picked }.map { $0.index }) }
        }
        .navigationViewStyle(.stack)
    }
}

// MARK: - Extension settings (contributes.configuration) — values the extension reads with getConfiguration()

/// One editable setting declared by an extension.
struct ExtensionSettingField: Identifiable {
    enum Kind { case string, number, integer, boolean, choice([String]), json }
    let key: String
    let title: String
    let summary: String
    let kind: Kind
    let defaultValue: Any?
    var id: String { key }

    var looksSecret: Bool {
        let lower = key.lowercased()
        return ["apikey", "api_key", "token", "secret", "password"].contains { lower.contains($0) }
    }
}

enum ExtensionSettingsStore {
    /// Same file the Node host reads (`/opt/3012-ext/.state/settings.json`); the host notices changes within ~2 s.
    static var file: URL { ExtensionPaths.root.appendingPathComponent(".state/settings.json") }

    static func load() -> [String: Any] {
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    static func save(_ values: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(values),
              let data = try? JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    static func fields(for ext: InstalledExtension) -> [ExtensionSettingField] {
        let dir = ExtensionPaths.root.appendingPathComponent(ext.directoryName, isDirectory: true)
        guard let raw = try? Data(contentsOf: dir.appendingPathComponent("package.json")),
              let cleaned = ExtensionStoreService.stripJSONComments(from: raw),
              let pkg = try? JSONSerialization.jsonObject(with: cleaned) as? [String: Any],
              let contributes = pkg["contributes"] as? [String: Any] else { return [] }
        var blocks: [[String: Any]] = []
        if let one = contributes["configuration"] as? [String: Any] { blocks = [one] }
        if let many = contributes["configuration"] as? [[String: Any]] { blocks = many }
        var out: [ExtensionSettingField] = []
        for block in blocks {
            let properties = (block["properties"] as? [String: Any]) ?? [:]
            for key in properties.keys.sorted() {
                guard let spec = properties[key] as? [String: Any] else { continue }
                let types: [String] = (spec["type"] as? [String]) ?? [(spec["type"] as? String) ?? "string"]
                let kind: ExtensionSettingField.Kind
                if let choices = spec["enum"] as? [Any], !choices.isEmpty {
                    kind = .choice(choices.map { "\($0)" })
                } else if types.contains("boolean") {
                    kind = .boolean
                } else if types.contains("integer") {
                    kind = .integer
                } else if types.contains("number") {
                    kind = .number
                } else if types.contains("string") {
                    kind = .string
                } else {
                    kind = .json
                }
                let summary = (spec["markdownDescription"] as? String) ?? (spec["description"] as? String) ?? ""
                let title = (spec["title"] as? String) ?? key
                out.append(ExtensionSettingField(key: key, title: title, summary: summary, kind: kind, defaultValue: spec["default"]))
            }
        }
        return out
    }
}

struct ExtensionSettingsSheet: View {
    let ext: InstalledExtension
    @ObservedObject var preferences: EditorPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var fields: [ExtensionSettingField] = []
    @State private var values: [String: String] = [:]
    @State private var bools: [String: Bool] = [:]
    @State private var filter = ""
    @State private var saved = false

    private var visibleFields: [ExtensionSettingField] {
        let q = filter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return fields }
        return fields.filter { ($0.key + " " + $0.summary).lowercased().contains(q) }
    }

    var body: some View {
        CompatibleNavigationContainer {
            List {
                if fields.isEmpty {
                    Text(preferences.tr("Extension này không khai báo cài đặt nào.", "This extension declares no settings."))
                        .font(.system(size: 12.5)).foregroundColor(.secondary)
                }
                ForEach(visibleFields) { field in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(field.key).font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        if !field.summary.isEmpty {
                            Text(field.summary).font(.system(size: 11.5)).foregroundColor(.secondary).lineLimit(4)
                        }
                        editor(for: field)
                    }
                    .padding(.vertical, 2)
                }
                if !fields.isEmpty {
                    Section {
                        Text(preferences.tr(
                            "Lưu vào /opt/3012-ext/.state/settings.json (dùng chung cho mọi extension, giống settings.json của VS Code). Extension đang chạy nhận thay đổi sau khoảng 2 giây; khoá API nên nhập bằng lệnh của extension (được lưu vào secret storage).",
                            "Saved to /opt/3012-ext/.state/settings.json (shared by all extensions, like VS Code's settings.json). A running extension picks the change up within ~2 s; API keys are better entered through the extension's own command (stored in its secret storage)."
                        ))
                        .font(.system(size: 11)).foregroundColor(.secondary)
                    }
                }
            }
            .searchable(text: $filter)
            .navigationTitle(ext.displayName)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(preferences.tr("Đóng", "Close")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saved ? preferences.tr("Đã lưu", "Saved") : preferences.tr("Lưu", "Save")) { save() }
                        .disabled(fields.isEmpty)
                }
            }
            .onAppear(perform: load)
        }
    }

    @ViewBuilder
    private func editor(for field: ExtensionSettingField) -> some View {
        switch field.kind {
        case .boolean:
            Toggle(preferences.tr("Bật", "On"), isOn: Binding(get: { bools[field.key] ?? false }, set: { bools[field.key] = $0; saved = false }))
                .font(.system(size: 12.5))
        case .choice(let options):
            Picker("", selection: Binding(get: { values[field.key] ?? "" }, set: { values[field.key] = $0; saved = false })) {
                Text(preferences.tr("(mặc định)", "(default)")).tag("")
                ForEach(options, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
        default:
            let binding = Binding(get: { values[field.key] ?? "" }, set: { values[field.key] = $0; saved = false })
            let hint = field.defaultValue.map { "\($0)" } ?? ""
            if field.looksSecret {
                SecureField(hint, text: binding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, design: .monospaced))
            } else {
                TextField(hint, text: binding)
                    .textFieldStyle(.roundedBorder)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .font(.system(size: 12.5, design: .monospaced))
            }
        }
    }

    private func load() {
        fields = ExtensionSettingsStore.fields(for: ext)
        let stored = ExtensionSettingsStore.load()
        for field in fields {
            guard let value = stored[field.key] else { continue }
            switch field.kind {
            case .boolean: bools[field.key] = value as? Bool ?? false
            case .json:
                if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
                    values[field.key] = String(decoding: data, as: UTF8.self)
                }
            default: values[field.key] = "\(value)"
            }
        }
    }

    private func save() {
        var stored = ExtensionSettingsStore.load()
        for field in fields {
            switch field.kind {
            case .boolean:
                if let on = bools[field.key] { stored[field.key] = on }
            case .integer:
                let text = (values[field.key] ?? "").trimmingCharacters(in: .whitespaces)
                if text.isEmpty { stored[field.key] = nil } else if let n = Int(text) { stored[field.key] = n }
            case .number:
                let text = (values[field.key] ?? "").trimmingCharacters(in: .whitespaces)
                if text.isEmpty { stored[field.key] = nil } else if let n = Double(text) { stored[field.key] = n }
            case .json:
                let text = (values[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { stored[field.key] = nil }
                else if let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                    stored[field.key] = object
                }
            default:
                let text = values[field.key] ?? ""
                if text.isEmpty { stored[field.key] = nil } else { stored[field.key] = text }
            }
        }
        ExtensionSettingsStore.save(stored)
        saved = true
    }
}
