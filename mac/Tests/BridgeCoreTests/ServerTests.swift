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
