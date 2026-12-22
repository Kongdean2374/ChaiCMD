import Foundation

/// The two shell flavours the app can spawn. Since 1.2.0 there is no
/// separate admin variant: the agent always starts shells with its own
/// token (when the agent runs elevated, the shells are elevated too),
/// so the only choice is CMD vs PowerShell. Raw values are the wire
/// values the app sends in `create` (see PROTOCOL.md).
enum ShellKind: String, CaseIterable, Identifiable {
    case cmd
    case powershell

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cmd: return "CMD"
        case .powershell: return "PowerShell"
        }
    }

    /// Parse a shell value reported by the agent. Sessions created by
    /// older app versions may still carry the legacy `cmd_admin` /
    /// `powershell_admin` values; they are the same shells now, so they
    /// fold onto the two current kinds instead of failing to parse.
    init?(wireValue: String) {
        switch wireValue {
        case "cmd", "cmd_admin":
            self = .cmd
        case "powershell", "powershell_admin":
            self = .powershell
        default:
            return nil
        }
    }
}

enum SessionStatus: String {
    case running
    case closed
}

/// One CMD/PowerShell session living on the PC agent.
struct SessionInfo: Identifiable, Equatable {
    let id: String
    let shell: ShellKind
    let createdAt: Date
    var status: SessionStatus

    var isRunning: Bool { status == .running }

    var createdAtText: String {
        createdAt.formatted(date: .abbreviated, time: .shortened)
    }

    /// Build from the JSON session object defined in PROTOCOL.md.
    init?(json: [String: Any]) {
        guard let id = json["id"] as? String,
              let shellRaw = json["shell"] as? String,
              let shell = ShellKind(wireValue: shellRaw)
        else { return nil }
        self.id = id
        self.shell = shell
        if let created = json["createdAt"] as? String {
            self.createdAt = SessionInfo.parseISO8601(created) ?? Date()
        } else {
            self.createdAt = Date()
        }
        let statusRaw = json["status"] as? String ?? "running"
        self.status = SessionStatus(rawValue: statusRaw) ?? .running
    }

    init(id: String, shell: ShellKind, createdAt: Date, status: SessionStatus) {
        self.id = id
        self.shell = shell
        self.createdAt = createdAt
        self.status = status
    }

    private static func parseISO8601(_ string: String) -> Date? {
        ISO8601Parser.parse(string)
    }
}

/// Shared ISO 8601 parser for agent timestamps (with or without
/// fractional seconds).
enum ISO8601Parser {
    static func parse(_ string: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}

/// One finished session's transcript metadata, as reported by the
/// agent's `history_list` (see AgentClient). The transcript bytes
/// themselves live on the PC and are fetched per record with
/// `history_get`.
struct HistoryRecord: Identifiable, Equatable {
    let id: String
    let shell: ShellKind
    let startedAt: Date
    let endedAt: Date
    /// Size of the stored transcript, in bytes.
    let byteCount: Int
    let exitCode: Int?

    var startedAtText: String {
        startedAt.formatted(date: .abbreviated, time: .shortened)
    }

    var durationText: String {
        let seconds = max(0, endedAt.timeIntervalSince(startedAt))
        if seconds < 60 { return "\(Int(seconds)) 秒" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分鐘" }
        let hours = Int(seconds / 3600)
        let minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
        return minutes > 0 ? "\(hours) 小時 \(minutes) 分" : "\(hours) 小時"
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file)
    }

    /// Build from one element of the `history` array (TranscriptMeta in
    /// the agent): id / shell / startedAt / endedAt / bytes / exitCode.
    init?(json: [String: Any]) {
        guard let id = json["id"] as? String,
              let shellRaw = json["shell"] as? String,
              let shell = ShellKind(wireValue: shellRaw)
        else { return nil }
        self.id = id
        self.shell = shell
        self.startedAt = (json["startedAt"] as? String)
            .flatMap(ISO8601Parser.parse) ?? Date()
        self.endedAt = (json["endedAt"] as? String)
            .flatMap(ISO8601Parser.parse) ?? self.startedAt
        self.byteCount = (json["bytes"] as? NSNumber)?.intValue ?? 0
        self.exitCode = (json["exitCode"] as? NSNumber)?.intValue
    }
}

/// A desktop-window alert pushed by the agent (`window_alert`,
/// agent 1.1.0): a process in a session's process tree opened a
/// visible window on the PC desktop — for example a tool run inside
/// the CMD window that spawns its own console with `start`. That
/// window lives on the PC's screen; the phone can neither see nor
/// control it, so the alert is how the user learns it happened.
/// AgentClient shows it as a banner and notes it in the session's
/// terminal.
struct WindowAlert: Identifiable, Equatable {
    let id = UUID()
    let sessionID: String
    let processName: String
    let windowTitle: String
    let at: Date

    /// Build from the `window_alert` message defined in PROTOCOL.md
    /// (fields as sent by agent/server.go's NotifyWindowAlert).
    init?(json: [String: Any]) {
        guard let sessionID = json["sessionId"] as? String else { return nil }
        self.sessionID = sessionID
        self.processName = (json["processName"] as? String) ?? ""
        self.windowTitle = (json["windowTitle"] as? String) ?? ""
        self.at = (json["at"] as? String).flatMap(ISO8601Parser.parse) ?? Date()
    }

    init(sessionID: String, processName: String, windowTitle: String, at: Date) {
        self.sessionID = sessionID
        self.processName = processName
        self.windowTitle = windowTitle
        self.at = at
    }
}

/// Remove ANSI escape sequences (CSI, OSC, and stray ESC pairs) from
/// terminal output, for plain-text contexts: grid-card previews and
/// the history "copy full text" action. Rendering always uses the
/// raw bytes; this is only for text extraction.
func stripANSIEscapes(_ text: String) -> String {
    var result = text
    // CSI: ESC [ params intermediates final
    result = result.replacingOccurrences(
        of: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]",
        with: "",
        options: .regularExpression
    )
    // OSC: ESC ] ... terminated by BEL or ESC \
    result = result.replacingOccurrences(
        of: "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)",
        with: "",
        options: .regularExpression
    )
    // Any remaining lone ESC characters.
    result = result.replacingOccurrences(of: "\u{1B}", with: "")
    return result
}
