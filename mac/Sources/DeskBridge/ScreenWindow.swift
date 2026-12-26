import AVFoundation
import AppKit
import BridgeCore

/// Shows the Windows screen in a Mac window and controls Windows while that window is in front. Main thread only.
final class ScreenWindow: NSObject, NSWindowDelegate {
    private let server: BridgeServer, router: InputRouter
    private var window: NSWindow?
    private let view = ScreenView()
    private let decoder = PictureQueue()
    private var monitor: Any?
    private var controlling = false
    private var keys: Set<UInt16> = [], buttons: Set<UInt8> = []
    private var scrollX = 0.0, scrollY = 0.0, lastCaps = 0.0
    private var shown: ClientInfo?
    var desktop: ClientInfo? { didSet { if desktop == nil { stop(tell: false) } else { startIfFront() } } }
    /// Called when control moves into the window, to take the clipboard along.
    var entered: () -> Void = {}

    init(server: BridgeServer, router: InputRouter) {
        self.server = server; self.router = router
        super.init()
        view.owner = self
        view.attach(decoder.layer)
        server.screenOpened = { [weak self] info in
            Log.write("screen opened \(info.width)x\(info.height)")
            self?.decoder.reset()
            DispatchQueue.main.async { self?.opened(info) }
        }
        server.pictureReceived = { [weak self] data, key in self?.decoder.show(data, isKey: key) }
        server.screenClosed = { [weak self] in
            Log.write("screen closed")
            DispatchQueue.main.async { self?.view.message = "윈도우 화면을 기다리는 중…" }
        }
        decoder.broken = { [weak server] in server?.viewScreen(false); server?.viewScreen(true) }
    }

    /// Test aid: describes the picture now on display in numbers.
    func check() -> String { decoder.check() }
    func close() { window?.close() }

    /// `quietly` leaves the front app alone, so nothing typed on the Mac goes to Windows.
    func open(quietly: Bool = false) {
        if let window { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "윈도우 화면"
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary]
        w.contentView = view
        w.contentMinSize = NSSize(width: 480, height: 270)
        w.delegate = self
        w.center()
        w.setFrameAutosaveName("ScreenWindow")
        window = w
        view.message = "윈도우 화면을 기다리는 중…"
        // A Dock icon and Command-Tab entry while the window exists.
        NSApp.setActivationPolicy(.regular)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] e in
            self?.key(e) == true ? nil : e
        }
        server.viewScreen(true)
        if quietly { w.orderFrontRegardless(); return }
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(view)
    }

    private func opened(_ info: ClientInfo) {
        shown = info
        view.message = nil
        window?.contentAspectRatio = NSSize(width: Int(info.width), height: Int(info.height))
    }

    func windowDidBecomeKey(_: Notification) { startIfFront() }
    func windowDidResignKey(_: Notification) { stop(tell: true) }
    func windowWillClose(_: Notification) {
        stop(tell: true)
        server.viewScreen(false)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        window = nil
        NSApp.setActivationPolicy(.accessory)
    }

    /// The cursor went to Windows itself or came back from it.
    func modeChanged(remote: Bool) {
        if remote { release(); controlling = false } else { startIfFront() }
    }

    private func startIfFront() {
        guard !controlling, desktop != nil, let window, window.isKeyWindow, !router.isRemote else { return }
        controlling = true
        server.send(.activate)
        entered()
    }

    private func stop(tell: Bool) {
        guard controlling else { return }
        release()
        controlling = false
        // While the cursor itself is on Windows, that side is in charge.
        if tell, !router.isRemote { server.send(.deactivate) }
    }

    private func release() {
        keys.forEach { server.send(.key(usage: $0, down: false)) }
        buttons.forEach { server.send(.button($0, down: false)) }
        keys = []; buttons = []
    }

    private func key(_ e: NSEvent) -> Bool {
        guard controlling, window?.isKeyWindow == true else { return false }
        if e.type == .flagsChanged {
            if e.keyCode == 57 {
                // Caps Lock switches Korean/English, as it does outside the window. One press may report twice.
                if e.timestamp - lastCaps > 0.3 { tap(0x90) }
                lastCaps = e.timestamp
                return true
            }
            guard let mod = KeyMap.modifiers[e.keyCode] else { return false }
            press(mod.usage, UInt64(e.modifierFlags.rawValue) & mod.flag != 0)
            return true
        }
        // Control-Command-F stays the Mac's way in and out of full screen.
        let held = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if e.type == .keyDown, e.keyCode == 3, held == [.command, .control] { window?.toggleFullScreen(nil); return true }
        if let u = KeyMap.hid[e.keyCode] { press(u, e.type == .keyDown) }
        return true
    }

    private func tap(_ u: UInt16) { server.send(.key(usage: u, down: true)); server.send(.key(usage: u, down: false)) }

    private func press(_ u: UInt16, _ down: Bool) {
        if down { keys.insert(u) } else if keys.remove(u) == nil { return }
        server.send(.key(usage: u, down: down))
    }

    fileprivate func move(_ e: NSEvent) {
        guard controlling, let desktop, let shown else { return }
        let p = view.convert(e.locationInWindow, from: nil), size = view.bounds.size
        guard let at = ViewMap(desktop: desktop, shown: shown).point(x: p.x, y: size.height - p.y, viewWidth: size.width, viewHeight: size.height)
        else { return }
        server.send(.moveAbsolute(x: at.x, y: at.y))
    }

    fileprivate func button(_ b: Int, _ down: Bool, _ e: NSEvent) {
        guard controlling, let b = UInt8(exactly: b), b <= 4 else { return }
        move(e)
        if down { buttons.insert(b) } else if buttons.remove(b) == nil { return }
        server.send(.button(b, down: down))
    }

    fileprivate func scroll(_ e: NSEvent) {
        guard controlling else { return }
        let unit = e.hasPreciseScrollingDeltas ? 2.0 : 120.0
        scrollX -= e.scrollingDeltaX * unit; scrollY += e.scrollingDeltaY * unit
        let x = Int16(clamping: Int(scrollX)), y = Int16(clamping: Int(scrollY))
        scrollX = scrollX.truncatingRemainder(dividingBy: 1); scrollY = scrollY.truncatingRemainder(dividingBy: 1)
        if x != 0 || y != 0 { server.send(.scroll(dx: x, dy: y)) }
    }
}

final class ScreenView: NSView {
    fileprivate weak var owner: ScreenWindow?
    private let label = NSTextField(labelWithString: "")
    var message: String? { didSet { label.stringValue = message ?? ""; label.isHidden = message == nil } }

    fileprivate func attach(_ layer: CALayer) {
        wantsLayer = true
        self.layer?.backgroundColor = .black
        layer.frame = bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        self.layer?.addSublayer(layer)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor)])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override var acceptsFirstResponder: Bool { true }
    override func mouseMoved(with e: NSEvent) { owner?.move(e) }
    override func mouseDragged(with e: NSEvent) { owner?.move(e) }
    override func rightMouseDragged(with e: NSEvent) { owner?.move(e) }
    override func otherMouseDragged(with e: NSEvent) { owner?.move(e) }
    override func mouseDown(with e: NSEvent) { owner?.button(0, true, e) }
    override func mouseUp(with e: NSEvent) { owner?.button(0, false, e) }
    override func rightMouseDown(with e: NSEvent) { owner?.button(1, true, e) }
    override func rightMouseUp(with e: NSEvent) { owner?.button(1, false, e) }
    override func otherMouseDown(with e: NSEvent) { owner?.button(e.buttonNumber, true, e) }
    override func otherMouseUp(with e: NSEvent) { owner?.button(e.buttonNumber, false, e) }
    override func scrollWheel(with e: NSEvent) { owner?.scroll(e) }
}

/// Decodes and shows each picture as soon as it arrives. Called on the server queue.
final class PictureQueue {
    let layer = AVSampleBufferDisplayLayer()
    /// The decoder cannot go on; the stream has to start over.
    var broken: () -> Void = {}
    private var format: CMVideoFormatDescription?, sps = Data(), pps = Data()
    private var count = 0, bytes = 0, since = 0.0, last = 0.0, longest = 0.0, shown = 0

    init() { layer.videoGravity = .resizeAspect; layer.preventsDisplaySleepDuringVideoPlayback = false }

    func reset() { format = nil; sps = Data(); pps = Data(); shown = 0; layer.sampleBufferRenderer.flush() }

    func show(_ data: Data, isKey: Bool) {
        note(data.count)
        let p = H264.split(data)
        if let s = p.sps, let q = p.pps, s != sps || q != pps { sps = s; pps = q; format = Self.describe(s, q) }
        guard let format, !p.body.isEmpty else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            Log.write("decoder failed: \(renderer.error?.localizedDescription ?? "needs flush")")
            reset()
            broken()
            return
        }
        guard let sample = Self.sample(p.body, format) else { return }
        renderer.enqueue(sample)
        shown += 1
        if shown == 1 { Log.write("first picture handed to the display, key \(isKey)") }
    }

    func check() -> String {
        guard #available(macOS 14.4, *), let p = layer.sampleBufferRenderer.displayedPixelBuffer() else { return "no picture on display" }
        // The display's buffers may be in a private compressed layout, so let Core Image read them.
        let full = CIImage(cvPixelBuffer: p), w = 240, h = 135
        let small = full.transformed(by: .init(scaleX: CGFloat(w) / full.extent.width, y: CGFloat(h) / full.extent.height))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        CIContext().render(small, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var levels = [Int](repeating: 0, count: 256), colored = 0
        for k in stride(from: 0, to: px.count, by: 4) {
            levels[Int(px[k + 1])] += 1
            if Int(px[k...(k + 2)].max()!) - Int(px[k...(k + 2)].min()!) > 40 { colored += 1 }
        }
        // Average colour of 6 by 4 fields, top row first: enough to see that the right picture arrives, not what it shows.
        var grid = ""
        for gy in 0..<4 { for gx in 0..<6 {
            var sum = [0, 0, 0], n = 0
            for y in (gy * h / 4)..<((gy + 1) * h / 4) { for x in (gx * w / 6)..<((gx + 1) * w / 6) {
                for c in 0..<3 { sum[c] += Int(px[(y * w + x) * 4 + 2 - c]) }
                n += 1
            } }
            grid += sum.map { String(format: "%02x", $0 / n) }.joined() + (gx == 5 ? " | " : " ")
        } }
        return grid + "\(Int(full.extent.width))x\(Int(full.extent.height)), \(levels.filter { $0 > 0 }.count) brightness levels, most common \(levels.max()! * 100 / (w * h))%, colored \(colored * 100 / (w * h))%"
    }

    private static func describe(_ sps: Data, _ pps: Data) -> CMVideoFormatDescription? {
        var out: CMVideoFormatDescription?
        let a = [UInt8](sps), b = [UInt8](pps)
        a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in
            let sets = [a.baseAddress!, b.baseAddress!], sizes = [a.count, b.count]
            let r = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: sets,
                                                                        parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &out)
            if r != 0 { Log.write("bad picture format \(r)") }
        } }
        return out
    }

    private static func sample(_ body: Data, _ format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: body.count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: body.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == 0,
              let block, body.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: body.count) }) == 0
        else { return nil }
        var sample: CMSampleBuffer?, size = body.count
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == 0,
              let sample, let all = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else { return nil }
        let first = unsafeBitCast(CFArrayGetValueAtIndex(all, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }

    /// Every ten seconds: numbers only, never what is in the picture.
    private func note(_ size: Int) {
        let now = CACurrentMediaTime()
        if since == 0 || now - last > 3 { since = now; count = 0; bytes = 0; longest = 0 } else { longest = max(longest, now - last) }
        last = now
        count += 1; bytes += size
        guard now - since >= 10 else { return }
        Log.write(String(format: "screen: %.0f pictures/s, %.1f Mbit/s, longest gap %.0f ms", Double(count) / (now - since), Double(bytes) * 8e-6 / (now - since), longest * 1000))
        since = now; count = 0; bytes = 0; longest = 0
    }
}
