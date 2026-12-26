import CryptoKit
import Foundation
import Network

/// Hands the pairing key to a new PC after people compared a six-digit number on both screens.
///
/// The PC first commits to its nonce, so someone in the middle has to fix every value before learning the numbers
/// and can only hope that both screens happen to agree: one chance in a million per attempt.
public enum Pairing {
    public static let nonceSize = 16, keySize = 65
    static let magic = Data("DBP1".utf8)

    public static func commitment(clientKey: Data, clientNonce: Data) -> Data {
        Data(SHA256.hash(data: Data("DeskBridge pair commit".utf8) + clientKey + clientNonce))
    }

    public static func code(clientKey: Data, serverKey: Data, clientNonce: Data, serverNonce: Data) -> String {
        let h = SHA256.hash(data: Data("DeskBridge pair code".utf8) + clientKey + serverKey + clientNonce + serverNonce)
        let n = h.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000
        return String(format: "%06d", n)
    }

    public static func channel(_ mine: P256.KeyAgreement.PrivateKey, clientKey: Data, serverKey: Data,
                               clientNonce: Data, serverNonce: Data, isServer: Bool) throws -> SecureChannel {
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: isServer ? clientKey : serverKey)
        let okm = try mine.sharedSecretFromKeyAgreement(with: peer).hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data(), sharedInfo: Data("DeskBridge pair v1".utf8) + clientKey + serverKey + clientNonce + serverNonce,
            outputByteCount: 64).withUnsafeBytes { Data($0) }
        let c2s = SymmetricKey(data: okm.prefix(32)), s2c = SymmetricKey(data: okm.suffix(32))
        return isServer ? SecureChannel(send: s2c, receive: c2s) : SecureChannel(send: c2s, receive: s2c)
    }

    static func randomNonce() -> Data { SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) } }
}

public enum PairingEvent: Equatable {
    /// Show this number; the person confirms it with `confirmPairing`.
    case code(String)
    case paired
    /// Pairing is closed again: cancelled on the PC, out of time, or the connection broke.
    case failed
}

extension NWConnection {
    /// Nil when the connection ended or broke first.
    func readExactly(_ n: Int, _ done: @escaping (Data?) -> Void) {
        receive(minimumIncompleteLength: n, maximumLength: n) { data, _, _, err in
            done(err == nil && data?.count == n ? data : nil)
        }
    }
}

/// The Mac's side of one attempt, after the magic bytes. Runs on the server queue.
final class PairingSession {
    private let conn: NWConnection, queue: DispatchQueue, psk: PairingKey
    private let key = P256.KeyAgreement.PrivateKey()
    private var channel: SecureChannel?
    private var macAgreed = false, pcAgreed = false, sent = false, over = false
    private(set) var showedCode = false
    var event: (PairingEvent) -> Void = { _ in }

    init(_ c: NWConnection, psk: PairingKey, queue: DispatchQueue) { conn = c; self.psk = psk; self.queue = queue }

    func start() {
        conn.stateUpdateHandler = { [weak self] s in
            switch s {
            case .failed, .cancelled: self?.end(.failed)
            default: break
            }
        }
        // Nobody has to act before the number appears, so a silent peer may not hold the place for long.
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in if let self, !self.showedCode { self.end(.failed) } }
        read(32) { [self] commitment in
            let mine = key.publicKey.x963Representation, nonce = Pairing.randomNonce()
            conn.send(content: mine + nonce, completion: .contentProcessed { _ in })
            read(Pairing.keySize + Pairing.nonceSize) { [self] reveal in
                let theirs = Data(reveal.prefix(Pairing.keySize)), theirNonce = Data(reveal.suffix(Pairing.nonceSize))
                guard Pairing.commitment(clientKey: theirs, clientNonce: theirNonce) == commitment,
                      let ch = try? Pairing.channel(key, clientKey: theirs, serverKey: mine, clientNonce: theirNonce,
                                                    serverNonce: nonce, isServer: true)
                else { end(.failed); return }
                channel = ch
                showedCode = true
                event(.code(Pairing.code(clientKey: theirs, serverKey: mine, clientNonce: theirNonce, serverNonce: nonce)))
                readFrame()
            }
        }
    }

    func agree() { macAgreed = true; handOver() }

    func end(_ e: PairingEvent) {
        guard !over else { return }
        over = true
        conn.cancel()
        event(e)
    }

    private func handOver() {
        guard macAgreed, pcAgreed, !sent, !over else { return }
        sent = true
        guard let frame = try? channel?.seal(psk.bytes) else { end(.failed); return }
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    /// 1: the person agreed on the PC. 2: the PC has the key.
    private func readFrame() {
        read(2) { [self] h in
            let n = Int(h[h.startIndex]) | Int(h[h.startIndex + 1]) << 8
            guard n == 17 else { end(.failed); return }
            read(n) { [self] body in
                guard let plain = try? channel?.open(body) else { end(.failed); return }
                switch plain.first {
                case 1 where !pcAgreed: pcAgreed = true; handOver(); readFrame()
                case 2 where sent: end(.paired)
                default: end(.failed)
                }
            }
        }
    }

    private func read(_ n: Int, _ done: @escaping (Data) -> Void) {
        conn.readExactly(n) { [weak self] d in
            guard let self, !self.over else { return }
            if let d { done(d) } else { self.end(.failed) }
        }
    }
}
