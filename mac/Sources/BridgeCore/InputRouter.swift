import Foundation

public enum InputEvent {
    /// `chord` is true when exactly Control+Option+Command are held.
    case key(code: UInt16, down: Bool, isRepeat: Bool, chord: Bool)
    case capsLock
    case button(UInt8, down: Bool)
    case move(dx: Double, dy: Double)
    /// Windows wheel units (120 per notch), Windows sign.
    case scroll(dx: Double, dy: Double)
}

/// Decides whether each input event stays on the Mac or goes to Windows. Thread-safe.
///
/// A key or button is released on the side where it was pressed, even if the mode changed in
/// between; otherwise the Mac would be left with a stuck Command key after the hotkey.
public final class InputRouter {
    public static let toggleKey: UInt16 = 49  // Space
    public static let escapeKey: UInt16 = 53  // Esc

    private enum Owner { case mac, windows, dropped }
    private let lock = NSRecursiveLock()
    private var remote = false
    private var keys: [UInt16: Owner] = [:]
    private var buttons: [UInt8: Owner] = [:]
    private var scrollX = 0.0, scrollY = 0.0
    private var moveX = 0.0, moveY = 0.0
    private var speed = 1.0
    public func setSpeed(_ s: Double) { lock.lock(); speed = s; lock.unlock() }

    private var screen: ClientInfo?, side = ScreenSide.none
    private var cursor: RemoteCursor?
    private var entered = 0.0
    /// Seconds from any fixed start; replaceable for tests.
    public var clock: () -> Double = { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// What the Windows desktop looks like and where it is, to know when its cursor is pushed out.
    public func update(screen: ClientInfo?) { lock.lock(); self.screen = screen; lock.unlock() }
    public func update(side: ScreenSide) { lock.lock(); self.side = side; cursor = nil; lock.unlock() }
    /// Windows' cursor is not where our moves put it; from here on Windows says when it is pushed out.
    public func lostCursor() { lock.lock(); cursor = nil; lock.unlock() }

    /// Called just before returning through the edge: how far down (0-1) and how many Mac points past it.
    public var returning: (_ y: Double, _ carry: Double) -> Void = { _, _ in }

    /// Windows reported the push. One left over from the previous visit is ignored.
    public func windowsPushedOut(_ y: Double) {
        lock.lock(); defer { lock.unlock() }
        guard remote, clock() - entered > 0.4 else { return }
        comeBack(y, 0)
    }

    private func comeBack(_ y: Double, _ carry: Double) {
        returning(y, carry)
        setRemote(false)
    }

    public var canActivate: () -> Bool = { false }
    public var send: (Message) -> Void = { _ in }
    /// Called synchronously, before the event that caused the change returns.
    public var modeChanged: (Bool) -> Void = { _ in }

    public init() {}

    public var isRemote: Bool { lock.lock(); defer { lock.unlock() }; return remote }

    /// `entry` places the Windows cursor on the edge it came through (0-65535 of the whole desktop).
    public func setRemote(_ on: Bool, entry: (x: UInt16, y: UInt16)? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard on != remote, !on || canActivate() else { return }
        remote = on
        scrollX = 0; scrollY = 0; moveX = 0; moveY = 0
        entered = clock()
        cursor = nil
        if on, let entry, let screen {
            cursor = RemoteCursor(screen: screen, side: side, entryY: Double(entry.y) / 65535, time: entered)
        }
        send(on ? .activate : .deactivate)
        if on, let entry { send(.moveAbsolute(x: entry.x, y: entry.y)) }
        if !on {
            // Deactivate releases everything on Windows; just hide the physical key-ups from the Mac.
            keys = keys.mapValues { $0 == .windows ? .dropped : $0 }
            buttons = buttons.mapValues { $0 == .windows ? .dropped : $0 }
        }
        modeChanged(on)
    }

    /// Returns true when the Mac must not see the event.
    public func handle(_ event: InputEvent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .key(let code, let down, let isRepeat, let chord):
            return key(code, down, isRepeat, chord)
        case .capsLock:
            guard remote else { return false }
            // Caps Lock switches Korean/English on a Mac, so it presses the Hangul key on Windows.
            send(.key(usage: 0x90, down: true)); send(.key(usage: 0x90, down: false))
            return true
        case .button(let b, let down):
            if down {
                buttons[b] = remote ? .windows : .mac
                if remote { send(.button(b, down: true)) }
                return remote
            }
            return release(buttons.removeValue(forKey: b)) { send(.button(b, down: false)) }
        case .move(let dx, let dy):
            guard remote else { return false }
            // macOS reports fractions of a point; dropping them makes slow movement crawl.
            moveX += dx * speed; moveY += dy * speed
            let x = Int16(clamping: Int(moveX)), y = Int16(clamping: Int(moveY))
            moveX = moveX.truncatingRemainder(dividingBy: 1)
            moveY = moveY.truncatingRemainder(dividingBy: 1)
            guard x != 0 || y != 0 else { return true }
            send(.moveRelative(dx: x, dy: y))
            if let out = cursor?.move(x, y, holding: buttons.values.contains(.windows), time: clock()) {
                comeBack(out.y, out.carry / speed)
            }
            return true
        case .scroll(let dx, let dy):
            guard remote else { return false }
            scrollX += dx; scrollY += dy
            let x = Int16(clamping: Int(scrollX)), y = Int16(clamping: Int(scrollY))
            scrollX = scrollX.truncatingRemainder(dividingBy: 1)
            scrollY = scrollY.truncatingRemainder(dividingBy: 1)
            if x != 0 || y != 0 { send(.scroll(dx: x, dy: y)) }
            return true
        }
    }

    private func key(_ code: UInt16, _ down: Bool, _ isRepeat: Bool, _ chord: Bool) -> Bool {
        guard down else {
            return release(keys.removeValue(forKey: code)) {
                if let u = KeyMap.hid[code] { send(.key(usage: u, down: false)) }
            }
        }
        if isRepeat, let owner = keys[code] {
            if owner == .windows, let u = KeyMap.hid[code] { send(.key(usage: u, down: true)) }
            return owner != .mac
        }
        if chord, code == Self.toggleKey {
            keys[code] = .dropped
            setRemote(!remote)
            return true
        }
        if chord, code == Self.escapeKey, remote {
            keys[code] = .dropped
            setRemote(false)
            return true
        }
        keys[code] = remote ? .windows : .mac
        if remote, let u = KeyMap.hid[code] { send(.key(usage: u, down: true)) }
        return remote
    }

    private func release(_ owner: Owner?, _ sendUp: () -> Void) -> Bool {
        switch owner {
        case .mac: return false
        case .windows: sendUp(); return true
        case .dropped: return true
        case nil: return false  // pressed before we started watching: the Mac saw the press
        }
    }
}
