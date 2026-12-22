import SwiftUI
import SwiftTerm

/// SwiftUI wrapper around SwiftTerm's TerminalView.
///
/// Since 1.1.0 this view is DISPLAY ONLY: it never takes keyboard focus
/// (typing happens in the line-mode command editor below it, see
/// CommandInputView), and tapping it dismisses the keyboard instead.
/// The delegate is still wired for size changes: SwiftTerm derives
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
        // Tap on the output area = dismiss the keyboard (e.g. to read
        // long output full-screen). cancelsTouchesInView is false and a
        // tap recogniser only fires on discrete taps, so the terminal's
        // own scroll gestures are unaffected.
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
        // Display-only: if focus ever lands on the terminal (SwiftTerm
        // may grab it on tap), hand it back immediately. Input must go
        // through the line-mode editor, never straight to the agent.
        if uiView.isFirstResponder {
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
            // Display-only (1.1.0): keystrokes must never bypass the
            // line-mode editor. If the terminal somehow received focus
            // and produced input, drop it and give focus back.
            source.resignFirstResponder()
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
