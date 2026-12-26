import AppKit
import BridgeCore

/// Feeds system input to the router from its own thread, so a busy UI never delays input.
final class EventTap {
    private let router: InputRouter, cursor: CursorPin, edge: EdgeDetector
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private let beatLock = NSLock()
    private var lastBeat = DispatchTime.now().uptimeNanoseconds
    private var lastCaps: UInt64 = 0
    private var watchdog: DispatchSourceTimer?

    init(router: InputRouter, cursor: CursorPin, edge: EdgeDetector) {
        self.router = router; self.cursor = cursor; self.edge = edge
    }

    var isRunning: Bool { tap != nil }

    func start() -> Bool {
        guard tap == nil else { return true }
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged,
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        let callback: CGEventTapCallBack = { _, type, event, me in
            let tap = Unmanaged<EventTap>.fromOpaque(me!).takeUnretainedValue()
            return tap.handle(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        let me = Unmanaged.passUnretained(self).toOpaque()
        func make(_ at: CGEventTapLocation) -> CFMachPort? {
            CGEvent.tapCreate(tap: at, place: .headInsertEventTap, options: .defaultTap,
                              eventsOfInterest: mask, callback: callback, userInfo: me)
        }
        guard let port = make(.cghidEventTap) ?? make(.cgSessionEventTap) else { return false }
        tap = port
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(runLoop, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
            ready.signal()
            CFRunLoopRun()
        }
        thread.qualityOfService = .userInteractive
        thread.name = "event tap"
        thread.start()
        ready.wait()
        startWatchdog()
        return true
    }

    func stop() {
        router.setRemote(false)
        watchdog?.cancel(); watchdog = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let runLoop { CFRunLoopStop(runLoop) }
        tap = nil; runLoop = nil
    }

    /// If the tap thread hangs while the Mac's input is redirected, quit: macOS then restores input and cursor.
    private func startWatchdog() {
        beat()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "watchdog", qos: .userInteractive))
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in
            guard let self, let loop = self.runLoop else { return }
            self.beatLock.lock()
            let age = DispatchTime.now().uptimeNanoseconds - self.lastBeat
            self.beatLock.unlock()
            if age > 3_000_000_000 {
                CGAssociateMouseAndMouseCursorPosition(1)
                CGDisplayShowCursor(CGMainDisplayID())
                _exit(70)
            }
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) { [weak self] in self?.beat() }
            CFRunLoopWakeUp(loop)
        }
        t.resume()
        watchdog = t
    }

    private var wasRemote = false, backAt = 0.0, lastAt = 0.0, longest = 0.0, count = 0
    /// Logs whether the mouse kept reporting evenly in the first 0.3 s after coming back.
    private func noteReturn() {
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9, remote = router.isRemote
        defer { wasRemote = remote; lastAt = now }
        if wasRemote, !remote { backAt = lastAt; longest = 0; count = 0 }
        guard backAt > 0 else { return }
        longest = max(longest, now - lastAt); count += 1
        if remote || now - backAt > 0.3 {
            Log.write("after coming back: \(count) moves, longest gap \(Int(longest * 1000)) ms")
            backAt = 0
        }
    }

    private var edgeEvents = 0, edgeDelta = 0.0, edgeLogged = 0.0
    /// Once a second while the cursor rests against the edge: what the system reports there.
    private func noteEdge(_ e: CGEvent) {
        guard edge.isAtEdge(e.location) else { return }
        edgeEvents += 1
        edgeDelta += Double(e.getIntegerValueField(.mouseEventDeltaX))
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        guard now - edgeLogged > 1 else { return }
        Log.write("at edge \(e.location): \(edgeEvents) moves, total dx \(edgeDelta)")
        edgeLogged = now; edgeEvents = 0; edgeDelta = 0
    }

    private func beat() {
        beatLock.lock(); lastBeat = DispatchTime.now().uptimeNanoseconds; beatLock.unlock()
    }

    private func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            router.setRemote(false)
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        case .keyDown, .keyUp:
            let held = e.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
            return router.handle(.key(code: UInt16(e.getIntegerValueField(.keyboardEventKeycode)),
                                      down: type == .keyDown,
                                      isRepeat: e.getIntegerValueField(.keyboardEventAutorepeat) != 0,
                                      chord: held == [.maskControl, .maskAlternate, .maskCommand]))
        case .flagsChanged:
            let code = UInt16(e.getIntegerValueField(.keyboardEventKeycode))
            if code == 57 {
                // One press can report twice (down and up); count it once.
                let now = DispatchTime.now().uptimeNanoseconds, again = now - lastCaps < 300_000_000
                lastCaps = now
                return again && router.isRemote ? true : router.handle(.capsLock)
            }
            guard let mod = KeyMap.modifiers[code] else { return false }  // Fn stays on the Mac
            return router.handle(.key(code: code, down: e.flags.rawValue & mod.flag != 0, isRepeat: false, chord: false))
        case .leftMouseDown, .leftMouseUp: return router.handle(.button(0, down: type == .leftMouseDown))
        case .rightMouseDown, .rightMouseUp: return router.handle(.button(1, down: type == .rightMouseDown))
        case .otherMouseDown, .otherMouseUp:
            let n = e.getIntegerValueField(.mouseEventButtonNumber)
            guard (2...4).contains(n) else { return router.isRemote }
            return router.handle(.button(UInt8(n), down: type == .otherMouseDown))
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if type == .mouseMoved, !router.isRemote { noteEdge(e) }
            noteReturn()
            // Only plain moves: a drag must not leave the screen it started on.
            if type == .mouseMoved, !router.isRemote, let out = edge.push(
                at: e.location, dx: e.getDoubleValueField(.mouseEventDeltaX),
                time: Double(DispatchTime.now().uptimeNanoseconds) / 1e9) {
                router.setRemote(true, entry: (edge.entryX, UInt16(out.y * 65535)))
                // Go on from the edge by what the hand already moved past it.
                if router.isRemote { _ = router.handle(.move(dx: edge.entryX == 0 ? out.carry : -out.carry, dy: 0)) }
                Log.write("edge push at \(e.location), carried \(Int(out.carry)), switched \(router.isRemote)")
                return router.isRemote
            }
            return router.handle(.move(dx: e.getDoubleValueField(.mouseEventDeltaX),
                                       dy: e.getDoubleValueField(.mouseEventDeltaY)))
        case .scrollWheel:
            // macOS: positive y is up, positive x is left. Windows: positive y is up, positive x is right.
            let x, y: Double
            if e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
                x = Double(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)) * 2
                y = Double(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)) * 2
            } else {
                x = Double(e.getIntegerValueField(.scrollWheelEventDeltaAxis2)) * 120
                y = Double(e.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * 120
            }
            return router.handle(.scroll(dx: -x, dy: y))
        default: return false
        }
    }
}
