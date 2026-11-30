import UIKit
import ObjectiveC
import SwiftTerm

/// Hold the space bar and slide to press the arrow keys, in every direction (history with up / down), like other
/// SSH clients. SwiftTerm only sends up / down on the alternate screen and its handlers sit in an extension that
/// cannot be overridden, so the three floating-cursor methods are replaced once.
@MainActor
enum TerminalTrackpad {
    private static var installed = false
    private static var arrows = TrackpadArrows()
    private static let feedback = UISelectionFeedbackGenerator()

    static func install() {
        guard !installed else { return }
        installed = true
        let type: AnyClass = SwiftTerm.TerminalView.self

        func replace(_ selector: String, _ block: Any) {
            guard let method = class_getInstanceMethod(type, NSSelectorFromString(selector)) else { return }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }

        let begin: @convention(block) (SwiftTerm.TerminalView, CGPoint) -> Void = { _, point in
            MainActor.assumeIsolated {
                arrows.begin(at: point)
                feedback.prepare()
            }
        }
        let update: @convention(block) (SwiftTerm.TerminalView, CGPoint) -> Void = { view, point in
            MainActor.assumeIsolated {
                let step = arrows.move(to: point, cell: view.caretFrame.size)
                guard step.horizontal != 0 || step.vertical != 0 else { return }
                view.send(TrackpadArrows.bytes(horizontal: step.horizontal, vertical: step.vertical,
                                               applicationCursor: view.getTerminal().applicationCursor))
                feedback.selectionChanged()
            }
        }
        let end: @convention(block) (SwiftTerm.TerminalView) -> Void = { _ in
            MainActor.assumeIsolated { arrows.end() }
        }
        replace("beginFloatingCursorAtPoint:", begin)
        replace("updateFloatingCursorAtPoint:", update)
        replace("endFloatingCursor", end)
    }
}
