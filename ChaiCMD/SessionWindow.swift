import Foundation
import SwiftTerm

/// One open terminal window in the app, bound to one session on the agent.
///
/// Threading: instances are only touched on the main thread (SwiftUI views,
/// TerminalViewDelegate callbacks and AgentClient's main-queue message
/// handling), so no locking is needed.
///
/// Input model (1.3.0): the terminal view itself is the keyboard surface
/// (live mode) — keystrokes go straight to the agent, exactly like a real
/// CMD window. The only phone-side input machinery left is the multi-line
/// paste queue: when the user pastes several lines through the function
/// bar's 貼上 button, TerminalTabView asks for confirmation first and the
/// lines are then sent one by one, waiting for the shell prompt between
/// lines (see the prompt detection below). The PC never shows a paste
/// warning because the agent receives the lines as ordinary typed input.
///
/// Output model: every byte received is kept in a local ring buffer
/// (last ~2 MB, mirroring the agent's). A terminal view that is created
/// fresh — first display, or a recreation after SwiftUI dismantled the
/// old one — is rebuilt by feeding it the whole local buffer, so window
/// switching and view churn never lose content. (The agent replays its
/// own buffer only once per connection, so the app cannot rely on
/// re-attach to rebuild a view mid-connection; the local buffer is what
/// makes rebuilds always possible.)
final class SessionWindow: ObservableObject, Identifiable {
    let session: SessionInfo
    var id: String { session.id }

    @Published var isClosed: Bool

    /// The SwiftTerm view currently rendering this window, if any.
    weak var terminalView: TerminalView?

    /// The view instance the local buffer has already been fed into.
    /// A different instance appearing in attachView() means the old
    /// view is gone and this one starts blank: rebuild it from the
    /// local buffer.
    private weak var fedView: TerminalView?

    /// All output received for this session, capped at ~2 MB. When the
    /// cap is exceeded the front is cut at a line boundary so a rebuild
    /// never starts in the middle of a line (it may start mid escape
    /// sequence in pathological cases; the visible effect is at most a
    /// garbled first line, same trade-off the agent's replay makes).
    private var localBuffer: [UInt8] = []
    private let localBufferLimit = 2 * 1024 * 1024

    /// True once any output has been shown. Used before a re-attach: the
    /// screen is cleared first so the replayed scrollback replaces the old
    /// content instead of duplicating it (see PROTOCOL.md).
    private(set) var hasReceivedOutput = false

    /// Last known terminal size, used as the initial size for new sessions.
    var lastCols: Int = 80
    var lastRows: Int = 24

    /// Wired by AgentClient when the window is created: sends raw text to
    /// this window's session on the agent.
    var inputSender: ((String) -> Void)?

    /// Tail of the decoded output, for the grid card's text preview.
    /// Kept raw (escape sequences included); previewLines strips them.
    @Published private(set) var recentRawText: String = ""
    private let recentRawLimit = 6000

    /// Last few non-empty output lines, escape sequences stripped —
    /// the grid card's preview of what this window is showing.
    var previewLines: [String] {
        let plain = stripANSIEscapes(recentRawText)
            .replacingOccurrences(of: "\r", with: "")
        return plain
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(3)
    }

    /// True after input that ends a line has been sent (Enter in live
    /// mode, or a queued paste line going out) until the first output
    /// chunk comes back. Drives the 「等待回應…」 indicator in the
    /// status strip. Accessory control keys (Esc, Ctrl+C, ...) never
    /// set this: they act on a running program and need no indicator.
    @Published private(set) var isAwaitingResponse: Bool = false

    // Multi-line paste queue state.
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
        if fedView !== view {
            // A fresh view starts blank: rebuild it from everything
            // received so far. (The same instance re-attaching still
            // holds its content and must not be fed twice.)
            fedView = view
            if !localBuffer.isEmpty {
                view.feed(byteArray: localBuffer[...])
            }
        }
    }

    func detachView(_ view: TerminalView) {
        if terminalView === view {
            terminalView = nil
        }
    }

    func feed(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        // Any output at all means the PC responded to the last input.
        isAwaitingResponse = false
        hasReceivedOutput = true
        let text = String(decoding: bytes, as: UTF8.self)
        observeOutput(text)
        appendRecentRaw(text)
        localBuffer.append(contentsOf: bytes)
        if localBuffer.count > localBufferLimit {
            trimLocalBuffer()
        }
        terminalView?.feed(byteArray: bytes)
    }

    func feed(text: String) {
        feed(Array(text.utf8)[...])
    }

    /// Drop the oldest bytes so the buffer fits its cap, cutting at the
    /// first line boundary after the excess so a rebuild starts cleanly
    /// at the beginning of a line.
    private func trimLocalBuffer() {
        let excess = localBuffer.count - localBufferLimit
        var cut = excess
        while cut < localBuffer.count, localBuffer[cut] != 0x0A {
            cut += 1
        }
        if cut < localBuffer.count {
            cut += 1 // consume the newline itself
        } else {
            cut = excess
        }
        localBuffer.removeFirst(cut)
    }

    private func appendRecentRaw(_ text: String) {
        recentRawText += text
        if recentRawText.count > recentRawLimit {
            recentRawText = String(recentRawText.suffix(recentRawLimit))
        }
    }

    /// Append a phone-side note at the tail of this window's content
    /// (used for `window_alert`: a program in this session opened a
    /// window on the PC desktop). The note goes into the local buffer
    /// and the live view exactly like received output, so it survives
    /// view rebuilds and is still there when the user returns to this
    /// window later — but it is NOT agent output: it skips the
    /// prompt-detection tail and the awaiting-response state, and
    /// nothing is ever sent back to the agent.
    func appendLocalNote(_ text: String) {
        let line = "\r\n" + text + "\r\n"
        hasReceivedOutput = true
        appendRecentRaw(line)
        let bytes = Array(line.utf8)
        localBuffer.append(contentsOf: bytes)
        if localBuffer.count > localBufferLimit {
            trimLocalBuffer()
        }
        terminalView?.feed(text: line)
    }

    /// Clear the visible screen and scrollback. Called right before a
    /// re-attach so the agent's scrollback replay starts from a blank
    /// terminal and reads as one continuous, up-to-date stream.
    func clearScreen() {
        localBuffer.removeAll()
        recentRawText = ""
        // The detection tail must only contain post-replay output.
        outputTail.removeAll()
        terminalView?.feed(text: "\u{1B}[3J\u{1B}[2J\u{1B}[H")
    }

    // MARK: - Sending

    /// Note that line-ending input (Enter) went out, so the status
    /// strip can show 「等待回應…」 until output returns. Called from
    /// the terminal delegate when live keystrokes contain a CR.
    func markAwaitingResponse() {
        isAwaitingResponse = true
    }

    /// Send raw text right now. For the function bar's control keys
    /// (Esc, Tab, Ctrl+C, Ctrl+Z, arrows) and single-line pastes.
    func sendImmediate(_ text: String) {
        inputSender?(text)
    }

    /// The user confirmed the multi-line paste alert: queue the lines.
    func confirmQueue(_ lines: [String]) {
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
