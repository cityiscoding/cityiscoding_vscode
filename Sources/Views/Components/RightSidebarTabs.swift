import SwiftUI
import UIKit

/// Icon of an extension's activity container (PNG/JPEG on disk, a codicon mapped to an SF Symbol, or a monogram).
struct ExtensionContainerIcon: View {
    let item: ExtensionActivityContainer
    let size: CGFloat

    var body: some View {
        if let file = item.iconFile, let image = UIImage(contentsOfFile: file.path) {
            Image(uiImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
        } else if let symbol = item.symbol {
            Image(systemName: symbol).font(.system(size: size * 0.85))
        } else {
            Text(item.monogram)
                .font(.system(size: size * 0.62, weight: .bold, design: .rounded))
                .frame(width: size + 2, height: size + 2)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(lineWidth: 1.2))
        }
    }
}

/// Tabs on top of the right panel, like Cursor desktop's secondary side bar: the Agent plus one tab per extension
/// view container (`viewsContainers.activitybar`). `selection` nil = Agent.
struct RightSidebarTabStrip: View {
    let items: [ExtensionActivityContainer]
    @Binding var selection: String?
    let palette: IDEColorPalette
    let onSelect: (ExtensionActivityContainer) -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    tab(title: "Agent", selected: selection == nil) {
                        Image(systemName: "sparkles").font(.system(size: 12, weight: .semibold))
                    } action: {
                        selection = nil
                    }
                    ForEach(items) { item in
                        tab(title: item.title, selected: selection == item.id) {
                            ExtensionContainerIcon(item: item, size: 13)
                        } action: {
                            onSelect(item)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
            if selection != nil {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color(hex: palette.gutterForeground))
                        .frame(width: 34, height: 30)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Đóng")
            }
        }
        .frame(height: 34)
        .background(Color(hex: palette.headerBackground))
        .overlay(Rectangle().fill(Color.white.opacity(0.07)).frame(height: 1), alignment: .bottom)
    }

    private func tab<Icon: View>(title: String, selected: Bool, @ViewBuilder icon: () -> Icon, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                icon()
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .foregroundColor(selected ? Color(hex: palette.foreground) : Color(hex: palette.gutterForeground))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(selected ? Color(hex: palette.currentLineBackground) : Color.clear)
            .overlay(Rectangle().fill(selected ? Color(hex: palette.accent) : Color.clear).frame(height: 2), alignment: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
