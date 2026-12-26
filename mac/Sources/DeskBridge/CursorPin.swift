import AppKit

/// Hides the Mac cursor while Windows is being controlled.
/// Mouse deltas keep arriving even when it reaches a screen edge, so it is never moved back: macOS adds the
/// distance of a warp to the next delta, which would show up as a jump on Windows.
final class CursorPin {
    private let lock = NSLock()
    private var saved: CGPoint?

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
        CGWarpMouseCursorPosition(point ?? p)
        CGAssociateMouseAndMouseCursorPosition(1)
        CGDisplayShowCursor(CGMainDisplayID())
    }
}
