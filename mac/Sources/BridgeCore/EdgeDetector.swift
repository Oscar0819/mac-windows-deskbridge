import CoreGraphics
import Foundation

/// Notices when the Mac cursor is pushed against the outer screen edge that faces Windows. Thread-safe.
public final class EdgeDetector {
    private let lock = NSLock()
    private var side = ScreenSide.none
    private var displays: [CGRect] = []
    private var lastDisplay: CGRect?
    private var edge = EdgePush(), beyond = 0.0, last: CGPoint?, skipNext = false
    /// The cursor is on its way to the edge and will reach it within about half a second.
    public var approaching: () -> Void = {}

    public init() {}

    public func update(side: ScreenSide? = nil, displays: [CGRect]? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let side { self.side = side }
        if let displays { self.displays = displays; lastDisplay = nil }
        edge.reset()
    }

    /// Call when the cursor was put back on the Mac: macOS adds that jump to the next move it reports.
    public func cursorJumped() { lock.lock(); skipNext = true; edge = EdgePush(); beyond = 0; last = nil; lock.unlock() }

    /// Call for every move. Once the push is strong enough, returns how far down the edge (0-1) to enter Windows
    /// and how far the hand already moved past the edge, so that Windows can continue from there.
    public func push(at p: CGPoint, dx: Double, time: Double) -> (y: Double, carry: Double)? {
        lock.lock(); defer { lock.unlock() }
        let before = last
        last = p
        if skipNext { skipNext = false; return nil }
        guard side != .none else { return nil }
        let outward = side == .right ? dx : -dx
        edge.moved(outward, time: time)
        guard outward > 0 else { edge.reset(); beyond = 0; return nil }
        guard let d = displays.first(where: { atOuterEdge($0, p) }) else {
            edge.reset(); beyond = 0
            if edge.speed > 200, let d = displays.first(where: { $0.contains(p) }) {
                let ahead = side == .right ? d.maxX - p.x : p.x - d.minX
                if ahead < edge.speed * 0.5, !displays.contains(where: { $0.contains(CGPoint(x: side == .right ? d.maxX + 1 : d.minX - 1, y: p.y)) }) {
                    approaching()
                }
            }
            return nil
        }
        // The system stops the cursor at the edge but still reports the full move.
        let room = before.map { side == .right ? d.maxX - $0.x : $0.x - d.minX } ?? outward
        beyond += max(0, outward - max(0, room))
        guard edge.push(outward, time: time) else { return nil }
        let carry = min(beyond, 400)
        beyond = 0
        lastDisplay = d
        return (min(max((p.y - d.minY) / d.height, 0), 1), carry)
    }

    public func isAtEdge(_ p: CGPoint) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return side != .none && displays.contains { atOuterEdge($0, p) }
    }

    /// The side of the Windows desktop that faces the Mac.
    public var entryX: UInt16 { lock.lock(); defer { lock.unlock() }; return side == .left ? 65535 : 0 }

    /// Where the cursor comes back: inside the edge it left through, as far as the hand already went.
    public func returnPoint(_ fraction: Double, carry: Double = 0) -> CGPoint? {
        lock.lock(); defer { lock.unlock() }
        guard side != .none, let d = lastDisplay ?? displays.max(by: {
            side == .right ? $0.maxX < $1.maxX : $0.minX > $1.minX
        }) else { return nil }
        let inside = min(max(carry, 0), 400, d.width / 2)
        return CGPoint(x: side == .right ? d.maxX - 3 - inside : d.minX + 2 + inside,
                       y: min(d.minY + fraction * d.height, d.maxY - 1))
    }

    private func atOuterEdge(_ d: CGRect, _ p: CGPoint) -> Bool {
        guard p.y >= d.minY - 1, p.y <= d.maxY + 1 else { return false }
        let beyond: CGPoint
        if side == .right {
            guard p.x >= d.maxX - 1.5, p.x > d.minX else { return false }
            beyond = CGPoint(x: d.maxX + 1, y: p.y)
        } else {
            guard p.x <= d.minX + 1, p.x < d.maxX else { return false }
            beyond = CGPoint(x: d.minX - 1, y: p.y)
        }
        return !displays.contains { $0.contains(beyond) }
    }
}
