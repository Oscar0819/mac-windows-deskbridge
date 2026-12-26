import Foundation

/// Adds up pushing against a screen edge. A slow push needs some effort, so that reaching for a scroll bar does
/// not switch; a cursor that arrives with speed goes nearly straight through.
struct EdgePush {
    static let slowSpeed = 500.0, fastSpeed = 1500.0
    let slowResistance: Double, fastResistance: Double
    private var total = 0.0, lastPush = -1.0, lastMove = 0.0
    /// Points per second towards the edge, over about the last 40 ms.
    private(set) var speed = 0.0

    init(slow: Double = 40, fast: Double = 8) { slowResistance = slow; fastResistance = fast }

    var resistance: Double {
        let part = min(max((speed - Self.slowSpeed) / (Self.fastSpeed - Self.slowSpeed), 0), 1)
        return slowResistance + part * (fastResistance - slowResistance)
    }

    /// Call for every move, at the edge or not.
    mutating func moved(_ outward: Double, time: Double) {
        speed = max(0, speed * exp(-max(time - lastMove, 0) / 0.04) + outward / 0.04)
        lastMove = time
    }

    mutating func push(_ outward: Double, time: Double) -> Bool {
        if time - lastPush > 0.3 { total = 0 }
        lastPush = time
        total += outward
        guard total >= resistance else { return false }
        total = 0
        return true
    }

    mutating func reset() { total = 0 }
}
