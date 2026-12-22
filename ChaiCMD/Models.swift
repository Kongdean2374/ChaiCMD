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
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }
}
