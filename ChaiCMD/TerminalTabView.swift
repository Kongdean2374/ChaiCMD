import SwiftUI

/// Terminal tab (1.3.0): a window grid over a live terminal stack.
///
/// The tab has two faces:
/// - The GRID (default): cards for every open window — the agent's
///   session list is the single source of truth, filtered to sessions
///   that are running or still have a local window. A card shows the
///   shell, start time, running/closed state and a live text preview
///   of the window's latest output. The + in the header creates a new
///   window. The empty state appears ONLY when no window is open.
/// - The ENTERED window: a full-screen live terminal (live input —
///   typing appears right after the prompt, like a real CMD window)
///   with a slim top bar to go back to the grid or close the window.
///
/// The terminal views for ALL open windows stay mounted at all times
/// underneath the grid (invisible and untouchable there). This is
/// load-bearing: the agent replays a session's scrollback only once
/// per connection, so a dismantled view could not be rebuilt by
/// re-attaching — keeping the views mounted (and SessionWindow's
/// local buffer as a second line of defence) is what makes window
/// switching lossless.
struct TerminalTabView: View {
    @ObservedObject var client: AgentClient
    @Binding var selectedTab: AppTab

    /// Multi-line paste awaiting the user's confirmation, and the
    /// window it belongs to (captured alongside, since the entered
    /// window could change while the alert is up).
    @State private var pendingMultiLine: [String] = []
    @State private var pendingMultiLineWindow: SessionWindow?
    @State private var showMultiLineConfirm = false

    /// The window whose 選取文字 page is open (1.3.2), if any.
    @State private var textSelectionWindow: SessionWindow?

    var body: some View {
        Group {
            if client.isAuthenticated {
                layeredContent
            } else {
                notConnected
            }
        }
        .background(Color.black)
        // 1.3.3: leaving the entered window for the grid dismisses
        // the keyboard HERE, driven by the navigation change itself.
        // (The wrapper's isActive below also flips false and its
        // updateUIView resigns as a backstop, but the dismissal must
        // not depend on an update pass happening.)
        .onChange(of: client.enteredWindowID) { _, newValue in
            if newValue == nil {
                client.dismissTerminalKeyboard()
            }
        }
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
        .sheet(item: $textSelectionWindow) { window in
            WindowTextView(window: window)
        }
    }

    // MARK: - Layered content

    private var layeredContent: some View {
        ZStack {
            terminalStack
            if client.enteredWindowID == nil {
                gridView
            }
        }
    }

    /// The live terminal area. Always mounted while authenticated —
    /// even while the grid covers it — so no TerminalView is ever
    /// dismantled by switching between the grid and a window.
    private var terminalStack: some View {
        VStack(spacing: 0) {
            if let entered = client.enteredWindow {
                enteredTopBar(for: entered)
                WindowStatusStrip(window: entered)
            }
            ZStack {
                ForEach(client.windows) { window in
                    TerminalViewWrapper(
                        window: window,
                        client: client,
                        // 1.3.3: isActive means "this window owns
                        // the keyboard": it is the ENTERED window
                        // (enteredWindowID, not activeWindowID) and
                        // the terminal tab is the selected one. Up
                        // to 1.3.2 this used activeWindowID, which
                        // exitToGrid() never clears — so isActive
                        // stayed true under the grid, the wrapper's
                        // resign branch in updateUIView was
                        // unreachable, and the keyboard (a
                        // window-level surface) stayed up over the
                        // grid with nothing able to dismiss it. The
                        // opacity/hit-testing below still key off
                        // activeWindowID: which window is VISIBLE
                        // in the stack is a separate question from
                        // which one may hold the keyboard.
                        isActive: selectedTab == .terminal
                            && window.id == client.enteredWindowID
                    ) { win, lines in
                        pendingMultiLine = lines
                        pendingMultiLineWindow = win
                        showMultiLineConfirm = true
                    }
                    .opacity(window.id == client.activeWindowID ? 1 : 0)
                    .allowsHitTesting(window.id == client.activeWindowID)
                }
            }
        }
        .background(Color.black)
    }

    private func enteredTopBar(for window: SessionWindow) -> some View {
        HStack(spacing: 12) {
            Button {
                client.exitToGrid()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                    Text("視窗")
                }
                .font(.body)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            Spacer()
            HStack(spacing: 8) {
                Text(window.session.shell.label)
                    .font(.system(.subheadline, design: .monospaced))
                    .foregroundStyle(.white)
                if window.isClosed {
                    Text("已結束")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.25))
                        .clipShape(Capsule())
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button {
                textSelectionWindow = window
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "text.selection")
                    Text("選取文字")
                }
                .font(.subheadline)
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
            Button {
                client.closeWindow(window)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.gray)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.08))
    }

    // MARK: - Grid

    /// Sessions shown as cards: running ones, plus closed ones that
    /// still have a local window open. (Closed sessions without a
    /// window belong to the History tab's transcripts.)
    private var gridSessions: [SessionInfo] {
        client.sessions.filter { session in
            session.isRunning || client.windows.contains { $0.id == session.id }
        }
    }

    private var gridView: some View {
        VStack(spacing: 0) {
            HStack {
                Text("終端機")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                if let pending = client.pendingCreateKind {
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
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if gridSessions.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: 12),
                            GridItem(.flexible(), spacing: 12),
                        ],
                        spacing: 12
                    ) {
                        ForEach(gridSessions) { session in
                            WindowCard(
                                session: session,
                                window: client.windows.first { $0.id == session.id },
                                client: client
                            )
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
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
                .font(.title)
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

/// One window's card in the grid. The live preview lives in its own
/// subview so it can observe the SessionWindow when one exists.
private struct WindowCard: View {
    let session: SessionInfo
    let window: SessionWindow?
    @ObservedObject var client: AgentClient

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.caption)
                    .foregroundStyle(.gray)
                Text(session.shell.label)
                    .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                if let window {
                    Button {
                        client.closeWindow(window)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2)
                            .foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(session.createdAtText)
                .font(.caption2)
                .foregroundStyle(.gray)
            statusBadge
            preview
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.09))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onTapGesture {
            client.openWindow(for: session)
        }
    }

    private var statusBadge: some View {
        let running = window.map { !$0.isClosed } ?? session.isRunning
        return Text(running ? "執行中" : "已結束")
            .font(.caption2)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(running ? Color.green.opacity(0.22) : Color.gray.opacity(0.25))
            .clipShape(Capsule())
            .foregroundStyle(running ? .green : .gray)
    }

    @ViewBuilder
    private var preview: some View {
        if let window {
            WindowPreview(window: window)
        } else {
            Text("點按開啟")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.gray)
        }
    }
}

/// A card's live text preview: the last few non-empty output lines,
/// ANSI escapes stripped, following the window's output as it arrives.
private struct WindowPreview: View {
    @ObservedObject var window: SessionWindow

    var body: some View {
        let lines = window.previewLines
        if lines.isEmpty {
            Text(window.isClosed ? "（無文字紀錄）" : "尚無輸出")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.gray)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Color(white: 0.75))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
    }
}

/// The slim status strip under the entered window's top bar: the
/// multi-line paste queue progress while a queue runs, otherwise a
/// 「等待回應…」 spinner between a submitted line and the first
/// output chunk. Renders nothing when neither applies.
private struct WindowStatusStrip: View {
    @ObservedObject var window: SessionWindow

    var body: some View {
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
    }
}
