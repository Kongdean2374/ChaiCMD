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
/// The password is only ever held in the password alert's text field and
/// sent once per connection. It is never written to UserDefaults, the
/// Keychain, or anywhere else; every new connection asks again.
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
    /// Flattened agent info from auth_ok (e.g. name / version / hostname).
    @Published var agentInfo: [(key: String, value: String)] = []
    @Published var lastError: String?

    private var urlSession: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    /// Sessions this connection is attached to. Reset on every disconnect:
    /// a new connection must attach again (and gets the scrollback replay).
    private var attachedIDs: Set<String> = []

    var isAuthenticated: Bool { state == .authenticated }

    var activeWindow: SessionWindow? {
        windows.first { $0.id == activeWindowID }
    }

    // MARK: - Connection lifecycle

    func connect(host: String, port: Int) {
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
        teardownSocket()
        state = .disconnected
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
        needsAuth = false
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
            needsAuth = true

        case "auth_ok":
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
            authError = (dict["message"] as? String) ?? "密碼錯誤，請再試一次"
            needsAuth = true

        case "sessions":
            let raw = dict["sessions"] as? [[String: Any]] ?? []
            let parsed = raw.compactMap(SessionInfo.init(json:))
            sessions = parsed.sorted { a, b in
                if a.isRunning != b.isRunning { return a.isRunning }
                return a.createdAt > b.createdAt
            }

        case "created":
            if let raw = dict["session"] as? [String: Any],
               let info = SessionInfo(json: raw) {
                upsertSession(info)
                let window = openWindow(for: info, attach: false)
                // The creator of a session is attached automatically.
                attachedIDs.insert(window.id)
                activeWindowID = window.id
            }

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

        case "error":
            lastError = (dict["message"] as? String) ?? "agent 回報未知的錯誤"

        default:
            break
        }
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

    /// Send the password once for this connection. It is not stored.
    func submitPassword(_ password: String) {
        authError = nil
        sendJSON(["type": "auth", "password": password])
    }

    func requestSessions() {
        guard isAuthenticated else { return }
        sendJSON(["type": "list"])
    }

    func createSession(kind: ShellKind) {
        guard isAuthenticated else { return }
        let cols = activeWindow?.lastCols ?? 80
        let rows = activeWindow?.lastRows ?? 24
        sendJSON(["type": "create", "shell": kind.rawValue, "cols": cols, "rows": rows])
    }

    // MARK: - Windows

    /// Open (or focus) the terminal window for a session.
    @discardableResult
    func openWindow(for info: SessionInfo, attach: Bool = true) -> SessionWindow {
        if let existing = windows.first(where: { $0.id == info.id }) {
            activeWindowID = existing.id
            if attach { attachWindow(existing) }
            return existing
        }
        let window = SessionWindow(session: info)
        wireInputSender(window)
        windows.append(window)
        activeWindowID = window.id
        if attach { attachWindow(window) }
        return window
    }

    /// Make a window the visible one, attaching it first if this
    /// connection has not attached it yet.
    func activate(_ window: SessionWindow) {
        activeWindowID = window.id
        attachWindow(window)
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
    /// the agent to end the session.
    func closeWindow(_ window: SessionWindow) {
        if window.session.isRunning, isAuthenticated {
            sendJSON(["type": "close", "sessionId": window.id])
        }
        attachedIDs.remove(window.id)
        windows.removeAll { $0.id == window.id }
        if activeWindowID == window.id {
            activeWindowID = windows.last?.id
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

    func sendResize(sessionID: String, cols: Int, rows: Int) {
        if let window = windows.first(where: { $0.id == sessionID }) {
            window.lastCols = cols
            window.lastRows = rows
        }
        guard isAuthenticated, attachedIDs.contains(sessionID) else { return }
        sendJSON(["type": "resize", "sessionId": sessionID, "cols": cols, "rows": rows])
    }
}
