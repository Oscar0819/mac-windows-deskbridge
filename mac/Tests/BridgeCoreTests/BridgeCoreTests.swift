import CoreGraphics
import Foundation
import Network
import Testing
@testable import BridgeCore

@Test func pairingKeyRoundTrip() {
    for _ in 0..<200 {
        let k = PairingKey.random()
        #expect(PairingKey(k.text) == k)
        #expect(PairingKey(k.text.lowercased().replacingOccurrences(of: "-", with: " ")) == k)
    }
    #expect(PairingKey("abc") == nil)
}

@Test func messagesRoundTrip() {
    let all: [Message] = [
        .clientInfo(.init(left: -1920, top: 0, width: 4480, height: 1440)), .ping(7), .pong(.max), .activate, .deactivate,
        .leave(y: 40000), .filler(1000), .prefer([192, 168, 0, 7]), .config(side: .left, macShortcuts: true, shareClipboard: true), .clipBegin(bytes: 70000), .clipData(Data([1, 2])), .displaced,
        .moveRelative(dx: -3, dy: 900), .moveAbsolute(x: 65535, y: 2), .button(4, down: true),
        .scroll(dx: -120, dy: 1), .key(usage: 0xE7, down: false),
    ]
    for m in all { #expect(Message.decode(m.encode()) == m) }
    #expect(Message.decode(Data([0x20, 1])) == nil)
    #expect(Message.decode(Data()) == nil)
}

@Test func channelRejectsWrongKeyTamperingAndReplay() throws {
    func pair(_ a: PairingKey, _ b: PairingKey) throws -> (SecureChannel, SecureChannel) {
        let c = Handshake(), s = Handshake()
        return (try c.finish(peerHello: s.hello, psk: a, isServer: false), try s.finish(peerHello: c.hello, psk: b, isServer: true))
    }
    let k = PairingKey.random()
    var (c, s) = try pair(k, k)
    let f = try c.seal(Data("hi".utf8)).dropFirst(2)
    #expect(try s.open(Data(f)) == Data("hi".utf8))
    #expect(throws: (any Error).self) { try s.open(Data(f)) }
    var g = Data(try c.seal(Data("x".utf8)).dropFirst(2)); g[0] ^= 1
    #expect(throws: (any Error).self) { try s.open(g) }
    var (c2, s2) = try pair(k, .random())
    let h = Data(try c2.seal(Data("x".utf8)).dropFirst(2))
    #expect(throws: (any Error).self) { try s2.open(h) }
}

@Test func keyMapHasNoDuplicateUsages() {
    #expect(Set(KeyMap.hid.values).count == KeyMap.hid.count)
}

final class RouterRig {
    let r = InputRouter()
    var sent: [Message] = [], connected = true
    init() { r.canActivate = { [unowned self] in connected }; r.send = { [unowned self] in sent.append($0) } }
    func key(_ c: UInt16, _ down: Bool, chord: Bool = false, rep: Bool = false) -> Bool {
        r.handle(.key(code: c, down: down, isRepeat: rep, chord: chord))
    }
    /// Returns whether the Mac was denied any modifier release.
    func pressToggle() -> [Bool] {
        [key(59, true), key(58, true), key(55, true), key(49, true, chord: true), key(49, false, chord: true),
         key(59, false), key(58, false), key(55, false)]
    }
}

@Test func hotkeyLeavesNoStuckModifiers() {
    let t = RouterRig()
    // Into Windows: the Mac sees modifiers go down and up, never Space.
    #expect(t.pressToggle() == [false, false, false, true, true, false, false, false])
    #expect(t.r.isRemote)
    #expect(t.sent == [.activate])
    t.sent = []
    // Back to the Mac: Windows gets the presses then Deactivate; the Mac sees nothing at all.
    #expect(t.pressToggle() == Array(repeating: true, count: 8))
    #expect(!t.r.isRemote)
    #expect(t.sent == [.key(usage: 0xE0, down: true), .key(usage: 0xE2, down: true), .key(usage: 0xE3, down: true), .deactivate])
}

@Test func remoteForwardsAndLocalPasses() {
    let t = RouterRig()
    #expect(!t.r.handle(.move(dx: 1, dy: 1)))
    #expect(!t.key(0, true)); #expect(!t.key(0, false))
    #expect(t.sent.isEmpty)
    t.r.setRemote(true); t.sent = []
    #expect(t.key(0, true)); #expect(t.key(0, true, rep: true)); #expect(t.key(0, false))
    #expect(t.r.handle(.button(0, down: true)))
    #expect(t.r.handle(.scroll(dx: 0, dy: 0.6))); #expect(t.r.handle(.scroll(dx: 0, dy: 0.6)))
    #expect(t.sent == [.key(usage: 4, down: true), .key(usage: 4, down: true), .key(usage: 4, down: false),
                       .button(0, down: true), .scroll(dx: 0, dy: 1)])
    t.r.setRemote(false)
    #expect(t.r.handle(.button(0, down: false)))  // its press never reached the Mac
    #expect(!t.r.handle(.button(0, down: true)))
}

@Test func escapeAndDisconnectedToggle() {
    let t = RouterRig()
    t.connected = false
    #expect(t.key(49, true, chord: true)); #expect(!t.r.isRemote)
    t.connected = true
    #expect(!t.key(53, true, chord: true))  // Esc chord belongs to the Mac while local
    _ = t.key(53, false)
    t.r.setRemote(true)
    t.connected = false  // leaving must work even without a connection
    #expect(t.key(53, true, chord: true)); #expect(!t.r.isRemote)
}

@Test func capsLockIsHangulOnWindowsOnly() {
    let t = RouterRig()
    #expect(!t.r.handle(.capsLock)); #expect(t.sent.isEmpty)
    t.r.setRemote(true); t.sent = []
    #expect(t.r.handle(.capsLock))
    #expect(t.sent == [.key(usage: 0x90, down: true), .key(usage: 0x90, down: false)])
}

@Test func edgeNeedsADeliberatePushAtTheOuterEdge() {
    let e = EdgeDetector(), main = CGRect(x: 0, y: 0, width: 1000, height: 800)
    e.update(side: .right, displays: [main])
    let edge = CGPoint(x: 999, y: 400)
    #expect(e.push(at: edge, dx: 30, time: 0) == nil)
    #expect(e.push(at: edge, dx: 30, time: 0.01)?.y == 0.5)
    // Slow taps, moving back, and moves away from the edge do not add up.
    #expect(e.push(at: edge, dx: 30, time: 1) == nil); #expect(e.push(at: edge, dx: 30, time: 2) == nil)
    #expect(e.push(at: edge, dx: -1, time: 2.01) == nil); #expect(e.push(at: edge, dx: 30, time: 2.2) == nil)
    #expect(e.push(at: CGPoint(x: 500, y: 400), dx: 500, time: 2.21) == nil)
    e.cursorJumped()
    #expect(e.push(at: edge, dx: 500, time: 2.4) == nil); #expect(e.push(at: edge, dx: 50, time: 2.6)?.y == 0.5)
    let back = e.returnPoint(0.25)!
    #expect(main.contains(back) && back.x > 990 && back.y == 200)
    #expect(e.entryX == 0)

    // With a second display to the right, only that one's edge counts.
    let second = CGRect(x: 1000, y: 0, width: 500, height: 400)
    e.update(displays: [main, second])
    #expect(e.push(at: CGPoint(x: 999, y: 100), dx: 100, time: 3) == nil)
    #expect(e.push(at: CGPoint(x: 999, y: 600), dx: 100, time: 4)?.y == 0.75)  // nothing beside it here
    #expect(e.push(at: CGPoint(x: 1499, y: 100), dx: 100, time: 5)?.y == 0.25)

    e.update(side: .left)
    #expect(e.push(at: CGPoint(x: 0, y: 80), dx: -50, time: 6)?.y == 0.1)
    #expect(e.entryX == 65535)
    e.update(side: ScreenSide.none)
    #expect(e.push(at: CGPoint(x: 0, y: 80), dx: -50, time: 7) == nil)
}

@Test func speedCarriesThroughTheEdge() {
    let e = EdgeDetector(), main = CGRect(x: 0, y: 0, width: 1000, height: 800)
    e.update(side: .right, displays: [main])
    var warned = 0
    e.approaching = { warned += 1 }
    func at(_ x: Double) -> CGPoint { CGPoint(x: x, y: 400) }
    // Arriving fast: 20 points at the edge are enough, and the 14 beyond it are not lost.
    #expect(e.push(at: at(954), dx: 20, time: 0) == nil); #expect(e.push(at: at(974), dx: 20, time: 0.008) == nil)
    #expect(e.push(at: at(994), dx: 20, time: 0.016) == nil)
    #expect(warned > 0)
    let out = e.push(at: at(999), dx: 20, time: 0.024)
    #expect(out?.carry == 14)
    // Creeping up to the edge: nothing until 40 points were pushed, and all of them are carried.
    e.cursorJumped()
    var n = 0, slow: (y: Double, carry: Double)?
    #expect(e.push(at: at(999), dx: 1, time: 2) == nil)
    while slow == nil, n < 100 { n += 1; slow = e.push(at: at(999), dx: 2, time: 2 + Double(n) * 0.008) }
    #expect(n >= 19 && n <= 20 && slow!.carry >= 18)
    #expect(e.returnPoint(0.5, carry: 100)!.x == 897 && e.returnPoint(0.5, carry: 1e6)!.x >= 500)
}

@Test func comesBackFromWindowsWithoutWaiting() {
    let t = RouterRig()
    var now = 0.0, back: [(Double, Double)] = []
    t.r.clock = { now }
    t.r.returning = { back.append(($0, $1)) }
    t.r.update(screen: ClientInfo(left: 0, top: 0, width: 1920, height: 1080)); t.r.update(side: .right)
    func enter() { t.r.setRemote(true, entry: (0, 32768)) }
    func move(_ dx: Double, _ dy: Double = 0) { now += 0.008; _ = t.r.handle(.move(dx: dx, dy: dy)) }
    enter()
    move(-100); #expect(t.r.isRemote)  // a stray move just after entering
    for _ in 0..<60 { move(10, 1) }
    for _ in 0..<29 { move(-20) }
    #expect(t.r.isRemote && back.isEmpty)   // 20 pixels left
    move(-50)
    #expect(!t.r.isRemote && back.count == 1 && back[0].1 == 30 && abs(back[0].0 - 0.555) < 0.01)

    // A quick flick in and out again is not held up.
    now = 5; enter(); for _ in 0..<8 { move(30) }; for _ in 0..<7 { move(-40) }
    #expect(!t.r.isRemote && now < 5.13)

    // Not while dragging, and not on a guess once something else moved the cursor.
    now = 10; enter(); now = 11
    _ = t.r.handle(.button(0, down: true)); move(-500); #expect(t.r.isRemote)
    _ = t.r.handle(.button(0, down: false)); t.r.lostCursor(); move(-500); #expect(t.r.isRemote)
    t.r.windowsPushedOut(0.25); #expect(!t.r.isRemote && back.last!.0 == 0.25)
    // A late report from the last visit must not end the new one; the hotkey gives no starting point to reckon from.
    now = 20; enter(); now = 20.1; t.r.windowsPushedOut(0.5); #expect(t.r.isRemote)
    t.r.setRemote(false); t.r.setRemote(true); now = 21; move(-5000); #expect(t.r.isRemote)
}

@Test func enteringThroughTheEdgePlacesTheCursor() {
    let t = RouterRig()
    t.r.setRemote(true, entry: (0, 1234))
    #expect(t.sent == [.activate, .moveAbsolute(x: 0, y: 1234)])
}

@Test func fractionsOfAMoveAddUp() {
    let t = RouterRig()
    t.r.setRemote(true); t.sent = []
    for _ in 0..<10 { _ = t.r.handle(.move(dx: 0.5, dy: -0.25)) }
    var x = 0, y = 0
    for case .moveRelative(let dx, let dy) in t.sent { x += Int(dx); y += Int(dy) }
    #expect(x == 5 && y == -2)
    t.r.setSpeed(2); t.sent = []
    _ = t.r.handle(.move(dx: 3, dy: 0))
    #expect(t.sent == [.moveRelative(dx: 6, dy: 0)] || t.sent == [.moveRelative(dx: 6, dy: -1)])
}

@Test func clipboardTextSurvivesSplitting() {
    var r = TextClip.Receiver()
    let text = String(repeating: "한글 🎹 text\n", count: 3000)
    let m = TextClip.messages(text)!
    #expect(m.dropLast().allSatisfy { r.take($0) == nil } && r.take(m.last!) == text)
    // An unfinished text is dropped when the next begins.
    for x in m.prefix(5) { _ = r.take(x) }
    let next = TextClip.messages("b")!
    #expect(r.take(next[0]) == nil && r.take(next[1]) == "b")
    #expect(r.take(.clipData(Data([65]))) == nil)
    _ = r.take(.clipBegin(bytes: .max)); #expect(r.take(.clipData(Data([65]))) == nil)
    _ = r.take(.clipBegin(bytes: 1)); #expect(r.take(.clipData(Data([0xFF]))) == nil)
    #expect(TextClip.messages("") == nil && TextClip.messages(String(repeating: "a", count: TextClip.maxBytes + 1)) == nil)
    let loose = "\u{1112}\u{1161}\u{11AB}"
    _ = r.take(TextClip.messages(loose)![0])
    #expect(r.take(TextClip.messages(loose)![1])?.unicodeScalars.count == 1)
}
