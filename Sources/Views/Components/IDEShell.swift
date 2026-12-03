import SwiftUI
import UIKit

/// The frame of the 6.0 interface: one set of motions and haptics, the title bar's command center and run button,
/// and VS Code's status bar.

/// Panels and drawers move the same way everywhere, and hardly move at all with "Reduce Motion" on.
enum IDEMotion {
    static var panel: Animation {
        UIAccessibility.isReduceMotionEnabled ? .linear(duration: 0.01) : .spring(response: 0.30, dampingFraction: 0.88)
    }

    static var quick: Animation {
        UIAccessibility.isReduceMotionEnabled ? .linear(duration: 0.01) : .easeOut(duration: 0.16)
    }
}

/// A light tap for switching areas and a firmer one for actions that start something. One generator each, kept
/// ready, so the feedback comes with the touch.
@MainActor
enum IDEHaptics {
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let impactGenerator = UIImpactFeedbackGenerator(style: .light)

    static func selection() {
        selectionGenerator.selectionChanged()
        selectionGenerator.prepare()
    }

    static func action() {
        impactGenerator.impactOccurred()
        impactGenerator.prepare()
    }
}

/// VS Code's command center: the project's name in a search-field capsule; a tap opens the command palette.
struct IDECommandCenter: View {
    let title: String
    var compact = false
    /// A dot after the name while a computer is paired.
    var dot: Color?
    let palette: IDEColorPalette
    let label: String
    let action: () -> Void

    var body: some View {
        Button {
            IDEHaptics.selection()
            action()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color(hex: palette.gutterForeground))
                Text(title)
                    .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                    .foregroundColor(Color(hex: palette.foreground))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let dot {
                    Circle().fill(dot).frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, compact ? 8 : 10)
            .frame(maxWidth: compact ? 180 : 420, alignment: .leading)
            .frame(height: compact ? 26 : 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(hex: palette.currentLineBackground)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color(hex: palette.foreground).opacity(0.10), lineWidth: 0.8))
            .contentShape(Rectangle())
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .buttonStyle(IDEPressStyle())
        .accessibilityLabel(label)
    }
}

/// The title bar's primary action, in VS Code's blue.
/// The Run label that follows the runner by itself, so the screen around it does not have to.
struct ObservedRunLabel: View {
    @ObservedObject var runner: CodeRunnerService
    let compact: Bool
    let tint: Color

    var body: some View {
        IDERunLabel(running: runner.isRunning, compact: compact, tint: tint)
    }
}

struct IDERunLabel: View {
    let running: Bool
    /// The icon alone on narrow screens.
    let compact: Bool
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            if running {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    .scaleEffect(0.65)
                    .frame(width: 12, height: 12)
            } else {
                Image(systemName: "play.fill")
                    .font(.system(size: 11, weight: .bold))
            }
            if !compact {
                Text("Run")
                    .font(.system(size: 12, weight: .semibold))
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, compact ? 0 : 11)
        .frame(width: compact ? 32 : nil, height: 30)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(tint))
        .contentShape(Rectangle())
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// VS Code's status bar (iPad and wide windows): the terminal system on the left in the accent colour, then the
/// branch and its changes; the language and the app version on the right.
struct IDEStatusBar: View {
    /// Observed here so the machine's state is current without redrawing the whole screen.
    @ObservedObject var vms = VirtualMachineService.shared
    let palette: IDEColorPalette
    let noMachine: String
    let branch: String
    let changes: Int
    let language: String
    let version: String
    let onMachine: () -> Void
    let onBranch: () -> Void
    let onLanguage: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            item(action: onMachine, background: Color(hex: palette.accent), foreground: .white) {
                Image(systemName: vms.runState.isActive ? "bolt.horizontal.fill" : "bolt.horizontal")
                Text(vms.primary?.name ?? noMachine)
            }
            item(action: onBranch) {
                Image(systemName: "arrow.triangle.branch")
                Text(changes > 0 ? "\(branch)*  \(changes)" : branch)
            }
            Spacer(minLength: 8)
            if !language.isEmpty {
                item(action: onLanguage) {
                    Text("UTF-8")
                    Text(language)
                }
            }
            Text("v" + version)
                .padding(.horizontal, 10)
        }
        .font(.system(size: 11, weight: .medium))
        .foregroundColor(Color(hex: palette.gutterForeground))
        .lineLimit(1)
        .frame(height: 24)
        .background(Color(hex: palette.headerBackground))
        .overlay(Rectangle().fill(Color(hex: palette.foreground).opacity(0.08)).frame(height: 1), alignment: .top)
    }

    private func item<Content: View>(action: @escaping () -> Void, background: Color = .clear, foreground: Color? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        Button(action: action) {
            HStack(spacing: 5, content: content)
                .foregroundColor(foreground ?? Color(hex: palette.gutterForeground))
                .padding(.horizontal, 10)
                .frame(maxHeight: .infinity)
                .background(background)
                .contentShape(Rectangle())
        }
        .buttonStyle(IDEPressStyle())
    }
}
