// Interop check without touching real input: BridgeTestServer <port> <key>
// Sends one of every message to the first client that authenticates, then exits.
// With "pair" it instead lets a PC pair, agrees to any number, and exits.
// With "wake" it measures the time to the first reaction after 2 s of silence, with and without warming up.
// With a fourth argument "bench", sends a mouse move every 8 ms for 7 s instead (see Probe);
// a fifth argument picks the network service class, a sixth the fillers per second.
import BridgeCore
import Foundation
import Network

let args = CommandLine.arguments
guard args.count >= 3, let port = UInt16(args[1]), let key = PairingKey(args[2]) else {
    print("usage: BridgeTestServer <port> <key>"); exit(2)
}
let bench = args.count > 3 && args[3] == "bench"
var timer: DispatchSourceTimer?
let classes: [String: NWParameters.ServiceClass] = ["besteffort": .bestEffort, "voice": .interactiveVoice]
let server = BridgeServer(port: port, psk: key, serviceClass: classes[args.count > 4 ? args[4] : ""] ?? .interactiveVideo)
server.fillersPerSecond = args.count > 5 ? Int(args[5])! : 500
let sample = String(repeating: "한글 text\n", count: 15000)
server.receivedText = { print("TEXT back, same: \($0 == sample)") }
let left = DispatchSemaphore(value: 0)
server.received = { if case .leave = $0 { left.signal() }; print("RECEIVED \($0)") }
server.rejected = { print("REJECTED"); exit(3) }
server.stateChanged = { state in
    print("STATE \(state)")
    guard case .connected = state else { return }
    if bench {
        server.send(.activate)
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: DispatchQueue(label: "bench", qos: .userInteractive))
        var left = 875
        t.schedule(deadline: .now() + 0.5, repeating: .milliseconds(8), leeway: .nanoseconds(0))
        t.setEventHandler {
            server.send(.moveRelative(dx: 1, dy: 0))
            left -= 1
            if left == 0 { t.cancel(); server.send(.deactivate); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) } }
        }
        t.resume()
        timer = t
        return
    }
    if args.count > 3, args[3] == "wake" {
        Thread.detachNewThread {
            var ms: [Bool: [Double]] = [:]
            for i in 0..<20 {
                Thread.sleep(forTimeInterval: 1.8)
                if i % 2 == 1 { server.warm() }
                Thread.sleep(forTimeInterval: 0.2)
                let t = DispatchTime.now().uptimeNanoseconds
                server.send(.activate)
                guard left.wait(timeout: .now() + 3) == .success else { print("no answer"); continue }
                ms[i % 2 == 1, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
                server.send(.deactivate)
            }
            for (w, v) in ms { print(w ? "warmed:" : "cold:  ", v.sorted().map { String(Int($0)) }.joined(separator: " "), "ms") }
            exit(0)
        }
        return
    }
    let script: [Message] = [
        .config(side: .left, macShortcuts: true, shareClipboard: true), .activate, .moveRelative(dx: -5, dy: 300), .moveAbsolute(x: 65535, y: 1), .button(0, down: true),
        .button(0, down: false), .scroll(dx: -120, dy: 240), .key(usage: 0x04, down: true),
        .key(usage: 0x04, down: false), .key(usage: 0xE3, down: true), .deactivate,
    ]
    script.forEach(server.send)
    server.sendText(sample)
    DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
}
setvbuf(stdout, nil, _IOLBF, 0)
server.start()
if args.count > 3, args[3] == "pair" {
    server.openPairing { e in
        print("PAIR \(e)")
        if case .code = e { server.confirmPairing() } else { exit(e == .paired ? 0 : 4) }
    }
}
dispatchMain()
