import Foundation
import SwiftTerm

/// One open terminal window in the app, bound to one session on the agent.
///
/// Threading: instances are only touched on the main thread (SwiftUI views,
/// TerminalViewDelegate callbacks and AgentClient's main-queue message
/// handling), so no locking is needed.
final class SessionWindow: ObservableObject, Identifiable {
    let session: SessionInfo
    var id: String { session.id }

    @Published var isClosed: Bool

    /// The SwiftTerm view currently rendering this window, if any.
    weak var terminalView: TerminalView?

    /// Output received while no view was attached yet; flushed on attach.
    private var pending: [UInt8] = []
    private let pendingLimit = 512 * 1024

    /// True once any output has been shown. Used before a re-attach: the
    /// screen is cleared first so the replayed scrollback replaces the old
    /// content instead of duplicating it (see PROTOCOL.md).
    private(set) var hasReceivedOutput = false

    /// Last known terminal size, used as the initial size for new sessions.
    var lastCols: Int = 80
    var lastRows: Int = 24

    init(session: SessionInfo) {
        self.session = session
        self.isClosed = session.status == .closed
    }

    func attachView(_ view: TerminalView) {
        terminalView = view
        if !pending.isEmpty {
            let buffered = pending
            pending.removeAll()
            view.feed(byteArray: buffered[...])
        }
    }

    func detachView(_ view: TerminalView) {
        if terminalView === view {
            terminalView = nil
        }
    }

    func feed(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        hasReceivedOutput = true
        if let view = terminalView {
            view.feed(byteArray: bytes)
        } else {
            pending.append(contentsOf: bytes)
            if pending.count > pendingLimit {
                pending.removeFirst(pending.count - pendingLimit)
            }
        }
    }

    func feed(text: String) {
        feed(Array(text.utf8)[...])
    }

    /// Clear the visible screen and scrollback. Called right before a
    /// re-attach so the agent's scrollback replay starts from a blank
    /// terminal and reads as one continuous, up-to-date stream.
    func clearScreen() {
        pending.removeAll()
        terminalView?.feed(text: "\u{1B}[3J\u{1B}[2J\u{1B}[H")
    }
}
