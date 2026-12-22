import SwiftUI

/// Terminal tab: a black CMD window with a chip bar for switching
/// between open windows and a menu to create new ones.
struct TerminalTabView: View {
    @ObservedObject var client: AgentClient
    @Binding var selectedTab: AppTab

    var body: some View {
        Group {
            if client.isAuthenticated {
                terminalContent
            } else {
                notConnected
            }
        }
        .background(Color.black)
    }

    // MARK: - Connected

    private var terminalContent: some View {
        VStack(spacing: 0) {
            windowBar
            Divider().background(Color.white.opacity(0.2))
            if client.windows.isEmpty {
                emptyState
            } else {
                ZStack {
                    ForEach(client.windows) { window in
                        TerminalViewWrapper(
                            window: window,
                            client: client,
                            isActive: window.id == client.activeWindowID
                        )
                        .opacity(window.id == client.activeWindowID ? 1 : 0)
                        .allowsHitTesting(window.id == client.activeWindowID)
                    }
                }
            }
        }
    }

    private var windowBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(client.windows) { window in
                        chip(for: window)
                    }
                }
                .padding(.vertical, 6)
            }
            newWindowMenu
        }
        .padding(.horizontal, 10)
        .background(Color(white: 0.08))
    }

    private func chip(for window: SessionWindow) -> some View {
        let isActive = window.id == client.activeWindowID
        return HStack(spacing: 6) {
            Text(window.session.shell.label)
                .font(.system(.caption, design: .monospaced))
                .onTapGesture { client.activate(window) }
            if window.isClosed {
                Text("已結束")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            Button {
                client.closeWindow(window)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(isActive ? Color.white.opacity(0.22) : Color.white.opacity(0.08))
        .clipShape(Capsule())
        .foregroundStyle(.white)
    }

    private var newWindowMenu: some View {
        Menu {
            ForEach(ShellKind.allCases) { kind in
                Button {
                    client.createSession(kind: kind)
                } label: {
                    Label(kind.label, systemImage: kind.isAdmin ? "lock.shield" : "terminal")
                }
            }
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.title3)
                .foregroundStyle(.white)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "terminal")
                .font(.system(size: 44))
                .foregroundStyle(.gray)
            Text("還沒有開啟的視窗")
                .foregroundStyle(.gray)
            Menu {
                ForEach(ShellKind.allCases) { kind in
                    Button {
                        client.createSession(kind: kind)
                    } label: {
                        Label(kind.label, systemImage: kind.isAdmin ? "lock.shield" : "terminal")
                    }
                }
            } label: {
                Text("建立新視窗")
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.15))
                    .clipShape(Capsule())
                    .foregroundStyle(.white)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Not connected

    private var notConnected: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "terminal")
                .font(.system(size: 44))
                .foregroundStyle(.gray)
            Text(client.state == .connecting || client.state == .awaitingAuth
                 ? "連線中…"
                 : "尚未連線")
                .foregroundStyle(.gray)
            Text("先到「連線」頁連上你的電腦並完成驗證，\n這裡就會變成電腦上的 CMD 視窗。")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.gray)
            Button("前往連線頁") {
                selectedTab = .connection
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(Color.white.opacity(0.15))
            .clipShape(Capsule())
            .foregroundStyle(.white)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
