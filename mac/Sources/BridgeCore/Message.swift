import Foundation

public struct ClientInfo: Equatable {
    public var left: Int32, top: Int32, width: Int32, height: Int32
    public init(left: Int32, top: Int32, width: Int32, height: Int32) {
        self.left = left; self.top = top; self.width = width; self.height = height
    }
}

/// Where the Windows screen sits relative to the Mac's.
public enum ScreenSide: UInt8 { case none = 0, left = 1, right = 2 }

public enum Message: Equatable {
    case clientInfo(ClientInfo)
    case ping(UInt32)
    case pong(UInt32)
    /// Meaningless bytes that keep a dozing Wi-Fi adapter awake.
    case filler(Int)
    case activate
    case deactivate
    /// The cursor was pushed out of Windows towards the Mac; y is 0-65535 down the screen.
    case leave(y: UInt16)
    case config(side: ScreenSide, macShortcuts: Bool, shareClipboard: Bool)
    /// Clipboard text follows: this many bytes of UTF-8 in clipData messages.
    case clipBegin(bytes: UInt32)
    case clipData(Data)
    /// Something other than our moves changed the Windows cursor position.
    case displaced
    /// A better IPv4 address of this Mac, such as its wired one, in network byte order.
    case prefer([UInt8])
    case moveRelative(dx: Int16, dy: Int16)
    case moveAbsolute(x: UInt16, y: UInt16)
    case button(UInt8, down: Bool)
    case scroll(dx: Int16, dy: Int16)
    case key(usage: UInt16, down: Bool)
    /// The Mac wants to see the Windows screen, or no longer does.
    case view(Bool)
    /// First message on the separate screen connection: the captured display within the Windows desktop.
    case screenInfo(ClientInfo)
    /// Part of one H.264 picture (Annex B).
    case picture(Data, isLast: Bool, isKey: Bool)
    /// The Mac has a whole picture; the PC keeps only a few on the way.
    case gotPicture

    public func encode() -> Data {
        var d = Data()
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        switch self {
        case .clientInfo(let i): put(UInt8(0x01)); put(i.left); put(i.top); put(i.width); put(i.height)
        case .ping(let t): put(UInt8(0x02)); put(t)
        case .pong(let t): put(UInt8(0x03)); put(t)
        case .filler(let n): put(UInt8(0x04)); d.append(Data(count: n))
        case .prefer(let ip): put(UInt8(0x14)); d.append(contentsOf: ip)
        case .activate: put(UInt8(0x10))
        case .deactivate: put(UInt8(0x11))
        case .leave(let y): put(UInt8(0x12)); put(y)
        case .config(let side, let keys, let clip):
            put(UInt8(0x13)); put(side.rawValue); put(UInt8(keys ? 1 : 0)); put(UInt8(clip ? 1 : 0))
        case .clipBegin(let n): put(UInt8(0x15)); put(n)
        case .displaced: put(UInt8(0x17))
        case .clipData(let bytes): put(UInt8(0x16)); d.append(bytes)
        case .moveRelative(let x, let y): put(UInt8(0x20)); put(x); put(y)
        case .moveAbsolute(let x, let y): put(UInt8(0x21)); put(x); put(y)
        case .button(let b, let down): put(UInt8(0x22)); put(b); put(UInt8(down ? 1 : 0))
        case .scroll(let x, let y): put(UInt8(0x23)); put(x); put(y)
        case .key(let u, let down): put(UInt8(0x30)); put(u); put(UInt8(down ? 1 : 0))
        case .view(let on): put(UInt8(0x18)); put(UInt8(on ? 1 : 0))
        case .screenInfo(let i): put(UInt8(0x40)); put(i.left); put(i.top); put(i.width); put(i.height)
        case .picture(let part, let last, let key): put(UInt8(0x41)); put(UInt8((last ? 1 : 0) | (key ? 2 : 0))); d.append(part)
        case .gotPicture: put(UInt8(0x42))
        }
        return d
    }

    /// Returns nil for unknown types and for malformed payloads.
    public static func decode(_ data: Data) -> Message? {
        let b = [UInt8](data)
        guard let type = b.first else { return nil }
        func get<T: FixedWidthInteger>(_ at: Int, _: T.Type) -> T {
            var v: T = 0
            withUnsafeMutableBytes(of: &v) { $0.copyBytes(from: b[at..<(at + MemoryLayout<T>.size)]) }
            return T(littleEndian: v)
        }
        switch (type, b.count) {
        case (0x01, 17):
            return .clientInfo(.init(left: get(1, Int32.self), top: get(5, Int32.self),
                                     width: get(9, Int32.self), height: get(13, Int32.self)))
        case (0x02, 5): return .ping(get(1, UInt32.self))
        case (0x03, 5): return .pong(get(1, UInt32.self))
        case (0x04, _): return .filler(b.count - 1)
        case (0x14, 5): return .prefer(Array(b[1...]))
        case (0x10, 1): return .activate
        case (0x11, 1): return .deactivate
        case (0x12, 3): return .leave(y: get(1, UInt16.self))
        case (0x13, 4): return ScreenSide(rawValue: b[1]).map { .config(side: $0, macShortcuts: b[2] != 0, shareClipboard: b[3] != 0) }
        case (0x15, 5): return .clipBegin(bytes: get(1, UInt32.self))
        case (0x17, 1): return .displaced
        case (0x16, 2...): return .clipData(Data(b[1...]))
        case (0x20, 5): return .moveRelative(dx: get(1, Int16.self), dy: get(3, Int16.self))
        case (0x21, 5): return .moveAbsolute(x: get(1, UInt16.self), y: get(3, UInt16.self))
        case (0x22, 3): return .button(b[1], down: b[2] != 0)
        case (0x23, 5): return .scroll(dx: get(1, Int16.self), dy: get(3, Int16.self))
        case (0x18, 2): return .view(b[1] != 0)
        case (0x40, 17):
            return .screenInfo(.init(left: get(1, Int32.self), top: get(5, Int32.self),
                                     width: get(9, Int32.self), height: get(13, Int32.self)))
        case (0x41, 3...): return .picture(Data(b[2...]), isLast: b[1] & 1 != 0, isKey: b[1] & 2 != 0)
        case (0x42, 1): return .gotPicture
        case (0x30, 4): return .key(usage: get(1, UInt16.self), down: b[3] != 0)
        default: return nil
        }
    }
}
