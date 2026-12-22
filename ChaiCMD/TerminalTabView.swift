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
            if let pending = client.pendingCreateKind {
                // A create request is in flight: spin here and take the
                // menu away until `created` / `error` comes back.
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(pending.label)
                        .font(.caption)
                        .foregroundStyle(.white)
                }
            } else {
                newWindowMenu
            }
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
                    Label(kind.label, systemImage: "terminal")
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
            if let pending = client.pendingCreateKind {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text("正在建立 \(pending.label)…")
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            } else {
                Menu {
                    ForEach(ShellKind.allCases) { kind in
                        Button {
                            client.createSession(kind: kind)
                        } label: {
                            Label(kind.label, systemImage: "terminal")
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
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Not connected

    private var notConnected: some View {
        let isBusy = client.state == .connecting || client.state == .awaitingAuth
        return VStack(spacing: 16) {
            Spacer()
            Image(systemName: "terminal")
                .font(.system(size: 44))
                .foregroundStyle(.gray)
            if isBusy {
                ProgressView()
                    .controlSize(.regular)
                    .tint(.gray)
            }
            Text(isBusy ? "連線中…" : "尚未連線")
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

/// The area under the terminal for one window: a status bar (the
/// multi-line queue progress while a queue is running, otherwise a
/// 「等待回應…」 spinner after a sent line until output returns) and
/// the line-mode command editor. Observes the window so the status
/// updates live.
private struct WindowInputArea: View {
    @ObservedObject var window: SessionWindow
    var onNeedsConfirmation: ([String]) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if window.isQueueActive {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.yellow)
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
            } else if window.isAwaitingResponse {
                // A single line went out and no output has come back
                // yet: spin until the first chunk arrives.
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.gray)
                    Text("等待回應…")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.gray)
                    Spacer()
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
