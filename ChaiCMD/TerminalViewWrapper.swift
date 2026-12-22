import SwiftUI
import SwiftTerm

/// SwiftUI wrapper around SwiftTerm's TerminalView.
///
/// Typing is display-only (since 1.1.0): keystrokes are composed in the
/// line-mode command editor below the terminal (see CommandInputView)
/// and the delegate's send() drops anything the terminal itself
/// produces, so no byte can bypass line mode.
///
/// Scrolling and text selection, on the other hand, are the view's own
/// built-in behaviour and stay enabled: TerminalView is a UIScrollView
/// (its pan gesture scrolls the scrollback) and it has a built-in
/// long-press flow — long-press shows the edit menu (Select / Select
/// All / Copy), the selection can then be dragged to extend it, and
/// Copy writes the selected text to the pasteboard. That flow needs
/// the view to become first responder, which is allowed under two
/// guards:
///   - inputView / inputAccessoryView are replaced with empty views,
///     so focus never brings up a keyboard or SwiftTerm's own
///     accessory bar;
///   - allowMouseReporting is off, so a program on the PC can never
///     hijack pans/taps away from scrolling and selection (the
///     property's documented behaviour: with it off, selection and
///     panning always win over mouse reporting).
/// Tapping the output area still dismisses the editor's keyboard.
/// The delegate is also wired for size changes: SwiftTerm derives
/// cols/rows from the view's real size and the font's character metrics,
/// so a line exactly fills the screen width and long lines wrap instead
/// of scrolling horizontally; those sizes are forwarded to the agent so
/// the PC-side ConPTY uses the same column width.
struct TerminalViewWrapper: UIViewRepresentable {
    let window: SessionWindow
    let client: AgentClient
    var isActive: Bool

    func makeUIView(context: Context) -> TerminalView {
        let font = UIFont(name: "Menlo", size: 13)
            ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let view = TerminalView(frame: .zero, font: font)
        view.terminalDelegate = context.coordinator
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.93, alpha: 1)
        // Scroll + selection guards (see the type comment): native
        // scroll view behaviour stays on, mouse reporting stays off,
        // and first-responder focus shows no keyboard and no accessory
        // bar — it exists only to host the selection/edit menu.
        view.isScrollEnabled = true
        view.allowMouseReporting = false
        view.inputView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 0))
        view.inputAccessoryView = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 0))
        // Tap on the output area = dismiss the keyboard (e.g. to read
        // long output full-screen). cancelsTouchesInView is false and a
        // tap recogniser only fires on discrete taps, so the terminal's
        // own scroll gestures are unaffected. If a selection is up, the
        // library's own tap handling clears it and the endEditing in
        // the handler drops the terminal's focus as well — a tap means
        // "I'm done here".
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.terminalTapped(_:))
        )
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        window.attachView(view)
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {
        context.coordinator.window = window
        // The terminal may legitimately hold first-responder status
        // while a selection or its edit menu is up — that is the only
        // focus it is allowed, and it shows no keyboard (empty input
        // view). Do not resign it here: an unconditional resign on
        // every SwiftUI update is what used to tear the selection/menu
        // session down. Only hand focus back when this window is not
        // the active one, so a hidden view never keeps the responder
        // chain or a stale menu.
        if !isActive, uiView.isFirstResponder {
            uiView.resignFirstResponder()
        }
    }

    static func dismantleUIView(_ uiView: TerminalView, coordinator: Coordinator) {
        coordinator.window.detachView(uiView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(window: window, client: client)
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        var window: SessionWindow
        let client: AgentClient

        init(window: SessionWindow, client: AgentClient) {
            self.window = window
            self.client = client
        }

        @objc func terminalTapped(_ sender: UITapGestureRecognizer) {
            sender.view?.resignFirstResponder()
            sender.view?.window?.endEditing(true)
        }

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // Typing never goes through the terminal (line mode,
            // 1.1.0): any bytes produced here — a hardware keyboard
            // while the terminal hosts a selection, the edit menu's
            // Paste item — are dropped on purpose, never forwarded to
            // the agent. Deliberately no resignFirstResponder: the
            // terminal may be first responder for a selection, and
            // resigning would tear that session down.
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            client.sendResize(sessionID: window.session.id, cols: newCols, rows: newRows)
        }

        func setTerminalTitle(source: TerminalView, title: String) {}

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func terminalBell(source: TerminalView) {}

        func terminalIsProcessRunning(source: TerminalView) -> Bool? { nil }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            // Deliberately ignored: links inside terminal output are not
            // opened automatically.
        }

        func clipboardCopy(source: TerminalView, content: Data) {}

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

        func scrolled(source: TerminalView, position: Double) {}
    }
}
