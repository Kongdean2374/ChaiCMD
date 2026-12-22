import SwiftUI

/// History tab: every session the agent knows about. Running sessions
/// can be re-attached (the agent replays their scrollback, so you see
/// the latest progress even after force-quitting the app); closed
/// sessions are read-only history.
struct HistoryView: View {
    @ObservedObject var client: AgentClient
    @Binding var selectedTab: AppTab

    var body: some View {
        NavigationStack {
            Group {
                if !client.isAuthenticated {
                    ContentUnavailableView(
                        "尚未連線",
                        systemImage: "network.slash",
                        description: Text("連線並完成驗證後，這裡會列出電腦上的所有工作階段。")
                    )
                } else if client.sessions.isEmpty {
                    ContentUnavailableView(
                        "沒有工作階段",
                        systemImage: "terminal",
                        description: Text("到「終端機」頁建立第一個視窗。")
                    )
                } else {
                    List(client.sessions) { session in
                        row(for: session)
                    }
                    .refreshable { client.requestSessions() }
                }
            }
            .navigationTitle("歷史")
            .toolbar {
                if client.isAuthenticated {
                    Button {
                        client.requestSessions()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .onAppear {
            if client.isAuthenticated {
                client.requestSessions()
            }
        }
    }

    @ViewBuilder
    private func row(for session: SessionInfo) -> some View {
        if session.isRunning {
            Button {
                client.openWindow(for: session)
                selectedTab = .terminal
            } label: {
                rowContent(for: session)
            }
            .buttonStyle(.plain)
        } else {
            rowContent(for: session)
                .opacity(0.55)
        }
    }

    private func rowContent(for session: SessionInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: session.shell.isAdmin ? "lock.shield" : "terminal")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.shell.label)
                    .font(.system(.body, design: .monospaced))
                Text(session.createdAtText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(session.isRunning ? "執行中" : "已結束")
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(session.isRunning ? Color.green.opacity(0.25) : Color.gray.opacity(0.25))
                .clipShape(Capsule())
                .foregroundStyle(session.isRunning ? .green : .secondary)
            if session.isRunning {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
    }
}
