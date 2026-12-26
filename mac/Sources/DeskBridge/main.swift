import AppKit
import BridgeCore
import Carbon.HIToolbox
import CoreWLAN
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let router = InputRouter()
    private let cursor = CursorPin()
    private let edge = EdgeDetector()
    private lazy var tap = EventTap(router: router, cursor: cursor, edge: edge)
    /// Set just before returning through the screen edge; used once.
    private var returnPoint: CGPoint?
    private var server: BridgeServer!
    private var key: PairingKey!
    private var item: NSStatusItem!
    private var state = BridgeServer.State.stopped
    private var notice: String?
    private let clipboard = SharedClipboard()
    private lazy var screen = ScreenWindow(server: server, router: router)
    private lazy var pairing = PairingWindow(server: server)
    private lazy var setup = SetupWindow(server: server)
    /// Read from the tap thread.
    private let connectedLock = NSLock()
    private var connected = false

    func applicationDidFinishLaunching(_: Notification) {
        guard inGoodPlace() else { NSApp.terminate(nil); return }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        // Without a key this Mac never ran DeskBridge. Stays pending until the guide is finished.
        if !KeyStore.exists { UserDefaults.standard.set(true, forKey: "setupPending") }
        do { key = try KeyStore.load() } catch {
            let a = NSAlert(error: error)
            a.runModal()
            NSApp.terminate(nil)
            return
        }
        server = BridgeServer(psk: key)
        let server = server!
        router.send = { server.send($0) }
        router.canActivate = { [unowned self] in
            connectedLock.lock(); defer { connectedLock.unlock() }
            // With secure input on, keys would skip us and land in the Mac's password field.
            let secure = IsSecureEventInputEnabled()
            if !connected || secure { Log.write("cannot switch: connected \(connected), secure input \(secure)") }
            return connected && !secure
        }
        router.modeChanged = { [unowned self] remote in
            Log.write(remote ? "-> Windows" : "-> Mac")
            if remote { cursor.engage() } else { cursor.release(to: returnPoint) }
            returnPoint = nil
            if !remote { edge.cursorJumped() }
            DispatchQueue.main.async {
                if remote, self.sharesClipboard, let text = self.clipboard.takeNew() {
                    Log.write("sending clipboard text")
                    server.sendText(text)
                }
                self.screen.modeChanged(remote: remote)
                self.refresh()
            }
        }
        server.receivedText = { [unowned self] text in
            Log.write("received clipboard text")
            DispatchQueue.main.async { if self.sharesClipboard { self.clipboard.put(text) } }
        }
        server.stateChanged = { [unowned self] s in
            var isConnected = false
            if case .connected(let info) = s { isConnected = true; router.update(screen: info) }
            connectedLock.lock(); connected = isConnected; connectedLock.unlock()
            router.setRemote(false)
            Log.write("connection: \(s)")
            if isConnected { sendConfig(); offerWiredAddress() }
            DispatchQueue.main.async {
                self.state = s
                if isConnected { self.notice = nil }
                if case .connected(let info) = s { self.screen.desktop = info } else { self.screen.desktop = nil }
                self.refresh()
            }
        }
        server.received = { [unowned self] m in
            switch m {
            case .leave(let y): router.windowsPushedOut(Double(y) / 65535)
            case .displaced: Log.write("Windows cursor moved by something else"); router.lostCursor()
            default: break
            }
        }
        router.returning = { [unowned self] y, carry in
            Log.write("back through the edge, carried \(Int(carry))")
            returnPoint = edge.returnPoint(y, carry: carry)
        }
        edge.approaching = { server.warm() }
        UserDefaults.standard.register(defaults: ["side": Int(ScreenSide.right.rawValue), "macShortcuts": true, "shareClipboard": true, "speed": 1.0])
        router.setSpeed(UserDefaults.standard.double(forKey: "speed"))
        edge.update(side: side)
        router.update(side: side)
        updateDisplays()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [unowned self] _ in updateDisplays() }
        server.rejected = { [unowned self] in
            DispatchQueue.main.async { self.notice = "연결 키가 다른 접속을 거절했습니다"; self.refresh() }
        }
        screen.entered = { [unowned self] in
            if sharesClipboard, let text = clipboard.takeNew() { Log.write("sending clipboard text"); server.sendText(text) }
        }
        server.start()

        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                  NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(forName: n, object: nil, queue: nil) { [unowned self] _ in router.setRemote(false) }
        }

        setup.askPermission = { [unowned self] in askPermission(); openAccessibility() }
        setup.sideChosen = { [unowned self] in setSide($0) }
        setup.finished = { [unowned self] login in
            UserDefaults.standard.set(false, forKey: "setupPending")
            if login, SMAppService.mainApp.status != .enabled { toggleLogin() }
        }
        if setupPending { openSetup() } else { askPermission() }
        checkPermission()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [unowned self] _ in checkPermission() }
        refresh()
        if CommandLine.arguments.contains("--view") { DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            // Test aid: shows the window for 25 seconds without taking the front.
            self.screen.open(quietly: true)
            for s in stride(from: 4.0, to: 25, by: 2) { DispatchQueue.main.asyncAfter(deadline: .now() + s) { Log.write("view check: \(self.screen.check())") } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) { self.screen.close() }
        } }
        if CommandLine.arguments.contains("--drive") { DispatchQueue.global().asyncAfter(deadline: .now() + 8) { self.drive() } }
    }

    /// Test aid (open DeskBridge.app --args --drive): pushes the cursor through the edge and back, as a hand would.
    private func drive() {
        guard let start = CGEvent(source: nil)?.location, let edgePoint = edge.returnPoint(0.5) else { return }
        let sign: Int64 = side == .left ? -1 : 1
        func move(_ p: CGPoint, _ dx: Int64, _ count: Int) {
            for _ in 0..<count {
                let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
                e?.setIntegerValueField(.mouseEventDeltaX, value: dx)
                e?.post(tap: .cghidEventTap)
                usleep(8000)
            }
        }
        Log.write("drive: pushing out")
        move(CGPoint(x: edgePoint.x + Double(sign) * 2, y: edgePoint.y), 5 * sign, 15)
        usleep(1_000_000)
        Log.write("drive: remote \(router.isRemote), pushing back")
        move(edgePoint, -5 * sign, 60)
        usleep(1_000_000)
        Log.write("drive: remote \(router.isRemote), cursor \(CGEvent(source: nil)?.location ?? .zero)")
        router.setRemote(false)
        CGWarpMouseCursorPosition(start)
    }

    func applicationWillTerminate(_: Notification) {
        tap.stop()
        server?.drain()
        cursor.release()
    }

    private var setupPending: Bool { UserDefaults.standard.bool(forKey: "setupPending") }

    @objc private func openSetup() { updateSetup(); setup.open(side: side) }

    private func updateSetup() {
        var isConnected = false
        if case .connected = state { isConnected = true }
        setup.update(permission: tap.isRunning, connected: isConnected)
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if setupPending { openSetup() }
        return false
    }

    /// Asking also puts DeskBridge in the list of System Settings.
    private func askPermission() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// Permission and login item belong to the app's location, so it must not run from the disk image or Downloads.
    private func inGoodPlace() -> Bool {
        let path = Bundle.main.bundlePath
        guard ["/AppTranslocation/", "/Volumes/", "/Downloads/"].contains(where: path.contains) else { return true }
        let a = NSAlert()
        a.messageText = "DeskBridge를 응용 프로그램 폴더로 옮겨 주세요"
        a.informativeText = "DeskBridge를 응용 프로그램 폴더로 끌어 놓은 다음, 그 폴더에서 다시 여세요."
        a.addButton(withTitle: "응용 프로그램 폴더 열기")
        a.addButton(withTitle: "닫기")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications")) }
        return false
    }

    private func checkPermission() {
        let trusted = AXIsProcessTrusted(), was = tap.isRunning
        if trusted, !was { _ = tap.start() }
        // A tap left running after permission is withdrawn can freeze the Mac's input.
        if !trusted, was { tap.stop() }
        if router.isRemote, IsSecureEventInputEnabled() {
            router.setRemote(false)
            notice = "맥의 암호 입력 보호가 켜져 맥으로 돌아왔습니다"
        }
        if was != tap.isRunning { Log.write("permission \(trusted), tap \(tap.isRunning)"); refresh() }
    }

    private var side: ScreenSide { ScreenSide(rawValue: UInt8(clamping: UserDefaults.standard.integer(forKey: "side"))) ?? .none }

    private var sharesClipboard: Bool { UserDefaults.standard.bool(forKey: "shareClipboard") }

    private func sendConfig() {
        Log.write("config: side \(side), shortcuts \(UserDefaults.standard.bool(forKey: "macShortcuts"))")
        server.send(.config(side: side, macShortcuts: UserDefaults.standard.bool(forKey: "macShortcuts"),
                            shareClipboard: sharesClipboard))
    }

    /// If this Mac has a wired address on the PC's network and the PC came in over Wi-Fi, point it to the wired one.
    private func offerWiredAddress() {
        server.addresses { [unowned self] local, remote in
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0 else { return }
            defer { freeifaddrs(list) }
            func ip(_ sa: UnsafeMutablePointer<sockaddr>) -> [UInt8] {
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr.s_addr) { Array($0) } }
            }
            let wifi = Set((CWWiFiClient.shared().interfaceNames() ?? []))
            var wired: [UInt8]?
            var p = list
            while let i = p?.pointee {
                p = i.ifa_next
                let name = String(cString: i.ifa_name)
                guard name.hasPrefix("en"), let a = i.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), let m = i.ifa_netmask else { continue }
                let mine = ip(a), mask = ip(m)
                if wifi.contains(name) { continue }
                if mine == local { return }  // already wired
                if zip(zip(mine, remote), mask).allSatisfy({ $0.0 & $1 == $0.1 & $1 }) { wired = mine }
            }
            guard let wired else { return }
            Log.write("offering the wired address")
            server.send(.prefer(wired))
        }
    }

    @objc private func chooseSpeed(_ sender: NSMenuItem) {
        let speed = Double(sender.tag) / 100
        UserDefaults.standard.set(speed, forKey: "speed")
        router.setSpeed(speed)
    }

    private func updateDisplays() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &n)
        let bounds = ids.prefix(Int(n)).map(CGDisplayBounds)
        Log.write("displays: \(bounds)")
        edge.update(displays: bounds)
    }

    @objc private func chooseSide(_ sender: NSMenuItem) {
        setSide(ScreenSide(rawValue: UInt8(clamping: sender.tag)) ?? .none)
    }

    private func setSide(_ s: ScreenSide) {
        UserDefaults.standard.set(Int(s.rawValue), forKey: "side")
        edge.update(side: side)
        router.update(side: side)
        sendConfig()
    }

    @objc private func toggleShortcuts() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "macShortcuts"), forKey: "macShortcuts")
        sendConfig()
    }

    @objc private func toggleClipboard() {
        UserDefaults.standard.set(!sharesClipboard, forKey: "shareClipboard")
        sendConfig()
    }

    @objc private func allowClipboard() { clipboard.askPermission() }

    @objc private func toggleLogin() {
        let me = SMAppService.mainApp
        do {
            switch me.status {
            case .enabled: try me.unregister()
            case .requiresApproval: SMAppService.openSystemSettingsLoginItems()
            default: try me.register()
            }
        } catch { NSApp.activate(ignoringOtherApps: true); NSAlert(error: error).runModal() }
    }

    @objc private func pairNew() { pairing.open() }

    private var statusText: String {
        if !tap.isRunning { return "손쉬운 사용 권한이 필요합니다" }
        switch state {
        case .stopped: return "시작하는 중"
        case .waiting: return "윈도우 PC를 기다리는 중"
        case .failed(let e): return "연결 대기 실패: \(e)"
        case .connected(let i):
            return router.isRemote ? "윈도우를 조작하는 중" : "윈도우 PC 연결됨 (\(i.width)×\(i.height))"
        }
    }

    private func refresh() {
        updateSetup()
        let remote = router.isRemote
        var symbol = "display.trianglebadge.exclamationmark"
        if tap.isRunning, case .connected = state { symbol = remote ? "display.2" : "display" }
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DeskBridge: \(statusText)")
        item.button?.imagePosition = .imageLeading
        item.button?.title = remote ? "윈도우" : ""
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func add(_ title: String, _ action: Selector? = nil) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = action == nil ? nil : self
            menu.addItem(i)
        }
        add(statusText)
        if let notice { add(notice) }
        if IsSecureEventInputEnabled() { add("암호 입력 보호가 켜져 있어 지금은 전환할 수 없습니다") }
        if !tap.isRunning { add("손쉬운 사용 설정 열기…", #selector(openAccessibility)) }
        menu.addItem(.separator())
        if case .connected = state, tap.isRunning { add("윈도우로 전환 (⌃⌥⌘Space)", #selector(switchToWindows)) }
        add("맥으로 바로 돌아오기: ⌃⌥⌘Esc")
        if case .connected = state { add("윈도우 화면 보기", #selector(openScreen)) }
        menu.addItem(.separator())
        let place = NSMenuItem(title: "윈도우 화면 위치", action: nil, keyEquivalent: "")
        let places = NSMenu()
        for (title, s) in [("맥의 오른쪽", ScreenSide.right), ("맥의 왼쪽", .left), ("화면 끝으로 전환 안 함", .none)] {
            let i = NSMenuItem(title: title, action: #selector(chooseSide(_:)), keyEquivalent: "")
            i.target = self; i.tag = Int(s.rawValue); i.state = s == side ? .on : .off
            places.addItem(i)
        }
        place.submenu = places
        menu.addItem(place)
        let speeds = NSMenuItem(title: "윈도우 마우스 속도", action: nil, keyEquivalent: "")
        speeds.submenu = NSMenu()
        for (title, percent) in [("느리게", 75), ("보통", 100), ("빠르게", 135), ("더 빠르게", 175)] {
            let i = NSMenuItem(title: title, action: #selector(chooseSpeed(_:)), keyEquivalent: "")
            i.target = self; i.tag = percent
            i.state = Int((UserDefaults.standard.double(forKey: "speed") * 100).rounded()) == percent ? .on : .off
            speeds.submenu?.addItem(i)
        }
        menu.addItem(speeds)
        add("윈도우에서 맥 단축키 사용", #selector(toggleShortcuts))
        menu.items.last?.state = UserDefaults.standard.bool(forKey: "macShortcuts") ? .on : .off
        add("복사·붙여넣기 공유 (텍스트)", #selector(toggleClipboard))
        menu.items.last?.state = sharesClipboard ? .on : .off
        if sharesClipboard, !clipboard.mayRead { add("맥에서 복사한 글을 보내려면 붙여넣기를 ‘허용’으로 바꾸세요…", #selector(allowClipboard)) }
        add("로그인할 때 자동 실행", #selector(toggleLogin))
        menu.items.last?.state = switch SMAppService.mainApp.status { case .enabled: .on; case .requiresApproval: .mixed; default: .off }
        menu.addItem(.separator())
        add("처음 설정 안내…", #selector(openSetup))
        add("새 윈도우 PC 연결…", #selector(pairNew))
        add("윈도우 연결 정보…", #selector(showPairing))
        add("새 연결 키 만들기…", #selector(renewKey))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "DeskBridge 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc private func openScreen() { screen.open() }

    @objc private func switchToWindows() { router.setRemote(true) }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func showPairing() {
        let a = NSAlert()
        a.messageText = "윈도우 앱에 입력하세요"
        a.informativeText = "맥 주소\n\(addresses().joined(separator: "\n"))\n\n연결 키\n\(key.text)\n\n"
            + "이 키를 아는 사람은 이 맥에 연결할 수 있으니 메신저로 보내지 말고 직접 입력하세요."
        a.addButton(withTitle: "확인")
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    @objc private func renewKey() {
        let a = NSAlert()
        a.messageText = "새 연결 키를 만들까요?"
        a.informativeText = "지금 연결이 끊기고, 윈도우 앱에 새 키를 입력해야 합니다."
        a.addButton(withTitle: "새로 만들기")
        a.addButton(withTitle: "취소")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        do {
            key = try KeyStore.renew()
            server.replaceKey(key)
            showPairing()
        } catch { NSAlert(error: error).runModal() }
    }

    /// IPv4 only: Windows may ask the ISP's DNS for a .local name and get someone else's address.
    private func addresses() -> [String] {
        var out: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return out }
        defer { freeifaddrs(list) }
        var p = list
        while let i = p?.pointee {
            p = i.ifa_next
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  String(cString: i.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                out.append(String(cString: host))
            }
        }
        return out
    }
}

// "DeskBridge --login-item on|off" sets the start at login without opening the app, for setup scripts.
if let i = CommandLine.arguments.firstIndex(of: "--login-item"), i + 1 < CommandLine.arguments.count {
    let me = SMAppService.mainApp
    do { if CommandLine.arguments[i + 1] == "on" { try me.register() } else { try me.unregister() } } catch { print(error.localizedDescription) }
    print(["not registered", "enabled", "needs approval in System Settings", "not found"][min(me.status.rawValue, 3)])
    exit(me.status == .enabled ? 0 : 1)
}

let app = NSApplication.shared
if let i = CommandLine.arguments.firstIndex(of: "--setup-pictures"), i + 1 < CommandLine.arguments.count {  // test aid
    let w = SetupWindow(server: BridgeServer(psk: .random()))
    w.savePicture(CommandLine.arguments[i + 1] + "/setup1.png", number: nil)
    w.savePicture(CommandLine.arguments[i + 1] + "/setup2.png", number: "123 456")
    exit(0)
}
let delegate = AppDelegate()
app.delegate = delegate
if let i = CommandLine.arguments.firstIndex(of: "--rehearse"), i + 1 < CommandLine.arguments.count {
    // Test aid: the first run on another port with a throwaway key; changes no settings and takes no input.
    app.delegate = nil
    let server = BridgeServer(port: UInt16(CommandLine.arguments[i + 1])!, psk: .random())
    let w = SetupWindow(server: server)
    server.stateChanged = { s in DispatchQueue.main.async {
        print("state \(s)")
        if case .connected = s { w.update(permission: true, connected: true); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { exit(0) } }
    } }
    server.start()
    w.update(permission: true, connected: false)
    w.open(side: .right, quietly: true)
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in w.rehearse() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 45) { print("nobody came"); exit(1) }
}
app.setActivationPolicy(.accessory)
app.run()
