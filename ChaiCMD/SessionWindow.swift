import Foundation
import SwiftTerm

/// Outcome of submitting the editor's current draft (see submitDraft()).
enum SubmitOutcome {
    /// Sent immediately (empty draft -> bare CR, or a single line).
    case sent
    /// Multi-line draft: the view must ask the user first; nothing was
    /// sent and the draft is untouched.
    case needsConfirmation([String])
}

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

    // MARK: - Line-mode input (1.1.0)
    //
    // Since 1.1.0 the terminal view is display-only. Keystrokes are edited
    // locally in the command editor (CommandInputView) and only leave the
    // phone when the user presses Return:
    //   - empty draft  -> a bare "\r"
    //   - single line  -> line + "\r", recorded in the local history
    //   - multiple lines -> the view asks for confirmation, then the
    //     lines are queued: one line is sent, and the next one is only
    //     sent after the shell prompt comes back (see the prompt
    //     detection below). The PC never shows a paste warning because
    //     the agent receives the lines as ordinary typed input.
    // The accessory keys (Esc, Ctrl+C, ...) bypass line mode on purpose:
    // they must act on a running program immediately.

    /// Wired by AgentClient when the window is created: sends raw text to
    /// this window's session on the agent.
    var inputSender: ((String) -> Void)?

    /// The command editor's current text for this window. Kept in memory
    /// only; never persisted.
    var draftText: String = ""

    /// Bumped whenever the model changes the draft programmatically
    /// (submit / queue confirmation), so the editor view can re-sync.
    @Published private(set) var draftVersion: Int = 0

    // Command history: sent lines only, memory only. The app forgets
    // everything when it terminates — deliberate, for safety.
    private(set) var commandHistory: [String] = []
    private var historyIndex: Int?
    private var draftBeforeHistory: String?

    /// True after a line has been sent (single-line submit, bare CR, or
    /// a queued line going out) until the first output chunk comes
    /// back. Drives the 「等待回應…」 spinner in the status area. The
    /// accessory keys (sendImmediate) deliberately never set this:
    /// they act on a running program and need no indicator.
    @Published private(set) var isAwaitingResponse: Bool = false

    // Multi-line queue state.
    @Published private(set) var isQueueActive: Bool = false
    @Published private(set) var queueProgressText: String?
    private var pendingLines: [String] = []
    /// A queued line has been sent and we are waiting for its prompt.
    private var lineInFlight = false
    /// Any output arrived since the in-flight line was sent (the PTY echo
    /// already counts; a prompt is only trusted after activity).
    private var activitySeen = false
    private var queueTotal = 0
    private var queueSent = 0

    // Prompt detection: tail of the output stream + a quiet-period timer.
    private var outputTail: String = ""
    private let outputTailLimit = 8192
    private var lastOutputAt: Date = .distantPast
    private var quietWorkItem: DispatchWorkItem?

    /// Shell prompt patterns, matched against the last (unterminated)
    /// output line. Centralised so they are easy to adjust: cmd's default
    /// prompt is the drive path followed by ">", PowerShell prefixes
    /// "PS " and may add a trailing space.
    private static let promptRegexes: [NSRegularExpression] = [
        // cmd.exe: C:\path>
        try! NSRegularExpression(pattern: #"^[A-Za-z]:\\.*>$"#),
        // PowerShell: PS C:\path>
        try! NSRegularExpression(pattern: #"^PS [A-Za-z]:\\.*> ?$"#),
        // PowerShell at a UNC location: PS \\server\share>
        try! NSRegularExpression(pattern: #"^PS \\\\.*> ?$"#),
    ]

    /// How long the output must stay silent after a prompt appears
    /// before a queued line counts as finished.
    private static let promptQuietPeriod: TimeInterval = 0.35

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
        // Any output at all means the PC responded to the last line.
        isAwaitingResponse = false
        hasReceivedOutput = true
        observeOutput(String(decoding: bytes, as: UTF8.self))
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
        // The detection tail must only contain post-replay output.
        outputTail.removeAll()
        terminalView?.feed(text: "\u{1B}[3J\u{1B}[2J\u{1B}[H")
    }

    // MARK: - Sending (line mode)

    /// Send one line right now: the line plus CR, recorded in history.
    /// Used for single-line submits. While a queue is waiting for a
    /// prompt this is treated as immediate input to the running program
    /// and does not disturb the queue.
    func sendLine(_ line: String) {
        recordHistory(line)
        isAwaitingResponse = true
        inputSender?(line + "\r")
    }

    /// Send raw text right now, bypassing line mode and history.
    /// For the accessory keys (Esc, Tab, Ctrl+C, Ctrl+Z).
    func sendImmediate(_ text: String) {
        inputSender?(text)
    }

    /// Handle Return in the command editor.
    func submitDraft() -> SubmitOutcome {
        let raw = draftText
        if raw.isEmpty {
            isAwaitingResponse = true
            inputSender?("\r")
            return .sent
        }
        var lines = raw.components(separatedBy: "\n")
        if lines.count > 1, lines.last == "" {
            lines.removeLast()
        }
        guard lines.count > 1 else {
            sendLine(lines.first ?? "")
            draftText = ""
            draftVersion += 1
            return .sent
        }
        return .needsConfirmation(lines)
    }

    /// The user confirmed the multi-line alert: queue the lines.
    func confirmQueue(_ lines: [String]) {
        draftText = ""
        draftVersion += 1
        historyIndex = nil
        draftBeforeHistory = nil
        if !isQueueActive {
            queueTotal = 0
            queueSent = 0
        }
        queueTotal += lines.count
        pendingLines.append(contentsOf: lines)
        isQueueActive = true
        pumpQueue()
        refreshQueueUI()
    }

    /// Stop the queue: unsent lines are dropped. The line currently
    /// running on the PC is NOT interrupted (no Ctrl+C is sent).
    func cancelQueue() {
        pendingLines.removeAll()
        isQueueActive = false
        queueTotal = 0
        queueSent = 0
        queueProgressText = nil
        // lineInFlight is left alone: when the already-sent line's prompt
        // eventually returns, checkCompletion() simply goes idle.
    }

    private func pumpQueue() {
        guard !lineInFlight, !pendingLines.isEmpty else { return }
        let line = pendingLines.removeFirst()
        recordHistory(line)
        activitySeen = false
        lineInFlight = true
        queueSent += 1
        isAwaitingResponse = true
        inputSender?(line + "\r")
        refreshQueueUI()
    }

    private func refreshQueueUI() {
        if isQueueActive {
            queueProgressText = "逐行送出中：第 \(queueSent)／\(queueTotal) 行，等待上一行完成…"
        } else {
            queueProgressText = nil
        }
    }

    // MARK: - Command history

    private func recordHistory(_ line: String) {
        historyIndex = nil
        draftBeforeHistory = nil
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if commandHistory.last != line {
            commandHistory.append(line)
        }
    }

    /// Accessory ↑: fill the editor with the previous sent line.
    /// Returns nil when there is nothing to fill in.
    func historyBack() -> String? {
        guard !commandHistory.isEmpty else { return nil }
        if historyIndex == nil {
            draftBeforeHistory = draftText
            historyIndex = commandHistory.count - 1
        } else if historyIndex! > 0 {
            historyIndex! -= 1
        }
        return commandHistory[historyIndex!]
    }

    /// Accessory ↓: move towards newer lines; stepping past the newest
    /// one restores the draft the user had before browsing history.
    func historyForward() -> String? {
        guard let index = historyIndex else { return nil }
        if index < commandHistory.count - 1 {
            historyIndex = index + 1
            return commandHistory[index + 1]
        }
        historyIndex = nil
        let draft = draftBeforeHistory ?? ""
        draftBeforeHistory = nil
        return draft
    }

    // MARK: - Prompt detection (queue completion)
    //
    // State machine per queued line:
    //   pumpQueue() sends the line -> lineInFlight = true,
    //   activitySeen = false.
    //   Every output chunk sets activitySeen = true (the PTY echo of the
    //   command already counts as activity) and re-arms the quiet timer.
    //   When the timer fires: if we saw activity, the stream has been
    //   quiet for the full quiet period, and the last output line matches
    //   a shell prompt pattern, the line is complete -> pumpQueue()
    //   sends the next one (or the queue finishes).
    // Requiring activity first prevents the stale prompt that was on
    // screen before the line was sent from being mistaken for the new
    // one: after a send, the tail no longer ends with that prompt (the
    // echo follows it), and only a freshly printed prompt can end the
    // stream again.

    private func observeOutput(_ text: String) {
        outputTail += text
        if outputTail.count > outputTailLimit {
            outputTail = String(outputTail.suffix(outputTailLimit))
        }
        lastOutputAt = Date()
        guard lineInFlight else { return }
        activitySeen = true
        scheduleQuietCheck()
    }

    private func scheduleQuietCheck() {
        quietWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.checkCompletion()
        }
        quietWorkItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.promptQuietPeriod,
            execute: item
        )
    }

    private func checkCompletion() {
        guard lineInFlight, activitySeen else { return }
        if Date().timeIntervalSince(lastOutputAt) < Self.promptQuietPeriod - 0.01 {
            // Output arrived after this check was scheduled; wait for a
            // full quiet period.
            scheduleQuietCheck()
            return
        }
        guard let lastLine = currentLastLine(),
              Self.isPromptLine(lastLine)
        else { return }
        lineInFlight = false
        activitySeen = false
        if pendingLines.isEmpty {
            isQueueActive = false
            queueTotal = 0
            queueSent = 0
            queueProgressText = nil
        } else {
            pumpQueue()
            refreshQueueUI()
        }
    }

    /// The text after the last newline: where a waiting prompt would sit.
    /// A stream that ends with a newline has no pending prompt.
    private func currentLastLine() -> String? {
        guard let lastNewline = outputTail.lastIndex(of: "\n") else {
            return outputTail.isEmpty ? nil : outputTail
        }
        var line = String(outputTail[outputTail.index(after: lastNewline)...])
        if line.hasSuffix("\r") {
            line.removeLast()
        }
        return line
    }

    private static func isPromptLine(_ line: String) -> Bool {
        let range = NSRange(line.startIndex..., in: line)
        return promptRegexes.contains {
            $0.firstMatch(in: line, options: [], range: range) != nil
        }
    }
}
