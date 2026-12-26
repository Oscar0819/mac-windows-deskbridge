import CryptoKit
import Foundation
import Testing
@testable import BridgeCore

/// Blocking client over a plain socket, so the server is checked against something other than its own networking code.
private final class SocketClient {
    let fd: Int32
    init?(port: UInt16) {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = port.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if r != 0 { Darwin.close(fd); return nil }
    }
    deinit { Darwin.close(fd) }
    func write(_ d: Data) { _ = d.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, d.count, 0) } }
    func read(_ n: Int) -> Data? {
        var b = [UInt8](repeating: 0, count: n)
        return recv(fd, &b, n, MSG_WAITALL) == n ? Data(b) : nil
    }
    func handshake(_ key: PairingKey) throws -> SecureChannel? {
        let h = Handshake()
        write(h.hello)
        guard let s = read(Handshake.helloSize) else { return nil }
        return try h.finish(peerHello: s, psk: key, isServer: false)
    }
    func next(_ c: inout SecureChannel) throws -> Message? {
        guard let h = read(2), let b = read(Int(h[0]) | Int(h[1]) << 8) else { return nil }
        return Message.decode(try c.open(b))
    }
}

private func connectWhenReady(_ port: UInt16) async throws -> SocketClient {
    for _ in 0..<50 {
        if let c = SocketClient(port: port) { return c }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw BridgeError.badHello
}

@Test func serverDeliversInOrderAndRejectsWrongKey() async throws {
    let key = PairingKey.random(), port: UInt16 = 47911
    let server = BridgeServer(port: port, psk: key)
    let info = ClientInfo(left: 0, top: 0, width: 1920, height: 1080)
    let connected = DispatchSemaphore(value: 0), dropped = DispatchSemaphore(value: 0), rejected = DispatchSemaphore(value: 0)
    server.stateChanged = { if $0 == .connected(info) { connected.signal() } else if $0 == .waiting { dropped.signal() } }
    server.rejected = { rejected.signal() }
    server.start()

    let bad = try await connectWhenReady(port)
    var wrong = try #require(try bad.handshake(.random()))
    bad.write(try wrong.seal(Message.clientInfo(info).encode()))
    #expect(rejected.wait(timeout: .now() + 2) == .success)
    #expect(dropped.wait(timeout: .now() + 2) == .success)  // the initial "waiting"

    var good: SocketClient? = try await connectWhenReady(port)
    var ch = try #require(try good!.handshake(key))
    #expect(try good!.next(&ch) == .ping(0))
    good!.write(try ch.seal(Message.clientInfo(info).encode()))
    #expect(connected.wait(timeout: .now() + 2) == .success)

    server.send(.activate)
    for i in 0..<2000 {
        server.send(.moveRelative(dx: 1, dy: -1))
        if i % 500 == 499 { server.send(.key(usage: UInt16(i), down: true)) }
    }
    server.send(.deactivate)
    var x = 0, y = 0, keys: [Int] = [], xAtKey: [Int] = []
    loop: while let m = try good!.next(&ch) {
        switch m {
        case .moveRelative(let dx, let dy): x += Int(dx); y += Int(dy)
        case .key(let u, _): keys.append(Int(u)); xAtKey.append(x)
        case .deactivate: break loop
        default: break
        }
    }
    // Merged moves lose no distance and never cross a key press.
    #expect(x == 2000 && y == -2000)
    #expect(keys == [499, 999, 1499, 1999] && xAtKey == [500, 1000, 1500, 2000])

    good = nil
    #expect(dropped.wait(timeout: .now() + 2) == .success)
}

private struct PairClient {
    let key = P256.KeyAgreement.PrivateKey(), nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    var mine: Data { key.publicKey.x963Representation }

    /// Returns the number and channel, or nil when the server hangs up.
    func start(_ s: SocketClient, reveal: Data? = nil) throws -> (String, SecureChannel)? {
        s.write(Data("DBP1".utf8) + Pairing.commitment(clientKey: mine, clientNonce: nonce))
        guard let hello = s.read(81) else { return nil }
        let theirs = Data(hello.prefix(65)), theirNonce = Data(hello.suffix(16))
        s.write(mine + (reveal ?? nonce))
        return (Pairing.code(clientKey: mine, serverKey: theirs, clientNonce: nonce, serverNonce: theirNonce),
                try Pairing.channel(key, clientKey: mine, serverKey: theirs, clientNonce: nonce, serverNonce: theirNonce, isServer: false))
    }
}

@Test func pairingNeedsBothSidesAndAnOpenDoor() async throws {
    let key = PairingKey.random(), port: UInt16 = 47912
    let server = BridgeServer(port: port, psk: key)
    server.start()
    #expect(try PairClient().start(try await connectWhenReady(port)) == nil)  // not open

    let events = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var last: PairingEvent?
    let note: (PairingEvent) -> Void = { last = $0; events.signal() }
    server.openPairing(note)

    // A changed nonce breaks the promise made at the start; no number may appear.
    let cheat = try await connectWhenReady(port)
    _ = try PairClient().start(cheat, reveal: Data(count: 16))
    #expect(cheat.read(1) == nil && last == nil)

    var pc = try await connectWhenReady(port)
    var (code, ch) = try #require(try PairClient().start(pc))
    #expect(events.wait(timeout: .now() + 2) == .success && last == .code(code) && code.count == 6)
    // The Mac agreeing alone must not release the key.
    server.confirmPairing()
    try await Task.sleep(for: .milliseconds(150))
    var early = [UInt8](repeating: 0, count: 1)
    #expect(recv(pc.fd, &early, 1, MSG_DONTWAIT) == -1)
    pc.write(try ch.seal(Data([1])))
    let head = try #require(pc.read(2)), body = try #require(pc.read(Int(head[0])))
    #expect(try ch.open(body) == key.bytes)
    pc.write(try ch.seal(Data([2])))
    #expect(events.wait(timeout: .now() + 2) == .success && last == .paired)
    #expect(try PairClient().start(try await connectWhenReady(port)) == nil)  // closed again

    // Refused on the Mac: the PC gets nothing even though it agreed.
    server.openPairing(note)
    pc = try await connectWhenReady(port)
    (code, ch) = try #require(try PairClient().start(pc))
    #expect(events.wait(timeout: .now() + 2) == .success && last == .code(code))
    pc.write(try ch.seal(Data([1])))
    server.closePairing()
    #expect(pc.read(1) == nil && events.wait(timeout: .now() + 2) == .success && last == .failed)
}

@Test func screenComesOverItsOwnConnection() async throws {
    let key = PairingKey.random(), port: UInt16 = 47913
    let server = BridgeServer(port: port, psk: key)
    let info = ClientInfo(left: 0, top: 0, width: 1920, height: 1080)
    let connected = DispatchSemaphore(value: 0), opened = DispatchSemaphore(value: 0), got = DispatchSemaphore(value: 0), closed = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var picture = Data()
    server.stateChanged = { if $0 == .connected(info) { connected.signal() } }
    server.screenOpened = { if $0 == info { opened.signal() } }
    server.pictureReceived = { d, k in if k { picture = d; got.signal() } }
    server.screenClosed = { closed.signal() }
    server.start()

    let main = try await connectWhenReady(port)
    var ch = try #require(try main.handshake(key))
    main.write(try ch.seal(Message.clientInfo(info).encode()))
    #expect(connected.wait(timeout: .now() + 2) == .success)

    // Nobody asked to see it yet, so it is turned away.
    let early = try await connectWhenReady(port)
    var ech = try #require(try early.handshake(key))
    early.write(try ech.seal(Message.screenInfo(info).encode()))
    while try early.next(&ech) != nil {}
    #expect(opened.wait(timeout: .now()) == .timedOut)

    server.viewScreen(true)
    var asked = false
    while !asked, let m = try main.next(&ch) { asked = m == .view(true) }
    #expect(asked)
    let video = try await connectWhenReady(port)
    var vch = try #require(try video.handshake(key))
    video.write(try vch.seal(Message.screenInfo(info).encode()))
    #expect(opened.wait(timeout: .now() + 2) == .success)
    let part = Data((0..<60000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
    video.write(try vch.seal(Message.picture(part, isLast: false, isKey: true).encode()))
    video.write(try vch.seal(Message.picture(part, isLast: true, isKey: true).encode()))
    #expect(got.wait(timeout: .now() + 2) == .success && picture == part + part)
    var acked = false
    while !acked, let m = try video.next(&vch) { acked = m == .gotPicture }
    #expect(acked)
    // Input still flows on the first connection, and closing the view ends only the second.
    server.viewScreen(false)
    #expect(closed.wait(timeout: .now() + 2) == .success)
    server.send(.activate)
    var active = false
    while !active, let m = try main.next(&ch) { active = m == .activate }
    #expect(active)
}

@Test func splitsPicturesAndMapsPoints() {
    let s = Data([0, 0, 0, 1, 9, 16, 0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 0, 0, 3, 1, 7])
    let p = H264.split(s)
    #expect(p.sps == Data([0x67, 1, 2]) && p.pps == Data([0x68, 3]))
    #expect(p.body == Data([0, 0, 0, 6, 0x65, 0, 0, 3, 1, 7]))
    #expect(H264.split(Data([1, 2])).body.isEmpty)

    let one = ClientInfo(left: 0, top: 0, width: 1920, height: 1080)
    let m = ViewMap(desktop: one, shown: one)
    #expect(m.point(x: 0, y: 0, viewWidth: 960, viewHeight: 540)! == (0, 0))
    #expect(m.point(x: 2000, y: 2000, viewWidth: 960, viewHeight: 540)! == (65535, 65535))
    // Bars above and below in a square view.
    #expect(m.point(x: 500, y: 200, viewWidth: 1000, viewHeight: 1000)!.y == 0)
    #expect(abs(Int(m.point(x: 500, y: 500, viewWidth: 1000, viewHeight: 1000)!.y) - 32768) < 40)
    // The second display of a two-screen desktop.
    let two = ViewMap(desktop: .init(left: -1920, top: 0, width: 3840, height: 1080), shown: one)
    #expect(abs(Int(two.point(x: 0, y: 0, viewWidth: 1920, viewHeight: 1080)!.x) - 32768) < 40)
}
