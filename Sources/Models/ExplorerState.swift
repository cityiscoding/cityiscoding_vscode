import Foundation

/// What the file tree looked like: which folders are open and where it was scrolled, per project, with
/// project-relative paths (so it survives the app's container path changing).
public struct ExplorerState: Codable, Equatable {
    public var expanded: Set<String> = []
    public var top: String?

    public init() {}

    private static let limit = 400

    public mutating func set(_ path: String, expanded on: Bool) {
        if on {
            if expanded.count >= Self.limit { expanded.remove(expanded.sorted().last ?? "") }
            expanded.insert(path)
        } else {
            expanded.remove(path)
        }
    }

    /// After a rename or move, folders that were open stay open at their new place.
    public mutating func moved(from old: String, to new: String) {
        expanded = Set(expanded.map { Self.rewrite($0, from: old, to: new) })
        if let top { self.top = Self.rewrite(top, from: old, to: new) }
    }

    public mutating func removed(_ path: String) {
        expanded = expanded.filter { $0 != path && !$0.hasPrefix(path + "/") }
        if let top, top == path || top.hasPrefix(path + "/") { self.top = nil }
    }

    public static func rewrite(_ path: String, from old: String, to new: String) -> String {
        if path == old { return new }
        if path.hasPrefix(old + "/") { return new + String(path.dropFirst(old.count)) }
        return path
    }

    /// Whether `folder` may receive `item` (not itself, not its own sub-folder, not where it already is).
    public static func canMove(_ item: String, into folder: String) -> Bool {
        if item == folder || folder.hasPrefix(item + "/") { return false }
        return (item as NSString).deletingLastPathComponent != folder
    }

    /// `name copy.ext`, `name copy 2.ext`…
    public static func copyName(_ name: String, taken: (String) -> Bool) -> String {
        if !taken(name) { return name }
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty || name.hasPrefix(".") && !name.dropFirst().contains(".") ? name : (name as NSString).deletingPathExtension
        let suffix = stem == name ? "" : "." + ext
        var candidate = stem + " copy" + suffix
        var number = 2
        while taken(candidate) {
            candidate = "\(stem) copy \(number)\(suffix)"
            number += 1
        }
        return candidate
    }
}

/// The saved states of every project's tree.
@MainActor
public final class ExplorerStateStore: ObservableObject {
    public static let shared = ExplorerStateStore()

    @Published public private(set) var state = ExplorerState()
    private var project = ""
    private static let key = "3012.explorer.states"

    private init() {}

    private func all() -> [String: ExplorerState] {
        guard let data = UserDefaults.standard.data(forKey: Self.key),
              let decoded = try? JSONDecoder().decode([String: ExplorerState].self, from: data) else { return [:] }
        return decoded
    }

    public func open(project name: String) {
        guard name != project else { return }
        project = name
        state = all()[name] ?? ExplorerState()
    }

    private func save() {
        var states = all()
        states[project] = state
        if states.count > 40 { for key in states.keys.sorted().prefix(states.count - 30) where key != project { states[key] = nil } }
        if let data = try? JSONEncoder().encode(states) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    public func setExpanded(_ path: String, _ on: Bool) {
        state.set(path, expanded: on)
        save()
    }

    public func collapseAll() {
        state.expanded = []
        state.top = nil
        save()
    }

    public func moved(from old: String, to new: String) {
        state.moved(from: old, to: new)
        save()
    }

    public func removed(_ path: String) {
        state.removed(path)
        save()
    }

    /// Remembered without redrawing the tree (it changes while scrolling).
    public func rememberTop(_ path: String?) {
        var states = all()
        var current = state
        current.top = path
        states[project] = current
        if let data = try? JSONEncoder().encode(states) { UserDefaults.standard.set(data, forKey: Self.key) }
        pendingTop = path
    }

    private var pendingTop: String?
    public var savedTop: String? { pendingTop ?? state.top }
}
