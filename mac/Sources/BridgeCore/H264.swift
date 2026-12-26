import Foundation

/// Splits the PC's Annex B stream into what the Mac's decoder wants.
public enum H264 {
    /// The units between 00 00 01 start codes, without the zeros that lead up to the next one.
    public static func units(_ data: Data) -> [Data] {
        let b = [UInt8](data)
        var out: [Data] = [], start: Int?, i = 0
        func end(_ at: Int) {
            guard let s = start else { return }
            var e = at
            while e > s, b[e - 1] == 0 { e -= 1 }
            if e > s { out.append(Data(b[s..<e])) }
        }
        while i + 2 < b.count {
            if b[i + 2] > 1 { i += 3; continue }
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 { end(i); start = i + 3; i += 3 } else { i += 1 }
        }
        end(b.count)
        return out
    }

    /// `sps` and `pps` are set only where the stream repeats them; `body` holds the slices with 4-byte lengths.
    public static func split(_ data: Data) -> (sps: Data?, pps: Data?, body: Data) {
        var sps: Data?, pps: Data?, body = Data()
        for u in units(data) {
            switch u[u.startIndex] & 31 {
            case 7: sps = u
            case 8: pps = u
            case 9: break
            default:
                withUnsafeBytes(of: UInt32(u.count).bigEndian) { body.append(contentsOf: $0) }
                body.append(u)
            }
        }
        return (sps, pps, body)
    }
}

/// Where a point in the view lands on the whole Windows desktop (0-65535), for a picture fitted into the view.
public struct ViewMap {
    public let desktop: ClientInfo, shown: ClientInfo
    public init(desktop: ClientInfo, shown: ClientInfo) { self.desktop = desktop; self.shown = shown }

    /// `x` and `y` run from the view's top left. Points beside the picture go to its nearest edge.
    public func point(x: Double, y: Double, viewWidth: Double, viewHeight: Double) -> (x: UInt16, y: UInt16)? {
        guard viewWidth > 0, viewHeight > 0, shown.width > 1, shown.height > 1, desktop.width > 1, desktop.height > 1 else { return nil }
        let w = Double(shown.width), h = Double(shown.height), scale = min(viewWidth / w, viewHeight / h)
        let px = min(max((x - (viewWidth - w * scale) / 2) / scale, 0), w - 1)
        let py = min(max((y - (viewHeight - h * scale) / 2) / scale, 0), h - 1)
        func part(_ at: Double, _ from: Int32, _ size: Int32) -> UInt16 {
            UInt16(min(max((at - Double(from)) / Double(size - 1), 0), 1) * 65535)
        }
        return (part(px + Double(shown.left), desktop.left, desktop.width), part(py + Double(shown.top), desktop.top, desktop.height))
    }
}
