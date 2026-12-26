import AppKit

/// Hides the Mac cursor while Windows is being controlled.
/// Mouse deltas keep arriving even when it reaches a screen edge, so it is never moved back: macOS adds the
/// distance of a warp to the next delta, which would show up as a jump on Windows.
final class CursorPin {
    private let lock = NSLock()
    private var saved: CGPoint?
    private let source = CGEventSource(stateID: .combinedSessionState)

    init() {
        // CGDisplayHideCursor only works for the front app unless this private window-server property is set.
        // Looked up at run time: if it ever disappears, the cursor stays visible and all else still works.
        typealias DefaultConnection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let all = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        if let a = dlsym(all, "_CGSDefaultConnection"), let b = dlsym(all, "CGSSetConnectionProperty") {
            let cid = unsafeBitCast(a, to: DefaultConnection.self)()
            _ = unsafeBitCast(b, to: SetProperty.self)(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        }
        keepMouseAlive()
    }

    /// Keeps the real mouse working right after we post a move of our own.
    private func keepMouseAlive() {
        guard let source else { return }
        source.localEventsSuppressionInterval = 0
        for s in [CGEventSuppressionState.eventSuppressionStateSuppressionInterval, .eventSuppressionStateRemoteMouseDrag] {
            source.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents], state: s)
        }
    }

    func engage() {
        lock.lock(); defer { lock.unlock() }
        guard saved == nil else { return }
        let here = CGEvent(source: nil)?.location ?? .zero
        saved = here
        CGDisplayHideCursor(CGMainDisplayID())
        CGAssociateMouseAndMouseCursorPosition(0)
    }

    /// Goes back to `point`, or to where the cursor was before.
    func release(to point: CGPoint? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard let p = saved else { return }
        saved = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        // A posted move instead of a warp: after a warp macOS may ignore the real mouse for a quarter of a second.
        if let e = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point ?? p, mouseButton: .left) {
            e.post(tap: .cgSessionEventTap)
        } else {
            CGWarpMouseCursorPosition(point ?? p)
        }
        CGDisplayShowCursor(CGMainDisplayID())
    }
}
