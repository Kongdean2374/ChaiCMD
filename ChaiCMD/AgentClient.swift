import Foundation

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    /// Socket is open but the agent has not accepted a password yet.
    case awaitingAuth
    case authenticated
    case failed(String)
}

/// WebSocket client for the PC CMD agent. Implements the protocol in
/// PROTOCOL.md.
///
/// Password handling (1.2.0 design): the first connection asks for the
/// password in an alert; once the agent accepts it, the password is
/// saved to the Keychain (see KeychainHelper) and later connections
/// authenticate with it automatically — no prompt. If the stored
/// password is rejected (it was probably changed on the PC), it is
/// deleted and the alert comes back for a manual entry, which
/// overwrites the Keychain on success. The app itself is gated by the
/// Face ID / passcode app lock (see AppLock.swift), and the user can
/// wipe the stored password from the connection tab at any time.
///
/// Threading: all state is confined to the main queue. The receive loop
/// hops to the main queue before touching any state.
final class AgentClient: ObservableObject {
    @Published var state: ConnectionState = .disconnected
    /// True while the password alert should be on screen.
    @Published var needsAuth = false
    @Published var authError: String?
    /// All sessions the agent reports (running and closed), newest first.
    @Published var sessions: [SessionInfo] = []
    /// Terminal windows currently open in this app.
    @Published var windows: [SessionWindow] = []
    @Published var activeWindowID: String?
    /// The window the user has entered from the terminal tab's grid
    /// (1.3.0). nil means the grid itself is on screen. Set by
    /// openWindow/activate, cleared by exitToGrid() and when the
    /// entered window is closed.
    @Published var enteredWindowID: String?
    /// Finished sessions' transcript metadata from the agent's
    /// `history_list` (1.3.0). The bytes live on the PC; see
    /// fetchHistoryContent(id:).
    @Published var historyRecords: [HistoryRecord] = []
    /// Whether the connected agent speaks the history protocol:
    /// nil = not asked yet / no answer yet, true = answered,
    /// false = errored or timed out (older agent). Old agents ignore
    /// unknown message types per PROTOCOL.md, so "no answer" is the
    /// expected old-agent behaviour and is detected by timeout.
    @Published var historySupported: Bool?
    /// The latest desktop-window alert from the agent (`window_alert`)
    /// waiting to be seen. ContentView renders it as a top banner; it
    /// auto-dismisses after a few seconds (windowAlertDismissItem) or
    /// when tapped (dismissWindowAlert()). A newer alert replaces one
    /// still on screen and restarts the timer.
    @Published var pendingWindowAlert: WindowAlert?
    private var windowAlertDismissItem: DispatchWorkItem?
    /// Dedup for window alerts, keyed "sessionId|processName" -> when
    /// that key last produced a banner. The agent already sends one
    /// alert per window, but a tool flapping windows open must not
    /// spam banners: within the dedup window only the first alert for
    /// a key is kept (see handleWindowAlert).
    private var recentWindowAlertKeys: [String: Date] = [:]
    private static let windowAlertDedupWindow: TimeInterval = 10
    private static let windowAlertBannerDuration: TimeInterval = 6
    /// Transcript bytes fetched with `history_get`, by record id.
    @Published var historyContents: [String: Data] = [:]
    /// Record ids whose `history_get` is still in flight.
    @Published var historyLoadingIDs: Set<String> = []
    private var historyRequestOutstanding = false
    private var historyTimeoutItem: DispatchWorkItem?
    /// Flattened agent info from auth_ok (e.g. name / version / hostname).
    @Published var agentInfo: [(key: String, value: String)] = []
    @Published var lastError: String?
    /// True while a password is kept in the Keychain.
    @Published private(set) var hasStoredPassword = false

    /// Password typed into the alert, waiting for the verdict: saved to
    /// the Keychain on auth_ok, discarded on auth_failed/disconnect.
    private var pendingManualPassword: String?
    /// True while the in-flight auth attempt uses the Keychain password
    /// (as opposed to one typed into the alert).
    private var usedStoredPassword = false
    /// Set by an explicit user disconnect (中斷連線 button, alert
    /// cancel): auto-reconnect stays off until the next manual connect
    /// or manual password submit. Socket failures do not set this.
    private var suppressAutoReconnect = false

    private var urlSession: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    /// Sessions this connection is attached to. Reset on every disconnect:
    /// a new connection must attach again (and gets the scrollback replay).
    private var attachedIDs: Set<String> = []

    init() {
        hasStoredPassword = KeychainHelper.hasPassword
    }

    var isAuthenticated: Bool { state == .authenticated }

    var activeWindow: SessionWindow? {
        windows.first { $0.id == activeWindowID }
    }

    // MARK: - Connection lifecycle

    func connect(host: String, port: Int) {
        suppressAutoReconnect = false
        teardownSocket()
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: "ws://\(trimmed):\(port)/") else {
            state = .failed("位址格式不正確")
            return
        }
        let session = URLSession(configuration: .default)
        urlSession = session
        let task = session.webSocketTask(with: url)
        socket = task
        state = .connecting
        task.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop()
        }
    }

    func disconnect() {
        suppressAutoReconnect = true
        teardownSocket()
        state = .disconnected
    }

    /// Auto-reconnect used after unlocking and when the app returns to
    /// the foreground: if the connection is down (typically killed by
    /// iOS while backgrounded) and a stored password plus a configured
    /// host exist, connect again. Authentication then uses the stored
    /// password, and auth_ok re-attaches the visible window through the
    /// existing list/attach/replay flow. A deliberate user disconnect
    /// suppresses this until the next manual action.
    func autoConnectIfNeeded(host: String, port: Int) {
        guard !suppressAutoReconnect else { return }
        switch state {
        case .disconnected, .failed:
            break
        case .connecting, .awaitingAuth, .authenticated:
            return
        }
        guard hasStoredPassword,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        connect(host: host, port: port)
    }

    /// 「清除已儲存的密碼」: forget the Keychain password and drop the
    /// connection, returning to manual-entry mode.
    func clearStoredPassword() {
        KeychainHelper.deletePassword()
        hasStoredPassword = false
        disconnect()
    }

    private func teardownSocket() {
        receiveTask?.cancel()
        receiveTask = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        attachedIDs.removeAll()
        needsAuth = false
        authError = nil
        agentInfo = []
        pendingManualPassword = nil
        usedStoredPassword = false
        pendingCreateKind = nil
        pendingCreateSize = nil
        // A new connection starts from a clean slate for resizes (the
        // agent's ConPTY sizes are per-connection state) and for
        // history (a different agent may hold different transcripts).
        lastSentSizes.removeAll()
        for item in resizeWorkItems.values { item.cancel() }
        resizeWorkItems.removeAll()
        historyRecords = []
        historyContents = [:]
        historyLoadingIDs = []
        historySupported = nil
        historyRequestOutstanding = false
        historyTimeoutItem?.cancel()
        historyTimeoutItem = nil
        pendingWindowAlert = nil
        windowAlertDismissItem?.cancel()
        windowAlertDismissItem = nil
        recentWindowAlertKeys.removeAll()
    }

    private func receiveLoop() async {
        guard let socket else { return }
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                let data: Data
                switch message {
                case .data(let d):
                    data = d
                case .string(let string):
                    data = Data(string.utf8)
                @unknown default:
                    continue
                }
                await MainActor.run { [weak self] in
                    self?.handle(data)
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run { [weak self] in
                    self?.handleSocketClosed(failedSocket: socket, error: error)
                }
                return
            }
        }
    }

    private func handleSocketClosed(failedSocket: URLSessionWebSocketTask, error: Error) {
        // Ignore failures from a socket that has already been replaced by
        // a newer connection attempt.
        guard socket === failedSocket else { return }
        // The connection is gone: windows stay on screen with their last
        // content, but nothing is attached anymore and the next connection
        // must authenticate and attach again.
        receiveTask = nil
        socket = nil
        attachedIDs.removeAll()
        // The next connection must re-send terminal sizes: the agent
        // considers its ConPTY state gone with this socket.
        lastSentSizes.removeAll()
        for item in resizeWorkItems.values { item.cancel() }
        resizeWorkItems.removeAll()
        needsAuth = false
        // A banner about the dead connection's PC would be stale.
        pendingWindowAlert = nil
        windowAlertDismissItem?.cancel()
        windowAlertDismissItem = nil
        if state != .disconnected {
            state = .failed("連線中斷：\(error.localizedDescription)")
        }
    }

    // MARK: - Incoming messages

    private func handle(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any],
              let type = dict["type"] as? String
        else { return }

        switch type {
        case "auth_required":
            state = .awaitingAuth
            authError = nil
            if let stored = KeychainHelper.loadPassword() {
                // A stored password exists (a previous sign-in was
                // accepted): authenticate with it silently, no alert.
                usedStoredPassword = true
                hasStoredPassword = true
                needsAuth = false
                sendJSON(["type": "auth", "password": stored])
            } else {
                needsAuth = true
            }

        case "auth_ok":
            // A manually typed password just proved itself: it becomes
            // the stored one, replacing any previous entry.
            if let manual = pendingManualPassword {
                KeychainHelper.savePassword(manual)
                hasStoredPassword = true
                pendingManualPassword = nil
            }
            usedStoredPassword = false
            state = .authenticated
            needsAuth = false
            authError = nil
            if let agent = dict["agent"] as? [String: Any] {
                agentInfo = agent
                    .map { (key: $0.key, value: String(describing: $0.value)) }
                    .sorted { $0.key < $1.key }
            }
            requestSessions()
            // If windows from a previous connection are still on screen,
            // re-attach the visible one; its screen is cleared first and
            // the agent replays the scrollback, so it shows the latest
            // output including everything produced while we were away.
            if let active = activeWindow {
                attachWindow(active)
            }

        case "auth_failed":
            pendingManualPassword = nil
            if usedStoredPassword {
                // The stored password no longer works — it was most
                // likely changed on the PC. Forget it and fall back to
                // the manual alert instead of retrying it forever; a
                // successful manual entry overwrites the Keychain.
                usedStoredPassword = false
                KeychainHelper.deletePassword()
                hasStoredPassword = false
                authError = "已儲存的密碼不正確（可能已在電腦端更改），請重新輸入"
                needsAuth = true
            } else {
                authError = (dict["message"] as? String) ?? "密碼錯誤，請再試一次"
                needsAuth = true
            }

        case "sessions":
            let raw = dict["sessions"] as? [[String: Any]] ?? []
            let parsed = raw.compactMap(SessionInfo.init(json:))
            sessions = parsed.sorted { a, b in
                if a.isRunning != b.isRunning { return a.isRunning }
                return a.createdAt > b.createdAt
            }

        case "created":
            pendingCreateKind = nil
            if let raw = dict["session"] as? [String: Any],
               let info = SessionInfo(json: raw) {
                upsertSession(info)
                let window = openWindow(for: info, attach: false)
                // The creator of a session is attached automatically.
                attachedIDs.insert(window.id)
                activeWindowID = window.id
                // The agent spawned this ConPTY at the requested
                // size: record it as the agent-side size so
                // sendResize does not immediately re-report (and
                // reframe) the same geometry (1.3.5).
                if let size = pendingCreateSize {
                    lastSentSizes[window.id] = size
                }
            }
            pendingCreateSize = nil

        case "output":
            guard let sessionID = dict["sessionId"] as? String,
                  let text = dict["data"] as? String,
                  let window = windows.first(where: { $0.id == sessionID })
            else { return }
            window.feed(text: text)

        case "closed":
            guard let sessionID = dict["sessionId"] as? String else { return }
            if let index = sessions.firstIndex(where: { $0.id == sessionID }) {
                sessions[index].status = .closed
            }
            if let window = windows.first(where: { $0.id == sessionID }) {
                window.isClosed = true
            }
            attachedIDs.remove(sessionID)

        case "window_alert":
            // A process in a session's tree opened a visible window
            // on the PC desktop (agent 1.1.0's window watcher).
            if let alert = WindowAlert(json: dict) {
                handleWindowAlert(alert)
            }

        case "history", "history_list":
            // Response to `history_list`: the agent sends type
            // "history" with a "history" array (the alias and other
            // array keys are accepted defensively). An old agent never
            // sends this at all — see the timeout in requestHistory().
            historyRequestOutstanding = false
            historyTimeoutItem?.cancel()
            historyTimeoutItem = nil
            historySupported = true
            let raw = (dict["history"] as? [[String: Any]])
                ?? (dict["records"] as? [[String: Any]])
                ?? (dict["sessions"] as? [[String: Any]])
                ?? []
            historyRecords = raw.compactMap(HistoryRecord.init(json:))
                .sorted { $0.startedAt > $1.startedAt }

        case "history_data", "history_get":
            // Response to `history_get`: full transcript bytes, base64.
            if let id = dict["id"] as? String {
                historyLoadingIDs.remove(id)
                if let base64 = dict["data"] as? String,
                   let data = Data(base64Encoded: base64) {
                    historyContents[id] = data
                }
            }

        case "error":
            pendingCreateKind = nil
            pendingCreateSize = nil
            if historyRequestOutstanding {
                // An agent that answers unknown types with an error
                // (instead of ignoring them) predates the history
                // protocol.
                historyRequestOutstanding = false
                historyTimeoutItem?.cancel()
                historyTimeoutItem = nil
                if historySupported == nil { historySupported = false }
            }
            // A failed history_get leaves the detail view hanging;
            // clear its loading state so it can offer a retry. History
            // errors are not tied to a session (the agent sends them
            // without a sessionId); session errors leave history
            // fetches alone.
            if (dict["sessionId"] as? String)?.isEmpty ?? true {
                historyLoadingIDs.removeAll()
            }
            lastError = (dict["message"] as? String) ?? "agent 回報未知的錯誤"

        default:
            break
        }
    }

    /// A process in a session's tree opened a visible window on the
    /// PC desktop. Two displays, in parallel:
    ///   1. the global banner (pendingWindowAlert, rendered by
    ///      ContentView) — seen immediately, wherever the user is;
    ///   2. a local note appended to the tail of the source
    ///      session's terminal (SessionWindow.appendLocalNote) — so
    ///      it is still on record when the user returns to that
    ///      window later. The note is phone-side only and is never
    ///      sent to the agent.
    /// Alerts for the same session + process within the dedup window
    /// are dropped entirely (neither display repeats), so a flapping
    /// tool cannot wash the screen with banners.
    private func handleWindowAlert(_ alert: WindowAlert) {
        let key = "\(alert.sessionID)|\(alert.processName)"
        let now = Date()
        recentWindowAlertKeys = recentWindowAlertKeys.filter {
            now.timeIntervalSince($0.value) < Self.windowAlertDedupWindow
        }
        guard recentWindowAlertKeys[key] == nil else { return }
        recentWindowAlertKeys[key] = now

        pendingWindowAlert = alert
        windowAlertDismissItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            // Only clear if this alert is still the one on screen (a
            // newer alert may have replaced it and restarted the
            // timer; its own item owns the dismissal then).
            if self?.pendingWindowAlert?.id == alert.id {
                self?.pendingWindowAlert = nil
            }
        }
        windowAlertDismissItem = item
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.windowAlertBannerDuration,
            execute: item
        )

        if let window = windows.first(where: { $0.id == alert.sessionID }) {
            let time = alert.at.formatted(date: .omitted, time: .shortened)
            var note = "⚠️ [手機提示] \(alert.processName) 在電腦上開了視窗"
            if !alert.windowTitle.isEmpty {
                note += "：「\(alert.windowTitle)」"
            }
            note += "（\(time)）"
            window.appendLocalNote(note)
        }
    }

    /// Tap on the banner: dismiss it now instead of waiting for the
    /// auto-dismiss timer.
    func dismissWindowAlert() {
        windowAlertDismissItem?.cancel()
        windowAlertDismissItem = nil
        pendingWindowAlert = nil
    }

    private func upsertSession(_ info: SessionInfo) {
        if let index = sessions.firstIndex(where: { $0.id == info.id }) {
            sessions[index] = info
        } else {
            sessions.insert(info, at: 0)
        }
    }

    // MARK: - Outgoing messages

    private func sendJSON(_ dict: [String: Any]) {
        guard let socket,
              let data = try? JSONSerialization.data(withJSONObject: dict),
              let text = String(data: data, encoding: .utf8)
        else { return }
        socket.send(.string(text)) { [weak self] error in
            if let error {
                DispatchQueue.main.async {
                    self?.lastError = "傳送失敗：\(error.localizedDescription)"
                }
            }
        }
    }

    /// Send a manually typed password for this connection. If the agent
    /// accepts it, it becomes the stored Keychain password (auth_ok).
    func submitPassword(_ password: String) {
        authError = nil
        suppressAutoReconnect = false
        pendingManualPassword = password
        usedStoredPassword = false
        sendJSON(["type": "auth", "password": password])
    }

    func requestSessions() {
        guard isAuthenticated else { return }
        sendJSON(["type": "list"])
    }

    /// Ask the agent for the finished sessions' transcript metadata.
    /// An agent without the history protocol ignores the unknown
    /// message type (PROTOCOL.md) and never answers, so a timeout
    /// marks it unsupported and the history tab explains instead of
    /// spinning forever.
    func requestHistory() {
        guard isAuthenticated else { return }
        historyRequestOutstanding = true
        sendJSON(["type": "history_list"])
        historyTimeoutItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.historyRequestOutstanding else { return }
            self.historyRequestOutstanding = false
            if self.historySupported == nil {
                self.historySupported = false
            }
        }
        historyTimeoutItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: item)
    }

    /// Fetch one transcript's full bytes (the answer arrives as
    /// `history_data` and lands in historyContents).
    func fetchHistoryContent(id: String) {
        if historyContents[id] != nil || historyLoadingIDs.contains(id) { return }
        guard isAuthenticated else { return }
        historyLoadingIDs.insert(id)
        sendJSON(["type": "history_get", "id": id])
    }

    /// The shell kind whose `create` request is still waiting for the
    /// agent's `created` / `error` reply. Drives the spinner on the
    /// new-window entry points and blocks duplicate create taps.
    @Published private(set) var pendingCreateKind: ShellKind?

    /// The size the in-flight `create` request asked the agent to
    /// spawn at. When the `created` reply lands, this becomes the
    /// session's recorded agent-side size (see sendResize): the
    /// ConPTY already HAS this size, so the first layout-driven
    /// resize report only needs forwarding if the view's cols
    /// genuinely differ from it (1.3.5).
    private var pendingCreateSize: (cols: Int, rows: Int)?

    func createSession(kind: ShellKind) {
        guard isAuthenticated, pendingCreateKind == nil else { return }
        pendingCreateKind = kind
        let cols = activeWindow?.lastCols ?? 80
        let rows = activeWindow?.lastRows ?? 24
        pendingCreateSize = (cols: cols, rows: rows)
        sendJSON(["type": "create", "shell": kind.rawValue, "cols": cols, "rows": rows])
    }

    // MARK: - Windows

    /// Open (or focus) the terminal window for a session, and enter
    /// it (the terminal tab leaves the grid and shows this window).
    @discardableResult
    func openWindow(for info: SessionInfo, attach: Bool = true) -> SessionWindow {
        if let existing = windows.first(where: { $0.id == info.id }) {
            activeWindowID = existing.id
            enteredWindowID = existing.id
            if attach { attachWindow(existing) }
            return existing
        }
        let window = SessionWindow(session: info)
        wireInputSender(window)
        windows.append(window)
        activeWindowID = window.id
        enteredWindowID = window.id
        if attach { attachWindow(window) }
        return window
    }

    /// Make a window the visible one, attaching it first if this
    /// connection has not attached it yet.
    func activate(_ window: SessionWindow) {
        activeWindowID = window.id
        enteredWindowID = window.id
        attachWindow(window)
    }

    /// Back to the terminal tab's window grid. The windows themselves
    /// stay open and keep running on the PC.
    func exitToGrid() {
        enteredWindowID = nil
    }

    /// Dismiss the terminal keyboard, whichever window holds it
    /// (1.3.3). Driven directly by navigation state: TerminalTabView
    /// calls this when enteredWindowID becomes nil (back to the
    /// grid) and ContentView when the selected tab leaves the
    /// terminal tab. Only one terminal view can be first responder,
    /// so asking every window is exact, not approximate.
    func dismissTerminalKeyboard() {
        for window in windows {
            window.dismissKeyboard()
        }
    }

    /// The window currently entered from the grid, if it still exists.
    var enteredWindow: SessionWindow? {
        windows.first { $0.id == enteredWindowID }
    }

    /// Attach this connection to a session. The agent answers with the
    /// scrollback replay followed by live output (see PROTOCOL.md).
    func attachWindow(_ window: SessionWindow) {
        guard isAuthenticated, window.session.isRunning else { return }
        guard !attachedIDs.contains(window.id) else { return }
        attachedIDs.insert(window.id)
        if window.hasReceivedOutput {
            // Stale content from a previous connection: clear so the
            // replay replaces it instead of appending a duplicate.
            window.clearScreen()
        }
        sendJSON(["type": "attach", "sessionId": window.id])
    }

    /// Close a window in the app. For a running session this also asks
    /// the agent to end the session. Closing the entered window
    /// returns the terminal tab to the grid.
    func closeWindow(_ window: SessionWindow) {
        if window.session.isRunning, isAuthenticated {
            sendJSON(["type": "close", "sessionId": window.id])
        }
        attachedIDs.remove(window.id)
        lastSentSizes.removeValue(forKey: window.id)
        resizeWorkItems[window.id]?.cancel()
        resizeWorkItems.removeValue(forKey: window.id)
        windows.removeAll { $0.id == window.id }
        if activeWindowID == window.id {
            activeWindowID = windows.last?.id
        }
        if enteredWindowID == window.id {
            enteredWindowID = nil
        }
        requestSessions()
    }

    func sendInput(sessionID: String, bytes: ArraySlice<UInt8>) {
        guard isAuthenticated else { return }
        let text = String(decoding: bytes, as: UTF8.self)
        sendJSON(["type": "input", "sessionId": sessionID, "data": text])
    }

    func sendInput(sessionID: String, text: String) {
        guard isAuthenticated else { return }
        sendJSON(["type": "input", "sessionId": sessionID, "data": text])
    }

    /// Route a window's line-mode input (SessionWindow) to its session.
    private func wireInputSender(_ window: SessionWindow) {
        let sessionID = window.id
        window.inputSender = { [weak self] text in
            self?.sendInput(sessionID: sessionID, text: text)
        }
    }

    /// The size the agent currently has for each session: seeded
    /// with the spawn size at `created`, then updated by every size
    /// actually forwarded (see sendResize — since 1.3.5 only the
    /// first report per connection and cols changes are forwarded).
    /// Plus the pending coalescing work items.
    private var lastSentSizes: [String: (cols: Int, rows: Int)] = [:]
    private var resizeWorkItems: [String: DispatchWorkItem] = [:]

    /// Forward a terminal size to the agent — COALESCED (1.3.0),
    /// COLS-ONLY (1.3.5).
    ///
    /// SwiftTerm reports a new size for every layout pass, and a
    /// keyboard show/hide animation sweeps the height through dozens
    /// of intermediate row counts. Forwarding each one makes the
    /// agent resize the ConPTY each time, and conhost repaints its
    /// (top-anchored) viewport on every resize while the local buffer
    /// reflows bottom-anchored — during the storm the two models
    /// disagree and scrollback lines pulled into the viewport are
    /// overwritten by repaints, which is how whole screens of earlier
    /// output (the banner, an `ipconfig`) vanished in 1.2.0.
    ///
    /// 1.3.0's coalescing fixed the storm but still forwarded one
    /// resize per SETTLED size change — and one is enough: EVERY
    /// ResizePseudoConsole makes conhost reframe and re-emit its
    /// whole viewport, and the reframe lands in the phone's
    /// scrollback as a fresh copy of everything on screen so far
    /// (the previous screen, blank rows and all, is pushed up and
    /// the re-emitted viewport is printed below it). In 1.3.4 the
    /// user scrolled up after a few commands and found the session
    /// repeated once per resize — banner, banner+netstat,
    /// banner+netstat+ipconfig — each copy separated by a screenful
    /// of black. The resizes were all ROWS changes: entering a
    /// window (top bar + status strip shrink the terminal area),
    /// and the keyboard opening/closing around every command.
    ///
    /// So rows are no longer forwarded at all. The agent's ConPTY
    /// is told a size once — the spawn size recorded at `created`,
    /// or the first report on a fresh connection — and after that
    /// only a COLS change is forwarded (with the then-current
    /// rows), because cols are what decide how future output
    /// wraps. Rows are a purely local viewport concern: SwiftTerm
    /// resizes its own buffer on every layout pass, losslessly,
    /// and cmd / PowerShell line shells do not page output on the
    /// PTY's row count. A full-screen TUI would see the row count
    /// from attach time instead of the live one — an accepted
    /// trade-off for line shells, which are all this app drives.
    /// The local view still resizes itself immediately on every
    /// layout pass, so nothing on screen waits for the debounce.
    func sendResize(sessionID: String, cols: Int, rows: Int) {
        if let window = windows.first(where: { $0.id == sessionID }) {
            window.lastCols = cols
            window.lastRows = rows
        }
        guard isAuthenticated, attachedIDs.contains(sessionID) else { return }
        resizeWorkItems[sessionID]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // 1.3.5: once the agent has a size for this session,
            // only a cols change justifies another ConPTY resize
            // (and its reframe). A rows-only report — keyboard,
            // status strip, top bar — is dropped here.
            if let sent = self.lastSentSizes[sessionID],
               sent.cols == cols {
                return
            }
            guard self.isAuthenticated,
                  self.attachedIDs.contains(sessionID)
            else { return }
            self.lastSentSizes[sessionID] = (cols: cols, rows: rows)
            self.sendJSON([
                "type": "resize",
                "sessionId": sessionID,
                "cols": cols,
                "rows": rows,
            ])
        }
        resizeWorkItems[sessionID] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }
}
