import BridgeCore
import Foundation

/// The pairing key, in a file only this user can read.
enum KeyStore {
    private static let url = URL.applicationSupportDirectory.appending(path: "DeskBridge/pairing-key")

    static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    static func load() throws -> PairingKey {
        if let s = try? String(contentsOf: url, encoding: .utf8), let k = PairingKey(s) { return k }
        return try renew()
    }

    static func renew() throws -> PairingKey {
        let key = PairingKey.random(), fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try? fm.removeItem(at: url)
        guard fm.createFile(atPath: url.path, contents: Data(key.text.utf8), attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        return key
    }
}
