import Foundation

/// The four shell flavours the PC agent can spawn.
/// Raw values are the wire values defined in PROTOCOL.md.
enum ShellKind: String, CaseIterable, Identifiable {
    case cmd
    case powershell
    case cmdAdmin = "cmd_admin"
    case powershellAdmin = "powershell_admin"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cmd: return "CMD"
        case .powershell: return "PowerShell"
        case .cmdAdmin: return "CMD（管理員）"
        case .powershellAdmin: return "PowerShell（管理員）"
        }
    }

    var isAdmin: Bool { self == .cmdAdmin || self == .powershellAdmin }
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
              let shell = ShellKind(rawValue: shellRaw)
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
