import Foundation

/// State changes only, never which keys were pressed: ~/Library/Logs/DeskBridge.log, restarted at each launch.
enum Log {
    private static let queue = DispatchQueue(label: "log")
    private static let file: FileHandle? = {
        let url = URL.libraryDirectory.appending(path: "Logs/DeskBridge.log")
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        return try? FileHandle(forWritingTo: url)
    }()

    static func write(_ text: String) {
        let time = Date()
        queue.async { file?.write(Data("\(time.formatted(.iso8601.time(includingFractionalSeconds: true))) \(text)\n".utf8)) }
    }
}
