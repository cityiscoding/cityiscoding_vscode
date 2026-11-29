import SwiftUI
import UIKit

/// Where each agent chat was left, so closing the panel (which destroys it) and coming back shows the same place.
final class ChatScrollMemory {
    static let shared = ChatScrollMemory()

    struct Position: Codable, Equatable {
        /// Message at the top of the screen.
        var message: UUID
        /// `scrollTo` anchor that puts that message back where it was (it may be partly above the screen).
        var anchor: Double
    }

    private static let key = "3012.agent.scrollPositions"
    /// A chat that is absent is at the bottom (follow new messages).
    private var positions: [String: Position]

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([String: Position].self, from: data) {
            positions = saved
        } else {
            positions = [:]
        }
    }

    func position(for chat: String) -> Position? { positions[chat] }

    func remember(_ position: Position?, for chat: String) {
        positions[chat] = position
    }

    func save() {
        // Old chats are deleted over time: keep the table small.
        if positions.count > 60 {
            for key in Array(positions.keys.prefix(positions.count - 40)) { positions[key] = nil }
        }
        if let data = try? JSONEncoder().encode(positions) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    /// The topmost message on screen and the anchor that restores it. `frames` are in the scroll view's space.
    static func topPosition(frames: [UUID: CGRect], viewportHeight: CGFloat) -> Position? {
        let visible = frames.filter { $0.value.maxY > 1 && $0.value.minY < viewportHeight }
        guard let top = visible.min(by: { $0.value.minY < $1.value.minY }) else { return nil }
        // scrollTo(id, anchor: y) aligns the point y of the row with the point y of the viewport:
        // minY = y * (viewport - rowHeight).
        let room = viewportHeight - top.value.height
        let anchor = abs(room) < 1 ? 0 : Double(top.value.minY / room)
        return Position(message: top.key, anchor: min(1, max(0, anchor)))
    }
}

struct ChatRowFramesKey: PreferenceKey {
    static var defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    /// Reports the row's frame in the chat's coordinate space.
    func trackChatRow(_ id: UUID, space: String) -> some View {
        background(GeometryReader { geometry in
            Color.clear.preference(key: ChatRowFramesKey.self, value: [id: geometry.frame(in: .named(space))])
        })
    }
}

/// Watches the enclosing UIScrollView: tells whether the reader is at the bottom, and whether they moved it
/// themselves (new content alone must not stop the chat from following).
struct ChatScrollProbe: UIViewRepresentable {
    /// (moved by the reader, distance from the bottom in points)
    var onScroll: (Bool, CGFloat) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.isUserInteractionEnabled = false
        view.onScroll = onScroll
        return view
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        uiView.onScroll = onScroll
        uiView.attach()
    }

    final class ProbeView: UIView {
        var onScroll: ((Bool, CGFloat) -> Void)?
        private var observation: NSKeyValueObservation?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach()
        }

        func attach() {
            guard observation == nil, window != nil else { return }
            var view = superview
            while let current = view, !(current is UIScrollView) { view = current.superview }
            guard let scroll = view as? UIScrollView else { return }
            observation = scroll.observe(\.contentOffset) { [weak self] scroll, _ in
                let byReader = scroll.isTracking || scroll.isDragging || scroll.isDecelerating
                let distance = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - scroll.bounds.height
                // KVO fires during layout; the view state must change afterwards.
                DispatchQueue.main.async { self?.onScroll?(byReader, distance) }
            }
        }
    }
}
