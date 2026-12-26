import Foundation

/// Follows the Windows cursor from the moves sent to it, so the Mac can take over at the edge at once instead of
/// waiting for Windows to receive the last moves and answer.
struct RemoteCursor {
    private let screen: ClientInfo, side: ScreenSide, entered: Double
    private var x: Double, y: Double
    /// Lighter than on the way out: there is rarely anything to aim for at the edge that faces the Mac.
    private var edge = EdgePush(slow: 12, fast: 4)
    private var beyond = 0.0

    private var maxX: Double { Double(screen.width - 1) }
    private var maxY: Double { Double(screen.height - 1) }

    /// Nil when there is no edge to come back through.
    init?(screen: ClientInfo, side: ScreenSide, entryY: Double, time: Double) {
        guard side != .none, screen.width > 1, screen.height > 1 else { return nil }
        self.screen = screen; self.side = side; entered = time
        x = side == .right ? 0 : Double(screen.width - 1)
        y = entryY * Double(screen.height - 1)
    }

    /// Returns where to come back once the cursor is pushed out: how far down (0-1) and how many pixels past the edge.
    mutating func move(_ dx: Int16, _ dy: Int16, holding: Bool, time: Double) -> (y: Double, carry: Double)? {
        let outward = side == .right ? -Double(dx) : Double(dx)
        edge.moved(outward, time: time)
        let nx = x + Double(dx)
        x = min(max(nx, 0), maxX)
        y = min(max(y + Double(dy), 0), maxY)
        let over = side == .right ? -nx : nx - maxX
        // Just after entering, a stray backward move must not send the cursor straight home.
        guard over > 0, outward > 0, !holding, time - entered > 0.05 else { edge.reset(); beyond = 0; return nil }
        beyond += over
        return edge.push(over, time: time) ? (y / maxY, beyond) : nil
    }
}
