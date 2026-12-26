import Foundation
import Network

/// Waits for the Windows app and keeps at most one authenticated connection.
public final class BridgeServer {
    public static let defaultPort: UInt16 = 47800
    public enum State: Equatable { case stopped, waiting, connected(ClientInfo), failed(String) }

    private let queue = DispatchQueue(label: "bridge.server", qos: .userInteractive)
    private let port: UInt16
    private let serviceClass: NWParameters.ServiceClass
    private var psk: PairingKey
    private var listener: NWListener?
    private var active: Peer?
    private var pending: [Peer] = []
    /// While Windows is being controlled and the mouse moves, this many 1 KB fillers per second go along. A Wi-Fi
    /// adapter that sees little traffic dozes and gets moves in 100 ms clumps; about 4 Mbit/s keeps it awake.
    public var fillersPerSecond = 500
    private var fillerTimer: DispatchSourceTimer?
    private var lastMove = DispatchTime.now()
    /// Called on the server queue.
    public var stateChanged: (State) -> Void = { _ in }
    /// Called on the server queue for messages from the connected PC that the server does not handle itself.
    public var received: (Message) -> Void = { _ in }
    /// Called on the server queue when a peer fails to prove it has the key.
    public var rejected: () -> Void = {}

    public init(port: UInt16 = BridgeServer.defaultPort, psk: PairingKey,
                serviceClass: NWParameters.ServiceClass = .interactiveVideo) {
        self.port = port; self.psk = psk; self.serviceClass = serviceClass
    }

    public func start() { queue.async { self.listen() } }

    public func replaceKey(_ key: PairingKey) {
        queue.async {
            self.psk = key
            (self.pending + [self.active].compactMap { $0 }).forEach { $0.close() }
        }
    }

    public func send(_ m: Message) {
        queue.async {
            switch m {
            case .activate: self.startFiller()
            case .deactivate: self.fillerTimer?.cancel(); self.fillerTimer = nil
            case .moveRelative: self.lastMove = .now()
            default: break
            }
            self.active?.send(m)
        }
    }

    private func startFiller() {
        lastMove = .now()
        fillerTimer?.cancel()
        guard fillersPerSecond > 0 else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: 1 / Double(fillersPerSecond), leeway: .microseconds(200))
        t.setEventHandler { [weak self] in
            guard let self, DispatchTime.now().uptimeNanoseconds - self.lastMove.uptimeNanoseconds < 2_000_000_000 else { return }
            self.active?.sendFiller()
        }
        t.resume()
        fillerTimer = t
    }

    /// The local address the connected PC used, and the PC's own, as IPv4 bytes.
    public func addresses(_ done: @escaping (_ local: [UInt8], _ remote: [UInt8]) -> Void) {
        queue.async { if let a = self.active?.addresses { done(a.local, a.remote) } }
    }

    /// Waits until everything passed to `send` so far was handed to the connection.
    public func drain() { queue.sync {} }

    private func listen() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        params.serviceClass = serviceClass
        do {
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            l.newConnectionHandler = { [weak self] in self?.accept($0) }
            l.stateUpdateHandler = { [weak self] s in
                guard let self else { return }
                switch s {
                case .ready: if self.active == nil { self.stateChanged(.waiting) }
                case .failed(let e): self.retry(e.localizedDescription)
                default: break
                }
            }
            listener = l
            l.start(queue: queue)
        } catch { retry(error.localizedDescription) }
    }

    private func retry(_ why: String) {
        listener?.cancel(); listener = nil
        stateChanged(.failed(why))
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.listener == nil else { return }
            self.listen()
        }
    }

    private func accept(_ c: NWConnection) {
        guard pending.count < 4 else { c.cancel(); return }
        let peer = Peer(c, psk: psk, queue: queue)
        pending.append(peer)
        peer.authenticated = { [weak self, weak peer] info in
            guard let self, let peer else { return }
            self.pending.removeAll { $0 === peer }
            let old = self.active
            self.active = peer
            old?.close()
            self.stateChanged(.connected(info))
        }
        peer.message = { [weak self, weak peer] m in
            guard let self, self.active === peer else { return }
            self.received(m)
        }
        peer.badKey = { [weak self] in self?.rejected() }
        peer.closed = { [weak self, weak peer] in
            guard let self, let peer else { return }
            self.pending.removeAll { $0 === peer }
            if self.active === peer { self.active = nil; self.stateChanged(.waiting) }
        }
        peer.start()
    }
}

private final class Peer {
    private let conn: NWConnection, psk: PairingKey, queue: DispatchQueue
    private var channel: SecureChannel?
    private var isAuthenticated = false, isClosed = false, sending = false
    private var outbox: [Message] = []
    private var lastReceived = DispatchTime.now()
    private var timer: DispatchSourceTimer?
    private var pingToken: UInt32 = 0
    var authenticated: (ClientInfo) -> Void = { _ in }
    var badKey: () -> Void = {}
    var message: (Message) -> Void = { _ in }
    var closed: () -> Void = {}

    init(_ c: NWConnection, psk: PairingKey, queue: DispatchQueue) { conn = c; self.psk = psk; self.queue = queue }

    func start() {
        conn.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed, .cancelled: self?.close()
            default: break
            }
        }
        conn.start(queue: queue)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        read(Handshake.helloSize) { [weak self] hello in
            guard let self else { return }
            let hs = Handshake()
            do { self.channel = try hs.finish(peerHello: hello, psk: self.psk, isServer: true) }
            catch { self.close(); return }
            self.conn.send(content: hs.hello, completion: .contentProcessed { _ in })
            self.send(.ping(0))
            self.readFrame()
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        timer?.cancel()
        conn.cancel()
        closed()
    }

    var addresses: (local: [UInt8], remote: [UInt8])? {
        func bytes(_ e: NWEndpoint?) -> [UInt8]? {
            guard case .hostPort(let host, _)? = e else { return nil }
            switch host {
            case .ipv4(let a): return Array(a.rawValue)
            case .ipv6(let a): return a.asIPv4.map { Array($0.rawValue) }
            default: return nil
            }
        }
        guard let l = bytes(conn.currentPath?.localEndpoint), let r = bytes(conn.currentPath?.remoteEndpoint) else { return nil }
        return (l, r)
    }

    /// Skipped while a write is still in flight, so fillers never hold up real input.
    func sendFiller() { if !sending { send(.filler(1000)) } }

    func send(_ m: Message) {
        guard !isClosed, channel != nil else { return }
        // While a write is in flight, merge mouse moves so a slow network adds no queue of old positions.
        if case .moveRelative(let dx, let dy) = m, case .moveRelative(let px, let py)? = outbox.last {
            let x = Int(px) + Int(dx), y = Int(py) + Int(dy)
            if let sx = Int16(exactly: x), let sy = Int16(exactly: y) {
                outbox[outbox.count - 1] = .moveRelative(dx: sx, dy: sy)
                return
            }
        }
        outbox.append(m)
        flush()
    }

    private func flush() {
        guard !sending, !isClosed, !outbox.isEmpty else { return }
        var data = Data()
        do { for m in outbox { data += try channel!.seal(m.encode()) } } catch { close(); return }
        outbox.removeAll(keepingCapacity: true)
        sending = true
        conn.send(content: data, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.sending = false
            if err != nil { self.close() } else { self.flush() }
        })
    }

    private func tick() {
        if DispatchTime.now().uptimeNanoseconds - lastReceived.uptimeNanoseconds > 4_000_000_000 { close(); return }
        pingToken &+= 1
        send(.ping(pingToken))
    }

    private func readFrame() {
        read(2) { [weak self] h in
            guard let self else { return }
            let n = Int(h[h.startIndex]) | Int(h[h.startIndex + 1]) << 8
            guard n > 16, n <= 1024 else { self.close(); return }
            self.read(n) { [weak self] body in
                guard let self else { return }
                guard let plain = try? self.channel!.open(body) else {
                    if !self.isAuthenticated { self.badKey() }
                    self.close(); return
                }
                self.received(Message.decode(plain))
                if !self.isClosed { self.readFrame() }
            }
        }
    }

    private func received(_ m: Message?) {
        lastReceived = .now()
        switch m {
        case .clientInfo(let info): isAuthenticated = true; authenticated(info)
        case .ping(let t): send(.pong(t))
        case .pong, nil: break
        case let m?: message(m)
        }
    }

    private func read(_ n: Int, _ done: @escaping (Data) -> Void) {
        conn.receive(minimumIncompleteLength: n, maximumLength: n) { [weak self] data, _, _, err in
            guard let self, !self.isClosed else { return }
            guard err == nil, let data, data.count == n else { self.close(); return }
            done(data)
        }
    }
}
