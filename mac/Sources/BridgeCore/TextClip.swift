import Foundation

/// Clipboard text split into messages small enough to travel between mouse moves.
public enum TextClip {
    public static let maxBytes = 1 << 20
    static let chunk = 1000

    /// Nil when there is nothing to send or it is too long. Hangul is composed, because the Mac may hold it as loose jamo.
    public static func messages(_ text: String) -> [Message]? {
        let bytes = Data(text.precomposedStringWithCanonicalMapping.utf8)
        guard !bytes.isEmpty, bytes.count <= maxBytes else { return nil }
        return [.clipBegin(bytes: UInt32(bytes.count))] + stride(from: 0, to: bytes.count, by: chunk).map {
            .clipData(bytes.subdata(in: $0..<min($0 + chunk, bytes.count)))
        }
    }

    public struct Receiver {
        private var buffer = Data(), expected = 0
        public init() {}

        /// Returns the text once its last piece arrives. A new beginning drops an unfinished text.
        public mutating func take(_ m: Message) -> String? {
            switch m {
            case .clipBegin(let n):
                buffer = Data()
                expected = n <= UInt32(maxBytes) ? Int(n) : 0
            case .clipData(let d) where expected > 0:
                buffer += d
                guard buffer.count >= expected else { return nil }
                defer { buffer = Data(); expected = 0 }
                return buffer.count == expected ? String(data: buffer, encoding: .utf8) : nil
            default: break
            }
            return nil
        }
    }
}
