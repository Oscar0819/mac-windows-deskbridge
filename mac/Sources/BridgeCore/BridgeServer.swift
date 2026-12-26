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
    /// The PC's second connection, which carries only its screen, so pictures never hold up input.
    private var screen: Peer?
    private var wantsScreen = false
    private var picture = Data()
    /// Called on the server queue.
    public var screenOpened: (ClientInfo) -> Void = { _ in }
    public var pictureReceived: (_ annexB: Data, _ isKey: Bool) -> Void = { _, _ in }
    public var screenClosed: () -> Void = {}
    /// While the mouse moves on Windows or is about to get there, this many 1 KB fillers per second go along. A Wi-Fi
    /// adapter that sees little traffic dozes and gets moves in 100 ms clumps; about 4 Mbit/s keeps it awake.
    public var fillersPerSecond = 500
    private var fillerTimer: DispatchSourceTimer?
    private var fillUntil = DispatchTime.now()
    /// Called on the server queue.
    public var stateChanged: (State) -> Void = { _ in }
    /// Called on the server queue for messages from the connected PC that the server does not handle itself.
    public var received: (Message) -> Void = { _ in }
    /// Called on the server queue with clipboard text from the connected PC.
    public var receivedText: (String) -> Void = { _ in }
    private var clip = TextClip.Receiver()
    /// Set while a new PC may ask for the pairing key.
    private var pairingEvent: ((PairingEvent) -> Void)?
    private var pairing: PairingSession?
    private var pairingRound = 0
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
            case .activate, .moveRelative, .moveAbsolute: self.fill(for: 2)
            // The cursor often comes straight back.
            case .deactivate: self.fillUntil = min(self.fillUntil, .now() + 1)
            default: break
            }
            self.active?.send(m)
        }
    }

    /// Asks the PC to show its screen, now and whenever it connects again.
    public func viewScreen(_ on: Bool) {
        queue.async {
            self.wantsScreen = on
            self.active?.send(.view(on))
            if !on { self.screen?.close() }
        }
    }

    /// Wakes the PC's Wi-Fi ahead of the first moves.
    public func warm() { queue.async { self.fill(for: 0.7) } }

    /// Sends clipboard text in the gaps between input messages.
    public func sendText(_ s: String) {
        guard let m = TextClip.messages(s) else { return }
        queue.async { self.active?.sendBulk(m) }
    }

    /// Lets one new PC pair within two minutes. Events arrive on the server queue; paired and failed end it.
    public func openPairing(_ event: @escaping (PairingEvent) -> Void) {
        queue.async {
            self.pairingEvent = nil
            self.pairing?.end(.failed)
            self.pairing = nil
            self.pairingEvent = event
            self.pairingRound += 1
            let round = self.pairingRound
            self.queue.asyncAfter(deadline: .now() + 120) { if self.pairingRound == round { self.finishPairing(.failed) } }
        }
    }

    /// The person saw the same number on both screens.
    public func confirmPairing() { queue.async { self.pairing?.agree() } }
    public func closePairing() { queue.async { self.finishPairing(.failed) } }

    private func finishPairing(_ e: PairingEvent) {
        guard let event = pairingEvent else { return }
        pairingEvent = nil
        pairing?.end(.failed)
        pairing = nil
        event(e)
    }

    private func pair(_ c: NWConnection) {
        guard pairingEvent != nil, pairing == nil else { c.cancel(); return }
        let s = PairingSession(c, psk: psk, queue: queue)
        pairing = s
        s.event = { [weak self, weak s] e in
            guard let self, let s, self.pairing === s else { return }
            switch e {
            case .code: self.pairingEvent?(e)
            // Before a number was shown nothing was risked, so keep waiting for the real PC.
            case .failed where !s.showedCode: self.pairing = nil
            default: self.pairing = nil; self.finishPairing(e)
            }
        }
        s.start()
    }

    private func fill(for seconds: Double) {
        guard fillersPerSecond > 0, active != nil else { return }
        fillUntil = max(fillUntil, .now() + seconds)
        guard fillerTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: 1 / Double(fillersPerSecond), leeway: .microseconds(200))
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if .now() < self.fillUntil, let peer = self.active { peer.sendFiller(); return }
            self.fillerTimer?.cancel()
            self.fillerTimer = nil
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
            self.clip = .init()
            self.stateChanged(.connected(info))
            if self.wantsScreen { peer.send(.view(true)) }
        }
        peer.becameScreen = { [weak self, weak peer] info in
            guard let self, let peer else { return }
            self.pending.removeAll { $0 === peer }
            guard self.wantsScreen, self.active != nil else { peer.close(); return }
            let old = self.screen
            self.screen = peer
            if old !== peer { old?.close() }
            self.picture = Data()
            self.screenOpened(info)
        }
        peer.message = { [weak self, weak peer] m in
            guard let self, let peer else { return }
            if self.screen === peer { self.takePicture(m, peer); return }
            guard self.active === peer else { return }
            switch m {
            case .clipBegin, .clipData: if let s = self.clip.take(m) { self.receivedText(s) }
            default: self.received(m)
            }
        }
        peer.wantsPairing = { [weak self] in self?.pair($0) }
        peer.badKey = { [weak self] in self?.rejected() }
        peer.closed = { [weak self, weak peer] in
            guard let self, let peer else { return }
            self.pending.removeAll { $0 === peer }
            if self.active === peer { self.active = nil; self.screen?.close(); self.stateChanged(.waiting) }
            if self.screen === peer { self.screen = nil; self.screenClosed() }
        }
        peer.start()
    }

    private func takePicture(_ m: Message, _ peer: Peer) {
        guard case .picture(let part, let last, let key) = m else { return }
        picture += part
        guard picture.count < 16 << 20 else { peer.close(); return }
        guard last else { return }
        peer.send(.gotPicture)
        let whole = picture
        picture = Data()
        pictureReceived(whole, key)
    }
}

private final class Peer {
    private let conn: NWConnection, psk: PairingKey, queue: DispatchQueue
    private var channel: SecureChannel?
    private var isScreen = false
    var becameScreen: (ClientInfo) -> Void = { _ in }
    private var isAuthenticated = false, isClosed = false, sending = false
    private var outbox: [Message] = [], bulk: ArraySlice<Message> = []
    private var lastReceived = DispatchTime.now()
    private var timer: DispatchSourceTimer?
    private var pingToken: UInt32 = 0
    var authenticated: (ClientInfo) -> Void = { _ in }
    var badKey: () -> Void = {}
    /// Takes over the connection when the peer asks to pair instead.
    var wantsPairing: (NWConnection) -> Void = { _ in }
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
        read(4) { [weak self] magic in
            guard let self else { return }
            guard magic == Pairing.magic else { self.readHello(magic); return }
            self.isClosed = true
            self.timer?.cancel()
            self.closed()
            self.wantsPairing(self.conn)
        }
    }

    private func readHello(_ magic: Data) {
        read(Handshake.helloSize - magic.count) { [weak self] rest in
            guard let self else { return }
            let hello = magic + rest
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
        if case .moveAbsolute = m, case .moveAbsolute? = outbox.last { outbox[outbox.count - 1] = m; return }
        outbox.append(m)
        flush()
    }

    /// Replaces a text that is still being sent; the receiver starts over at the new beginning.
    func sendBulk(_ m: [Message]) {
        guard !isClosed, channel != nil else { return }
        bulk = m[...]
        flush()
    }

    private func flush() {
        guard !sending, !isClosed, !outbox.isEmpty || !bulk.isEmpty else { return }
        var data = Data()
        do {
            for m in outbox { data += try channel!.seal(m.encode()) }
            for m in bulk.prefix(8) { data += try channel!.seal(m.encode()) }
        } catch { close(); return }
        bulk = bulk.dropFirst(8)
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
            guard n > 16, n <= (self.isScreen ? 65535 : 1024) else { self.close(); return }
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
        case .clientInfo(let info) where !isScreen: isAuthenticated = true; authenticated(info)
        case .screenInfo(let info) where isScreen || !isAuthenticated: isAuthenticated = true; isScreen = true; becameScreen(info)
        case .ping(let t): send(.pong(t))
        case .pong, nil: break
        case let m?: message(m)
        }
    }

    private func read(_ n: Int, _ done: @escaping (Data) -> Void) {
        conn.readExactly(n) { [weak self] data in
            guard let self, !self.isClosed else { return }
            if let data { done(data) } else { self.close() }
        }
    }
}
