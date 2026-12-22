import SwiftUI
import SwiftTerm

/// SwiftUI wrapper around SwiftTerm's TerminalView.
///
/// Input path: TerminalViewDelegate.send delivers the user's keystrokes,
/// which are forwarded to the agent as `input` messages.
/// Output path: AgentClient feeds agent `output` straight into the
/// TerminalView, so ANSI colours, cursor movement and the scrollback
/// replay all render exactly like a local CMD window.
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
        window.attachView(view)
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {
        context.coordinator.window = window
        if isActive {
            DispatchQueue.main.async {
                if !uiView.isFirstResponder {
                    uiView.becomeFirstResponder()
                }
            }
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

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            client.sendInput(sessionID: window.session.id, bytes: data)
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
