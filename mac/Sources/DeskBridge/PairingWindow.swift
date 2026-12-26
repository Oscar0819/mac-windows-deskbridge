import AppKit
import BridgeCore

/// Walks through connecting a new PC: wait for it, compare the number, done.
final class PairingWindow: NSObject, NSWindowDelegate {
    private let server: BridgeServer
    private let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 210),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
    private let text = NSTextField(wrappingLabelWithString: "")
    private let number = NSTextField(labelWithString: "")
    private let same = NSButton(title: "숫자가 같아요", target: nil, action: nil)
    private let cancel = NSButton(title: "취소", target: nil, action: nil)

    init(server: BridgeServer) {
        self.server = server
        super.init()
        panel.title = "새 윈도우 PC 연결"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        text.alignment = .center
        text.preferredMaxLayoutWidth = 330
        number.font = .monospacedDigitSystemFont(ofSize: 40, weight: .semibold)
        same.target = self; same.action = #selector(agree); same.bezelStyle = .rounded
        cancel.target = panel; cancel.action = #selector(NSWindow.performClose(_:)); cancel.bezelStyle = .rounded
        let buttons = NSStackView(views: [cancel, same])
        let stack = NSStackView(views: [text, number, buttons])
        stack.orientation = .vertical
        stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        panel.contentView = stack
    }

    func open() {
        show("윈도우의 DeskBridge 창에서 ‘맥 찾아서 연결’을 누르세요.\n2분 동안 기다립니다.")
        server.openPairing { e in DispatchQueue.main.async { self.handle(e) } }
        panel.center()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    private func handle(_ e: PairingEvent) {
        guard panel.isVisible else { return }
        switch e {
        case .code(let c):
            show("윈도우 화면에도 같은 숫자가 보이나요?\n다르면 다른 기기가 끼어든 것이니 취소하세요.", number: "\(c.prefix(3)) \(c.suffix(3))")
        case .paired: show("연결했습니다. 이 창은 닫아도 됩니다.", closing: "닫기")
        case .failed: show("연결하지 못했습니다. 윈도우에서 취소했거나 시간이 지났습니다.", closing: "닫기")
        }
    }

    private func show(_ s: String, number n: String? = nil, closing: String = "취소") {
        text.stringValue = s
        number.stringValue = n ?? ""
        number.isHidden = n == nil
        same.isHidden = n == nil
        same.isEnabled = true
        cancel.title = closing
        panel.setContentSize(panel.contentView!.fittingSize)
    }

    @objc private func agree() {
        same.isEnabled = false
        text.stringValue = "윈도우에서도 ‘숫자가 같아요’를 누르세요."
        server.confirmPairing()
    }

    func windowWillClose(_: Notification) { server.closePairing() }
}
