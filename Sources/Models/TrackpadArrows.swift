import Foundation

/// Turns the keyboard's trackpad mode (hold the space bar and slide) into arrow key presses: one per character
/// width sideways, one per line (a bit more, so it is not triggered by accident) up and down.
public struct TrackpadArrows {
    private var last: CGPoint?
    private var x: CGFloat = 0
    private var y: CGFloat = 0

    public init() {}

    public mutating func begin(at point: CGPoint) {
        last = point
        x = 0
        y = 0
    }

    public mutating func end() { last = nil }

    /// Arrows for the movement since the previous point: positive is right / down.
    public mutating func move(to point: CGPoint, cell: CGSize) -> (horizontal: Int, vertical: Int) {
        guard let previous = last else {
            begin(at: point)
            return (0, 0)
        }
        last = point
        x += point.x - previous.x
        y += point.y - previous.y
        let stepX = min(14, max(7, cell.width))
        let stepY = min(34, max(22, cell.height * 1.5))
        var horizontal = 0
        var vertical = 0
        // One axis at a time: a slightly slanted slide must not press both.
        if abs(x) / stepX >= abs(y) / stepY {
            horizontal = Int(x / stepX)
            if horizontal != 0 {
                x -= CGFloat(horizontal) * stepX
                y = 0
            }
        } else {
            vertical = Int(y / stepY)
            if vertical != 0 {
                y -= CGFloat(vertical) * stepY
                x = 0
            }
        }
        return (horizontal, vertical)
    }

    /// The bytes of the arrow keys; full-screen programs that ask for "application cursor" mode get `ESC O`.
    public static func bytes(horizontal: Int, vertical: Int, applicationCursor: Bool) -> [UInt8] {
        let prefix: [UInt8] = [0x1B, applicationCursor ? 0x4F : 0x5B]
        var result: [UInt8] = []
        for _ in 0..<min(abs(horizontal), 40) { result += prefix + [horizontal > 0 ? 0x43 : 0x44] }
        for _ in 0..<min(abs(vertical), 10) { result += prefix + [vertical > 0 ? 0x42 : 0x41] }
        return result
    }
}
