import AppKit
import BridgeCore

/// First-run guide: permission, connecting the PC and preferences in one window.
/// Waits for a PC for as long as it is open, so the PC can be started at any time.
final class SetupWindow: NSObject, NSWindowDelegate {
    private let server: BridgeServer
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let permissionMark = NSImageView(), connectMark = NSImageView()
    private let allow = NSButton(title: "설정 열기…", target: nil, action: nil)
    private let connectText = NSTextField(wrappingLabelWithString: "")
    private let number = NSTextField(labelWithString: "")
    private let same = NSButton(title: "숫자가 같아요", target: nil, action: nil)
    private let differ = NSButton(title: "달라요", target: nil, action: nil)
    private let again = NSButton(title: "다시 기다리기", target: nil, action: nil)
    private let place = NSSegmentedControl(labels: ["맥의 왼쪽", "맥의 오른쪽"], trackingMode: .selectOne, target: nil, action: nil)
    private let login = NSButton(checkboxWithTitle: "로그인할 때 자동 실행", target: nil, action: nil)
    private let done = NSButton(title: "완료", target: nil, action: nil)
    private var connected = false, waiting = false, showedNumber = false
    /// Events of an earlier wait must not touch the current one.
    private var round = 0

    var askPermission: () -> Void = {}
    var sideChosen: (ScreenSide) -> Void = { _ in }
    /// The argument says whether to start at login.
    var finished: (Bool) -> Void = { _ in }

    init(server: BridgeServer) {
        self.server = server
        super.init()
        panel.title = "DeskBridge 시작하기"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        number.font = .monospacedDigitSystemFont(ofSize: 36, weight: .semibold)
        for (b, a) in [(allow, #selector(allowPressed)), (same, #selector(agree)), (differ, #selector(wait)),
                       (again, #selector(wait)), (done, #selector(finish))] {
            b.target = self; b.action = a; b.bezelStyle = .rounded
        }
        done.keyEquivalent = "\r"
        place.target = self; place.action = #selector(placeChosen)
        login.state = .on

        func text(_ s: String) -> NSTextField {
            let t = NSTextField(wrappingLabelWithString: s)
            t.preferredMaxLayoutWidth = 370
            return t
        }
        func step(_ mark: NSImageView, _ title: String, _ views: [NSView]) -> NSView {
            let head = NSTextField(labelWithString: title)
            head.font = .boldSystemFont(ofSize: 14)
            let body = NSStackView(views: [head] + views)
            body.orientation = .vertical; body.alignment = .leading; body.spacing = 8
            mark.symbolConfiguration = .init(pointSize: 18, weight: .regular)
            mark.widthAnchor.constraint(equalToConstant: 24).isActive = true
            let row = NSStackView(views: [mark, body])
            row.alignment = .top; row.spacing = 10
            return row
        }
        connectText.preferredMaxLayoutWidth = 370
        let gap = NSView()
        gap.setContentHuggingPriority(.init(1), for: .horizontal)
        let prefMark = NSImageView(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)!)
        let stack = NSStackView(views: [
            step(permissionMark, "맥 권한 허용", [text("맥의 키보드와 마우스를 윈도우로 보내려면 필요합니다. 목록에서 DeskBridge를 켜세요."), allow]),
            step(connectMark, "윈도우 PC 연결", [connectText, number, NSStackView(views: [differ, same]), again]),
            step(prefMark, "윈도우 화면 위치", [text("커서를 이쪽 화면 끝으로 밀면 윈도우로 넘어갑니다."), place, login]),
            NSStackView(views: [gap, done]),
        ])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 22
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        panel.contentView = stack
        stack.widthAnchor.constraint(equalToConstant: 460).isActive = true
        stack.arrangedSubviews.last!.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -24).isActive = true
    }

    func open(side: ScreenSide, quietly: Bool = false) {
        place.selectedSegment = side == .left ? 0 : side == .right ? 1 : -1
        if !connected, !waiting { wait() }
        fit()
        panel.center()
        if quietly { panel.orderFrontRegardless(); return }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    func update(permission: Bool, connected now: Bool) {
        mark(permissionMark, permission)
        allow.isHidden = permission
        if now != connected {
            connected = now
            if now { stopWaiting(); show("연결했습니다.") } else if panel.isVisible { wait() }
        }
        mark(connectMark, connected)
        done.isEnabled = permission && connected
        if panel.isVisible { fit() }
    }

    private func mark(_ v: NSImageView, _ ok: Bool) {
        v.image = NSImage(systemSymbolName: ok ? "checkmark.circle.fill" : "circle", accessibilityDescription: ok ? "완료" : "아직")
        v.contentTintColor = ok ? .systemGreen : .secondaryLabelColor
    }

    @objc private func wait() {
        round += 1
        let mine = round
        waiting = true; showedNumber = false
        show("윈도우 PC에서도 DeskBridge를 켜세요. 같은 공유기에 있으면 자동으로 찾습니다.")
        server.openPairing { e in DispatchQueue.main.async { if self.round == mine { self.handle(e) } } }
    }

    private func stopWaiting() {
        round += 1
        if waiting { waiting = false; server.closePairing() }
    }

    private func handle(_ e: PairingEvent) {
        switch e {
        case .code(let c):
            showedNumber = true
            show("윈도우 화면에도 같은 숫자가 보이나요?\n다르면 다른 기기가 끼어든 것입니다.", number: "\(c.prefix(3)) \(c.suffix(3))")
            NSApp.requestUserAttention(.informationalRequest)
        case .paired:
            waiting = false
            show("연결하는 중…")
        case .failed:
            waiting = false
            // Nobody came within the time limit: keep waiting. After a number was shown, let the person decide.
            if !showedNumber { wait() } else { show("연결하지 못했습니다. 윈도우에서 취소했거나 시간이 지났습니다.", retry: true) }
        }
    }

    private func show(_ s: String, number n: String? = nil, retry: Bool = false) {
        connectText.stringValue = s
        number.stringValue = n ?? ""
        for v in [number, same, differ] { v.isHidden = n == nil }
        same.isEnabled = true
        again.isHidden = !retry
        fit()
    }

    private func fit() { panel.setContentSize(panel.contentView!.fittingSize) }

    @objc private func allowPressed() { askPermission() }

    @objc private func agree() {
        same.isEnabled = false
        connectText.stringValue = "윈도우에서도 ‘숫자가 같아요’를 누르세요."
        server.confirmPairing()
    }

    @objc private func placeChosen() { sideChosen(place.selectedSegment == 0 ? .left : .right) }

    @objc private func finish() {
        panel.close()
        finished(login.state == .on)
    }

    func windowWillClose(_: Notification) { stopWaiting() }

    /// Test aid: answers the number like a person would.
    func rehearse() { if showedNumber, waiting, same.isEnabled { print("number \(number.stringValue)"); agree() } }

    /// Test aid: draws the window into a file without showing it.
    func savePicture(_ path: String, number n: String?) {
        panel.appearance = NSAppearance(named: .aqua)
        panel.contentView!.wantsLayer = true
        panel.contentView!.layer?.backgroundColor = NSColor(white: 0.93, alpha: 1).cgColor
        update(permission: n == nil, connected: false)
        show(n == nil ? "윈도우 PC에서도 DeskBridge를 켜세요. 같은 공유기에 있으면 자동으로 찾습니다." : "윈도우 화면에도 같은 숫자가 보이나요?\n다르면 다른 기기가 끼어든 것입니다.", number: n)
        place.selectedSegment = 1
        let v = panel.contentView!
        v.layoutSubtreeIfNeeded()
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
        v.cacheDisplay(in: v.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
