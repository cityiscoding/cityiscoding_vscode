import SwiftUI

/// VS Code's activity bar, adapted to the device: a vertical icon rail on the left on iPad / wide screens, a bottom
/// bar on iPhone. Every main area (files, search, source control, terminal, extensions, agent) is one tap away and
/// the terminal toggles like Ctrl+` on the desktop.
public enum IDEActivityItem: String, CaseIterable, Identifiable {
    case explorer, search, git, terminal, extensions, agent, settings

    public var id: String { rawValue }

    var icon: String {
        switch self {
        case .explorer: return "doc.on.doc"
        case .search: return "magnifyingglass"
        case .git: return "arrow.triangle.branch"
        case .terminal: return "terminal"
        case .extensions: return "square.grid.2x2"
        case .agent: return "sparkles"
        case .settings: return "gearshape"
        }
    }

    func title(_ preferences: EditorPreferences) -> String {
        switch self {
        case .explorer: return preferences.tr("Tệp", "Files")
        case .search: return preferences.tr("Tìm", "Search")
        case .git: return "Git"
        case .terminal: return "Terminal"
        case .extensions: return preferences.tr("Mở rộng", "Extensions")
        case .agent: return "Agent"
        case .settings: return preferences.tr("Cài đặt", "Settings")
        }
    }
}

struct IDEActivityBar: View {
    let vertical: Bool
    /// Icons only and lower (while the terminal has the keyboard).
    var compact: Bool = false
    let palette: IDEColorPalette
    @ObservedObject var preferences: EditorPreferences
    let isActive: (IDEActivityItem) -> Bool
    let badge: (IDEActivityItem) -> Bool
    let onSelect: (IDEActivityItem) -> Void

    private var topItems: [IDEActivityItem] { [.explorer, .search, .git, .extensions] }

    var body: some View {
        if vertical {
            VStack(spacing: 4) {
                ForEach(topItems) { item in railButton(item) }
                Spacer(minLength: 8)
                railButton(.terminal)
                railButton(.agent)
                railButton(.settings)
            }
            .padding(.vertical, 8)
            .frame(width: 50)
            .frame(maxHeight: .infinity)
            .background(Color(hex: palette.headerBackground))
            .overlay(Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1), alignment: .trailing)
        } else {
            HStack(spacing: 0) {
                ForEach([IDEActivityItem.explorer, .search, .git, .terminal, .extensions, .agent]) { item in
                    barButton(item)
                }
            }
            .padding(.horizontal, 4)
            .padding(.top, 3)
            .frame(maxWidth: .infinity)
            .background(Color(hex: palette.headerBackground).ignoresSafeArea(edges: .bottom))
            .overlay(Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1), alignment: .top)
        }
    }

    private func railButton(_ item: IDEActivityItem) -> some View {
        let active = isActive(item)
        return Button {
            onSelect(item)
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: item.icon)
                    .font(.system(size: 19, weight: active ? .semibold : .regular))
                    .foregroundColor(active ? Color(hex: palette.foreground) : Color(hex: palette.gutterForeground))
                    .frame(width: 50, height: 44)
                if badge(item) {
                    Circle().fill(Color(hex: palette.accent)).frame(width: 7, height: 7).offset(x: -10, y: 9)
                }
            }
            .overlay(Rectangle().fill(active ? Color(hex: palette.accent) : Color.clear).frame(width: 2), alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title(preferences))
    }

    private func barButton(_ item: IDEActivityItem) -> some View {
        let active = isActive(item)
        return Button {
            onSelect(item)
        } label: {
            VStack(spacing: 2) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: item.icon)
                        .font(.system(size: 17, weight: active ? .semibold : .regular))
                        .frame(height: 22)
                    if badge(item) {
                        Circle().fill(Color(hex: palette.accent)).frame(width: 6, height: 6).offset(x: 5, y: -1)
                    }
                }
                if !compact {
                    Text(item.title(preferences))
                        .font(.system(size: 9.5, weight: active ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .foregroundColor(active ? Color(hex: palette.accent) : Color(hex: palette.gutterForeground))
            .frame(maxWidth: .infinity, minHeight: compact ? 34 : 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title(preferences))
    }
}
