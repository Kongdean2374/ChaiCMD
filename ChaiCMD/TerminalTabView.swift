import SwiftUI

/// Terminal tab: a black CMD window with a chip bar for switching
/// between open windows and a menu to create new ones.
///
/// Since 1.1.0 the terminal itself is display-only; underneath it sits
/// the line-mode command editor (WindowInputArea) where commands are
/// composed locally and sent on Return.
struct TerminalTabView: View {
    @ObservedObject var client: AgentClient
    @Binding var selectedTab: AppTab

    /// Multi-line draft awaiting the user's confirmation, and the window
    /// it belongs to (the active window could change while the alert is
    /// up, so it is captured alongside).
    @State private var pendingMultiLine: [String] = []
    @State private var pendingMultiLineWindow: SessionWindow?
    @State private var showMultiLineConfirm = false

    var body: some View {
        Group {
            if client.isAuthenticated {
                terminalContent
            } else {
                notConnected
            }
        }
        .background(Color.black)
        .alert("逐行送出多行指令？", isPresented: $showMultiLineConfirm) {
            Button("取消", role: .cancel) {
                pendingMultiLine = []
                pendingMultiLineWindow = nil
            }
            Button("逐行送出") {
                pendingMultiLineWindow?.confirmQueue(pendingMultiLine)
                pendingMultiLine = []
                pendingMultiLineWindow = nil
            }
        } message: {
            Text("即將逐行送出 \(pendingMultiLine.count) 行指令：送出一行後，會等電腦跑完、出現提示字元才送下一行。這個確認只在手機端出現，電腦端不會有任何提示。")
        }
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
                if let active = client.activeWindow {
                    WindowInputArea(window: active) { lines in
                        pendingMultiLine = lines
                        pendingMultiLineWindow = active
                        showMultiLineConfirm = true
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

/// The area under the terminal for one window: the multi-line queue
/// status bar (only while a queue is running) and the line-mode command
/// editor. Observes the window so queue progress updates live.
private struct WindowInputArea: View {
    @ObservedObject var window: SessionWindow
    var onNeedsConfirmation: ([String]) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if window.isQueueActive {
                HStack(spacing: 8) {
                    Text(window.queueProgressText ?? "逐行送出中…")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.yellow)
                    Spacer()
                    Button("停止排隊") {
                        window.cancelQueue()
                    }
                    .font(.caption)
                    .foregroundStyle(.red)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color(white: 0.12))
            }
            Divider().background(Color.white.opacity(0.2))
            CommandInputView(window: window, onNeedsConfirmation: onNeedsConfirmation)
        }
    }
}
