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

    // MARK: Startup answer gate (PowerShell, 1.3.4)
    //
    // At a PowerShell session's start, the far end asks the terminal
    // questions: ConPTY's opening handshake (primary DA `ESC[c`,
    // status `ESC[5n`) and PSReadLine's own cursor-position query
    // (`ESC[6n`). SwiftTerm answers them as it processes the leading
    // output — through the SAME TerminalViewDelegate.send channel as
    // the user's keystrokes (Terminal.sendResponse in SwiftTerm
    // 1.99.6 funnels into tdel.send), so the app cannot tell an
    // answer from a key by origin, only by shape. The answers are
    // generated late relative to the handshake (the view is still
    // being created / the output arrives in chunks), so by the time
    // they reach the PTY the asker has stopped waiting and they sit
    // in the console input queue, to be drained by PSReadLine's
    // first ReadLine as editing keys. Its escape parsing eats most
    // of each sequence as key chords (a cursor-position report reads
    // as F3 / character search, for example), and the residue is
    // submitted as a command: the CommandNotFoundException for an
    // invisible few-character "term" at line 1 char 1, three or
    // four times in a row — once per startup answer — then never
    // again, because no more questions are asked. cmd.exe performs
    // no such startup query, which is why only PowerShell windows
    // ever showed it.
    //
    // The gate: while it is active, TerminalViewWrapper's send
    // drops chunks whose bytes match a known terminal-answer shape
    // (see TerminalViewWrapper.Coordinator.isTerminalAnswer). Real
    // keystrokes are never answer-shaped and pass instantly, and
    // the function bar / paste paths do not go through that
    // delegate at all, so nothing the user does is delayed or lost.
    // Dropping the answers is safe: ConPTY only waits a short while
    // for its handshake replies before proceeding, and on the user's
    // machine the corruption itself proves PSReadLine was already
    // in line-editing mode — not blocked on a reply — when the late
    // answers arrived.
    //
    // The gate is armed at every moment the terminal (re)processes
    // a session's leading output: the first output chunk ever, a
    // fresh view being rebuilt from the local buffer (attachView),
    // and clearScreen() ahead of an agent replay. It ends early
    // once a prompt has been seen in the output, plus a short
    // settle for answers generated while the prompt chunk itself is
    // being processed; a hard cap ends it regardless.
    private var answerGateUntil: Date = .distantPast
    private static let answerGateDuration: TimeInterval = 8
    private static let answerGatePromptSettle: TimeInterval = 0.8

    /// True while terminal-generated answers must be kept out of
    /// this session's input (PowerShell sessions only — see above).
    var isStartupAnswerGateActive: Bool {
        session.shell == .powershell && Date() < answerGateUntil
    }

    private func armStartupAnswerGate() {
        answerGateUntil = Date().addingTimeInterval(Self.answerGateDuration)
    }

    /// Output bytes received but not yet fed into the attached terminal
    /// view because the user is actively scrolling (1.3.2). While a
    /// scroll drag or its deceleration coast is in progress, every byte
    /// fed into SwiftTerm grows its contentSize and re-runs its scroll
    /// bookkeeping (row-quantised yDisp re-derivation plus an at-bottom
    /// check against a moving maximum), which fights the pixel-based
    /// scroll offset — on device the visible rows snapped up and down
    /// while the user scrolled through streaming output. So bytes that
    /// arrive mid-gesture wait here (they are already in the local
    /// buffer and in the preview/prompt machinery; only the VIEW is
    /// deferred) and are flushed in one go once the scroll settles,
    /// when the library positions the viewport exactly once. A generous
    /// cap flushes anyway so a minutes-long scroll through a firehose
    /// cannot defer output without bound.
    private var pendingViewBytes: [UInt8] = []
    private var pendingFlushScheduled = false
    private static let pendingViewByteCap = 1_000_000

    /// The scroll gate also holds while a local resize sweep is in
    /// flight (1.3.5). A keyboard show/hide animation — or the
    /// entered window's top bar / status strip appearing — resizes
    /// the terminal view through dozens of layout passes over
    /// ~0.3 s; a gate flush landing mid-sweep feeds a large burst
    /// into a terminal whose row count is still moving, the exact
    /// interleave (feed × resize) behind the scrollback corruption
    /// fixed in this release. TerminalViewWrapper's sizeChanged
    /// delegate calls noteTerminalResized() on every pass, which
    /// pushes this deadline out; the flush lands once the geometry
    /// has been quiet for the settle window. Input echo is the only
    /// visible cost: bytes arriving during a sweep can wait until
    /// it ends (well under a second), and the 1 MB cap still forces
    /// a flush regardless.
    private var resizeSettleUntil: Date = .distantPast
    private static let resizeSettleDuration: TimeInterval = 0.15

    /// Called from the terminal view's sizeChanged delegate on
    /// every layout-driven resize (see resizeSettleUntil).
    func noteTerminalResized() {
        resizeSettleUntil = Date().addingTimeInterval(Self.resizeSettleDuration)
        flushPendingToView()
    }

    // MARK: Content-row estimate (for blank-area taps, 1.3.2)
    //
    // A small terminal-stream model over the received bytes: it tracks
    // the cursor row as output arrives (newlines, wraps at the current
    // column count, and the common CSI cursor/clear commands) and
    // remembers the deepest row touched. `estimatedContentRows` is
    // therefore how many screen rows the window's content occupies,
    // counting from the start of the stream. TerminalViewWrapper uses
    // it to recognise taps in the empty area below the last line of
    // text: when the estimate fits within one screen (lastRows), the
    // rows below it are genuinely blank.
    //
    // It is an approximation, biased to OVERcount (treated as text =
    // keep the keyboard): non-ASCII glyphs count as double width,
    // unmodelled escape effects are ignored rather than subtracted.
    // Full-screen TUIs that paint by absolute cursor addressing can
    // still skew it; the failure mode there is that a blank tap keeps
    // focus instead of dismissing the keyboard — never the reverse.
    private var estRow = 0
    private var estMaxRow = 0
    private var estCol = 0
    private enum EstEscapeState {
        case ground
        case esc
        case csi(params: String)
        case osc
        case oscEsc
    }
    private var estEscapeState: EstEscapeState = .ground

    /// Rows of content the received stream occupies (see above).
    var estimatedContentRows: Int { estMaxRow + 1 }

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
            // The rebuild re-processes the session's leading output,
            // including any startup queries stored in it, and the
            // view will answer them again: arm the answer gate
            // BEFORE the feed below so those answers are dropped
            // (1.3.4, see isStartupAnswerGateActive).
            armStartupAnswerGate()
            // The rebuild covers everything ever received, including
            // anything still waiting in the scroll gate.
            pendingViewBytes.removeAll()
            if !localBuffer.isEmpty {
                view.feed(byteArray: localBuffer[...])
            }
        } else {
            // The same view came back: hand it anything the scroll
            // gate is still holding.
            flushPendingToView()
        }
    }

    func detachView(_ view: TerminalView) {
        if terminalView === view {
            terminalView = nil
        }
    }

    /// Resign the keyboard if this window's terminal view currently
    /// holds it (1.3.3). Called from navigation state changes —
    /// leaving the window for the grid, switching to another tab —
    /// which must dismiss the keyboard deterministically instead of
    /// waiting for some later updateUIView pass. A no-op when the
    /// view is not first responder (only one view can be).
    func dismissKeyboard() {
        if terminalView?.isFirstResponder == true {
            terminalView?.resignFirstResponder()
        }
    }

    func feed(_ bytes: ArraySlice<UInt8>) {
        guard !bytes.isEmpty else { return }
        // The session's first-ever output starts the window in
        // which the startup questions are processed and answered:
        // arm the answer gate before this chunk reaches the view
        // (1.3.4).
        if !hasReceivedOutput {
            armStartupAnswerGate()
        }
        // Any output at all means the PC responded to the last input.
        isAwaitingResponse = false
        hasReceivedOutput = true
        let text = String(decoding: bytes, as: UTF8.self)
        observeOutput(text)
        appendRecentRaw(text)
        updateContentEstimate(bytes)
        localBuffer.append(contentsOf: bytes)
        if localBuffer.count > localBufferLimit {
            trimLocalBuffer()
        }
        // The view is fed through the scroll gate (see pendingViewBytes):
        // bytes that arrive while the user is scrolling are held back
        // and flushed once the scroll settles, so streaming output can
        // never move the rows the user is reading mid-gesture.
        pendingViewBytes.append(contentsOf: bytes)
        flushPendingToView()
    }

    /// Feed whatever the scroll gate is holding into the attached
    /// view — unless the user is still dragging or coasting, in which
    /// case a retry is scheduled. The gate keys off the scroll view's
    /// own state (isTracking / isDecelerating), the same window in
    /// which SwiftTerm's own scroller refuses to reposition.
    private func flushPendingToView() {
        guard let view = terminalView, !pendingViewBytes.isEmpty else { return }
        if pendingViewBytes.count <= Self.pendingViewByteCap,
           view.isTracking || view.isDecelerating
            || Date() < resizeSettleUntil {
            schedulePendingFlushRetry()
            return
        }
        let out = pendingViewBytes
        pendingViewBytes.removeAll()
        view.feed(byteArray: out[...])
    }

    private func schedulePendingFlushRetry() {
        guard !pendingFlushScheduled else { return }
        pendingFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            self.pendingFlushScheduled = false
            self.flushPendingToView()
        }
    }

    /// The window's whole received output as plain text, for the
    /// native text-selection page (TerminalTabView's 選取文字 sheet):
    /// ANSI escapes stripped, CRLF normalised to LF, and any remaining
    /// lone CR turned into a line break as well — a CR in the stream
    /// usually starts an overwrite of the current line (spinners,
    /// progress), and for a copy-oriented snapshot keeping the text
    /// on its own line beats silently merging or dropping it. Other
    /// control characters (BEL, backspace echoes of line editing,
    /// …) are dropped.
    func plainTextSnapshot() -> String {
        let raw = String(decoding: localBuffer, as: UTF8.self)
        var text = stripANSIEscapes(raw)
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
        text = text.replacingOccurrences(of: "\r", with: "\n")
        var result = ""
        result.unicodeScalars.append(contentsOf: text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t"
                || !CharacterSet.controlCharacters.contains($0)
        })
        return result
    }

    // MARK: - Content-row estimate

    /// Advance the content-row model (see estimatedContentRows) over
    /// one received chunk. Runs on the raw bytes so escape sequences
    /// split across chunks are handled by the persistent state.
    private func updateContentEstimate(_ bytes: ArraySlice<UInt8>) {
        let cols = max(lastCols, 1)
        for byte in bytes {
            switch estEscapeState {
            case .ground:
                switch byte {
                case 0x1B:
                    estEscapeState = .esc
                case 0x0A: // LF: next row (ConPTY emits CRLF pairs)
                    estRow += 1
                    estCol = 0
                    estMaxRow = max(estMaxRow, estRow)
                case 0x0D: // CR
                    estCol = 0
                case 0x08: // BS
                    estCol = max(0, estCol - 1)
                case 0x09: // TAB: next multiple-of-8 stop
                    estCol = (estCol / 8 + 1) * 8
                    wrapEstimateIfNeeded(cols: cols)
                case 0x20...0x7E: // printable ASCII
                    estCol += 1
                    wrapEstimateIfNeeded(cols: cols)
                default:
                    // UTF-8 lead bytes stand for one glyph, counted
                    // double width (CJK assumption — overcounting is
                    // the safe direction); continuation bytes and
                    // other control characters take no space.
                    if byte >= 0xC0 {
                        estCol += 2
                        wrapEstimateIfNeeded(cols: cols)
                    }
                }
            case .esc:
                switch byte {
                case 0x5B: // [
                    estEscapeState = .csi(params: "")
                case 0x5D, 0x50, 0x58, 0x5E, 0x5F: // ] P X ^ _
                    estEscapeState = .osc
                case 0x4D: // RI: cursor up
                    estRow = max(0, estRow - 1)
                    estEscapeState = .ground
                case 0x44: // IND: cursor down
                    estRow += 1
                    estMaxRow = max(estMaxRow, estRow)
                    estEscapeState = .ground
                case 0x45: // NEL: next line
                    estRow += 1
                    estCol = 0
                    estMaxRow = max(estMaxRow, estRow)
                    estEscapeState = .ground
                case 0x63: // RIS: full reset
                    estRow = 0
                    estMaxRow = 0
                    estCol = 0
                    estEscapeState = .ground
                default:
                    estEscapeState = .ground
                }
            case .csi(let params):
                if (0x30...0x3F).contains(byte) {
                    estEscapeState = .csi(
                        params: params + String(UnicodeScalar(byte)))
                } else if (0x40...0x7E).contains(byte) {
                    applyCSI(final: byte, params: params)
                    estEscapeState = .ground
                }
                // Intermediate bytes (0x20...0x2F) are simply skipped.
            case .osc:
                if byte == 0x07 {
                    estEscapeState = .ground
                } else if byte == 0x1B {
                    estEscapeState = .oscEsc
                }
            case .oscEsc:
                if byte == 0x5B {
                    estEscapeState = .csi(params: "")
                } else if byte == 0x5D {
                    estEscapeState = .osc
                } else {
                    estEscapeState = .ground
                }
            }
        }
    }

    private func wrapEstimateIfNeeded(cols: Int) {
        while estCol >= cols {
            estRow += 1
            estCol -= cols
        }
        estMaxRow = max(estMaxRow, estRow)
    }

    /// Apply a completed CSI sequence to the row model. Only the
    /// commands that move the cursor between rows or clear the screen
    /// matter for a content-extent estimate.
    private func applyCSI(final byte: UInt8, params: String) {
        let first = params.split(separator: ";").first
            .flatMap { Int($0) }
        switch byte {
        case 0x4A: // J: erase in display — 2/3 clear the screen
            if first == 2 || first == 3 {
                estRow = 0
                estMaxRow = 0
                estCol = 0
            }
        case 0x48, 0x66: // H / f: absolute cursor position (row;col)
            estRow = max(0, (first ?? 1) - 1)
            estCol = 0
            estMaxRow = max(estMaxRow, estRow)
        case 0x41: // A: cursor up
            estRow = max(0, estRow - (first ?? 1))
        case 0x42, 0x45: // B / E: cursor down [to next line start]
            estRow += first ?? 1
            if byte == 0x45 { estCol = 0 }
            estMaxRow = max(estMaxRow, estRow)
        case 0x46: // F: cursor up to line start
            estRow = max(0, estRow - (first ?? 1))
            estCol = 0
        case 0x64: // d: absolute row
            estRow = max(0, (first ?? 1) - 1)
            estMaxRow = max(estMaxRow, estRow)
        default:
            break
        }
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
        // Keep the content-row estimate roughly in step: the trimmed
        // prefix's newlines stop counting as occupied rows. (Wraps in
        // the trimmed part are not subtracted — a small overcount,
        // which is the estimate's safe direction.)
        let trimmedLines = localBuffer[..<cut].reduce(0) {
            $0 + ($1 == 0x0A ? 1 : 0)
        }
        if trimmedLines > 0 {
            estRow = max(0, estRow - trimmedLines)
            estMaxRow = max(0, estMaxRow - trimmedLines)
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
        updateContentEstimate(bytes[...])
        localBuffer.append(contentsOf: bytes)
        if localBuffer.count > localBufferLimit {
            trimLocalBuffer()
        }
        // Through the same scroll gate as real output, so the note
        // lands after anything already held back, in stream order.
        pendingViewBytes.append(contentsOf: bytes)
        flushPendingToView()
    }

    /// Clear the visible screen and scrollback. Called right before a
    /// re-attach so the agent's scrollback replay starts from a blank
    /// terminal and reads as one continuous, up-to-date stream.
    func clearScreen() {
        // A replay follows this clear, and the replayed leading
        // output makes the view answer the startup queries again:
        // arm the answer gate for it (1.3.4).
        armStartupAnswerGate()
        localBuffer.removeAll()
        recentRawText = ""
        // The detection tail must only contain post-replay output.
        outputTail.removeAll()
        // The content-row estimate restarts with the cleared screen;
        // the replay that follows rebuilds it.
        estRow = 0
        estMaxRow = 0
        estCol = 0
        estEscapeState = .ground
        // Anything the scroll gate still holds is pre-clear content:
        // drop it, then queue the clear sequence itself so the view
        // (and the replay behind it) stays in order.
        pendingViewBytes = Array("\u{1B}[3J\u{1B}[2J\u{1B}[H".utf8)
        flushPendingToView()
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
        // Answer gate early release (1.3.4): the first prompt in
        // the output means the startup burst has been printed; the
        // only answers still to come are ones generated while the
        // view processes this very chunk, so end the gate after a
        // short settle instead of running out the full cap. This
        // only ever shortens the gate, never extends it.
        if isStartupAnswerGateActive,
           let line = currentLastLine(),
           Self.isPromptLine(line) {
            let settleEnd = Date().addingTimeInterval(Self.answerGatePromptSettle)
            if settleEnd < answerGateUntil {
                answerGateUntil = settleEnd
            }
        }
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
