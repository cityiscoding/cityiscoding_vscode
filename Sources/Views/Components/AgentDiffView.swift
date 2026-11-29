import SwiftUI

/// Unified diff of one agent edit, styled like Cursor desktop / Claude Code in the terminal: old and new line
/// numbers, a −/+ sign, full-width red rows for deleted lines and green rows for added ones, three context lines
/// around every change and folded "⋯ N unchanged lines" gaps. Long lines scroll sideways; long diffs fold.
struct AgentDiffView: View {
    let rows: [DiffRow]
    let palette: IDEColorPalette
    /// Rows shown before "Show all".
    var collapsedLimit = 40
    /// Tapping a numbered row (new line number, or old one for a deleted line).
    var onTapLine: ((Int) -> Void)?

    @State private var expanded = false

    private var visible: ArraySlice<DiffRow> { expanded ? rows[...] : rows.prefix(collapsedLimit) }

    private var numberWidth: CGFloat {
        let maxLine = rows.reduce(0) { max($0, $1.oldLine ?? 0, $1.newLine ?? 0) }
        return CGFloat(max(2, String(maxLine).count)) * 6.6 + 6
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.offset) { _, row in
                        line(row)
                    }
                }
            }
            if rows.count > collapsedLimit {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        Text(expanded ? "Thu gọn" : "Xem toàn bộ (\(rows.count) dòng)")
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Color(hex: palette.accent))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
            }
        }
        .background(Color.black.opacity(0.30))
        .cornerRadius(6)
    }

    @ViewBuilder
    private func line(_ row: DiffRow) -> some View {
        if row.kind == .gap {
            Text(row.text)
                .font(.system(size: 10, design: .monospaced).italic())
                .foregroundColor(Color(hex: palette.gutterForeground).opacity(0.85))
                .padding(.leading, numberWidth * 2 + 18)
                .padding(.vertical, 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.04))
        } else {
            HStack(spacing: 0) {
                number(row.oldLine)
                number(row.newLine)
                Text(sign(row.kind))
                    .frame(width: 16)
                    .foregroundColor(signColor(row.kind))
                Text(row.text.isEmpty ? " " : row.text)
                    .foregroundColor(textColor(row.kind))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.trailing, 10)
            }
            .font(.system(size: 10.5, design: .monospaced))
            .padding(.vertical, 1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(background(row.kind))
            .contentShape(Rectangle())
            .onTapGesture {
                if let target = row.newLine ?? row.oldLine { onTapLine?(target) }
            }
        }
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .frame(width: numberWidth, alignment: .trailing)
            .padding(.trailing, 3)
            .foregroundColor(Color(hex: palette.gutterForeground).opacity(0.75))
    }

    private func sign(_ kind: DiffRow.Kind) -> String {
        switch kind {
        case .added: return "+"
        case .removed: return "−"
        default: return " "
        }
    }

    private func signColor(_ kind: DiffRow.Kind) -> Color {
        switch kind {
        case .added: return Color(red: 0.45, green: 0.9, blue: 0.5)
        case .removed: return Color(red: 1.0, green: 0.5, blue: 0.5)
        default: return Color(hex: palette.gutterForeground)
        }
    }

    private func textColor(_ kind: DiffRow.Kind) -> Color {
        switch kind {
        case .added, .removed: return Color.white.opacity(0.95)
        default: return Color(hex: palette.foreground).opacity(0.8)
        }
    }

    private func background(_ kind: DiffRow.Kind) -> Color {
        switch kind {
        case .added: return Color(red: 0.0, green: 0.42, blue: 0.0).opacity(0.75)
        case .removed: return Color(red: 0.45, green: 0.0, blue: 0.0).opacity(0.80)
        default: return .clear
        }
    }
}
