import CoreGraphics
import Foundation

/// Notices when the Mac cursor is pushed against the outer screen edge that faces Windows. Thread-safe.
public final class EdgeDetector {
    /// Points of pushing needed, so that merely reaching for a scroll bar does not switch.
    public static let resistance = 40.0
    private let lock = NSLock()
    private var side = ScreenSide.none
    private var displays: [CGRect] = []
    private var lastDisplay: CGRect?
    private var pushed = 0.0, lastPush = 0.0, pausedUntil = 0.0

    public init() {}

    public func update(side: ScreenSide? = nil, displays: [CGRect]? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let side { self.side = side }
        if let displays { self.displays = displays; lastDisplay = nil }
        pushed = 0
    }

    /// Ignores pushes briefly. After the cursor is put back on the Mac, macOS reports that jump as a move.
    public func pause(until time: Double) { lock.lock(); pausedUntil = time; pushed = 0; lock.unlock() }

    /// Returns how far down the edge (0-1) to enter Windows, once the push is strong enough.
    public func push(at p: CGPoint, dx: Double, time: Double) -> Double? {
        lock.lock(); defer { lock.unlock() }
        let outward = side == .right ? dx : side == .left ? -dx : 0
        guard time >= pausedUntil, outward > 0, let d = displays.first(where: { atOuterEdge($0, p) }) else { pushed = 0; return nil }
        if time - lastPush > 0.3 { pushed = 0 }
        lastPush = time
        pushed += outward
        guard pushed >= Self.resistance else { return nil }
        pushed = 0
        lastDisplay = d
        return min(max((p.y - d.minY) / d.height, 0), 1)
    }

    public func isAtEdge(_ p: CGPoint) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return side != .none && displays.contains { atOuterEdge($0, p) }
    }

    /// The side of the Windows desktop that faces the Mac.
    public var entryX: UInt16 { lock.lock(); defer { lock.unlock() }; return side == .left ? 65535 : 0 }

    /// Where the cursor comes back: just inside the edge it left through.
    public func returnPoint(_ fraction: Double) -> CGPoint? {
        lock.lock(); defer { lock.unlock() }
        guard side != .none, let d = lastDisplay ?? displays.max(by: {
            side == .right ? $0.maxX < $1.maxX : $0.minX > $1.minX
        }) else { return nil }
        return CGPoint(x: side == .right ? d.maxX - 3 : d.minX + 2,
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
