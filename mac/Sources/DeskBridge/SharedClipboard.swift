import AppKit
import BridgeCore

/// The Mac's clipboard as text. Main thread only. Contents are never logged.
final class SharedClipboard {
    private let board = NSPasteboard.general
    /// What was there before DeskBridge started stays on this Mac.
    private var seen = NSPasteboard.general.changeCount
    /// Password managers mark secrets with these.
    private static let secret = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "com.agilebits.onepassword"]
        .map { NSPasteboard.PasteboardType($0) }

    /// Unless the person chose "always allow", macOS asks on every read, and the question would
    /// appear on the Mac just after the cursor left for Windows. So nothing is read until then.
    var mayRead: Bool {
        if #available(macOS 15.4, *) { return board.accessBehavior == .alwaysAllow }
        return true
    }

    /// Text copied since the last call, if any.
    func takeNew() -> String? {
        guard mayRead, board.changeCount != seen else { return nil }
        seen = board.changeCount
        guard board.availableType(from: Self.secret) == nil else { return nil }
        return board.string(forType: .string)
    }

    func put(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
        seen = board.changeCount
    }

    /// One read makes macOS ask, which also adds DeskBridge to the list in System Settings.
    func askPermission() {
        _ = board.string(forType: .string)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard")!)
    }
}
