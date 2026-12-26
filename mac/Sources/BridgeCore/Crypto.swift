import CryptoKit
import Foundation

public struct PairingKey: Equatable {
    public let bytes: Data
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    public static func random() -> PairingKey {
        PairingKey(bytes: SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) })
    }

    private init(bytes: Data) { self.bytes = bytes }

    /// Accepts the displayed form; ignores case, dashes and spaces, and reads O as 0, I/L as 1.
    public init?(_ text: String) {
        var out = Data(), acc: UInt32 = 0, bits = 0, count = 0
        for ch in text.uppercased() where ch != "-" && !ch.isWhitespace {
            let c: Character = ch == "O" ? "0" : (ch == "I" || ch == "L") ? "1" : ch
            guard let v = Self.alphabet.firstIndex(of: c) else { return nil }
            count += 1
            acc = (acc << 5 | UInt32(v)) & 0xFFF
            bits += 5
            if bits >= 8 { bits -= 8; out.append(UInt8(acc >> UInt32(bits) & 0xFF)) }
        }
        guard count == 26, out.count == 16, acc & 0x3 == 0 else { return nil }
        bytes = out
    }

    public var text: String {
        var chars: [Character] = [], acc: UInt32 = 0, bits = 0
        for b in bytes {
            acc = (acc << 8 | UInt32(b)) & 0xFFFF
            bits += 8
            while bits >= 5 { bits -= 5; chars.append(Self.alphabet[Int(acc >> UInt32(bits) & 31)]) }
        }
        if bits > 0 { chars.append(Self.alphabet[Int(acc << UInt32(5 - bits) & 31)]) }
        return stride(from: 0, to: chars.count, by: 5)
            .map { String(chars[$0..<min($0 + 5, chars.count)]) }.joined(separator: "-")
    }
}

public enum BridgeError: Error { case badHello, badFrame }

/// Encrypts one direction and decrypts the other. Not thread-safe.
public struct SecureChannel {
    private let sendKey: SymmetricKey, receiveKey: SymmetricKey
    private var sendCount: UInt64 = 0, receiveCount: UInt64 = 0

    private static func nonce(_ n: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: n.littleEndian) { Data($0) })
    }

    init(send: SymmetricKey, receive: SymmetricKey) { sendKey = send; receiveKey = receive }

    public mutating func seal(_ plain: Data) throws -> Data {
        let box = try AES.GCM.seal(plain, using: sendKey, nonce: Self.nonce(sendCount))
        sendCount += 1
        let body = box.ciphertext + box.tag
        return withUnsafeBytes(of: UInt16(body.count).littleEndian) { Data($0) } + body
    }

    public mutating func open(_ body: Data) throws -> Data {
        guard body.count >= 16 else { throw BridgeError.badFrame }
        let box = try AES.GCM.SealedBox(nonce: Self.nonce(receiveCount),
                                        ciphertext: body.dropLast(16), tag: body.suffix(16))
        let plain = try AES.GCM.open(box, using: receiveKey)
        receiveCount += 1
        return plain
    }
}

public struct Handshake {
    public static let helloSize = 69
    private static let magic = Data("DBR1".utf8)
    private let key = P256.KeyAgreement.PrivateKey()
    public init() {}

    public var hello: Data { Self.magic + key.publicKey.x963Representation }

    public func finish(peerHello: Data, psk: PairingKey, isServer: Bool) throws -> SecureChannel {
        guard peerHello.count == Self.helloSize, peerHello.prefix(4) == Self.magic else { throw BridgeError.badHello }
        let mine = key.publicKey.x963Representation, theirs = Data(peerHello.dropFirst(4))
        let secret = try key.sharedSecretFromKeyAgreement(with: .init(x963Representation: theirs))
        let info = Data("DeskBridge v1".utf8) + (isServer ? theirs + mine : mine + theirs)
        let okm = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: psk.bytes, sharedInfo: info, outputByteCount: 64)
            .withUnsafeBytes { Data($0) }
        let c2s = SymmetricKey(data: okm.prefix(32)), s2c = SymmetricKey(data: okm.suffix(32))
        return isServer ? SecureChannel(send: s2c, receive: c2s) : SecureChannel(send: c2s, receive: s2c)
    }
}
