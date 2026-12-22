import SwiftUI

enum AppTab: Hashable {
    case terminal
    case history
    case connection
}

struct ContentView: View {
    @StateObject private var client = AgentClient()
    @StateObject private var lock = AppLockManager()
    @State private var selectedTab: AppTab = .terminal
    /// Password being typed in the auth prompt sheet. Kept in view-local
    /// state and cleared on submit/cancel; AgentClient moves it into the
    /// Keychain only after the agent accepts it.
    @State private var passwordInput = ""
    @Environment(\.scenePhase) private var scenePhase
    /// Same UserDefaults keys ConnectionView edits; read here so the
    /// auto-reconnect after unlocking / foregrounding knows where to go.
    @AppStorage("agentHost") private var host: String = ""
    @AppStorage("agentPort") private var port: Int = 8765

    var body: some View {
        Group {
            if lock.isUnlocked {
                tabContent
            } else {
                // Locked: no app content, and no connection is started.
                LockView(lock: lock)
            }
        }
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                lock.sceneDidEnterBackground()
            case .active:
                lock.sceneDidBecomeActive()
                if lock.isUnlocked {
                    client.autoConnectIfNeeded(host: host, port: port)
                }
            default:
                break
            }
        }
        .onChange(of: lock.isUnlocked) { _, unlocked in
            if unlocked {
                client.autoConnectIfNeeded(host: host, port: port)
            }
        }
        .alert("App 鎖", isPresented: bypassNoticePresented) {
            Button("好") { lock.bypassNotice = nil }
        } message: {
            Text(lock.bypassNotice ?? "")
        }
    }

    private var bypassNoticePresented: Binding<Bool> {
        Binding(
            get: { lock.bypassNotice != nil },
            set: { presented in
                if !presented { lock.bypassNotice = nil }
            }
        )
    }

    /// Presentation state for the password prompt sheet. The getter
    /// follows `client.needsAuth`; the setter only runs when the sheet
    /// itself dismisses the presentation (swipe-down), which is treated
    /// as pressing 取消. Programmatic dismissal (auth_ok, or the prompt's
    /// own buttons) changes `needsAuth` directly and never lands here,
    /// so a successful 解鎖 is never mistaken for a cancel.
    private var passwordPromptPresented: Binding<Bool> {
        Binding(
            get: { client.needsAuth },
            set: { presented in
                if !presented && client.needsAuth {
                    cancelPasswordPrompt()
                }
            }
        )
    }

    /// 「解鎖」: send the typed password and dismiss the prompt, exactly
    /// like the old alert — if the agent rejects it, `auth_failed` sets
    /// `needsAuth` again and the sheet re-appears showing the error.
    private func submitPasswordFromPrompt() {
        client.submitPassword(passwordInput)
        passwordInput = ""
        client.needsAuth = false
    }

    /// 「取消」 (button or swipe-dismiss): forget the typed password and
    /// drop the connection, like the old alert's cancel button.
    private func cancelPasswordPrompt() {
        passwordInput = ""
        client.disconnect()
    }

    private var tabContent: some View {
        TabView(selection: $selectedTab) {
            TerminalTabView(client: client, selectedTab: $selectedTab)
                .tabItem { Label("終端機", systemImage: "terminal") }
                .tag(AppTab.terminal)

            HistoryView(client: client, selectedTab: $selectedTab)
                .tabItem { Label("歷史", systemImage: "clock.arrow.circlepath") }
                .tag(AppTab.history)

            ConnectionView(client: client)
                .tabItem { Label("連線", systemImage: "network") }
                .tag(AppTab.connection)
        }
        // 1.3.3: switching away from the terminal tab dismisses the
        // terminal keyboard, driven by the tab change itself. The
        // terminal views stay mounted inside their tab (that is what
        // keeps window switching lossless), so without this the same
        // first responder — and its keyboard — followed the user onto
        // the History / Connection tabs. Switching back re-summons
        // the keyboard for the still-entered window through the
        // wrapper's isActive edge (TerminalTabView keys isActive off
        // selectedTab too).
        .onChange(of: selectedTab) { _, newTab in
            if newTab != .terminal {
                client.dismissTerminalKeyboard()
            }
        }
        .sheet(isPresented: passwordPromptPresented) {
            PasswordPromptView(
                client: client,
                passwordInput: $passwordInput,
                onSubmit: submitPasswordFromPrompt,
                onCancel: cancelPasswordPrompt
            )
        }
        // Desktop-window alerts from the agent (window_alert): a
        // global banner over whichever tab is showing. It is a plain
        // overlay view — it never becomes first responder, so it does
        // not steal the terminal's keyboard focus while the user is
        // typing; AgentClient auto-dismisses it after a few seconds,
        // and tapping it dismisses it early.
        .overlay(alignment: .top) {
            if let alert = client.pendingWindowAlert {
                WindowAlertBanner(client: client, alert: alert) {
                    client.dismissWindowAlert()
                }
                .padding(.horizontal, 12)
                // The overlay sits on the full-screen TabView, whose
                // frame runs under the status bar; the safe-area
                // padding keeps the banner below it.
                .safeAreaPadding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: client.pendingWindowAlert)
    }
}

/// Banner for an agent `window_alert`: a program running in one of
/// the sessions opened a window on the PC desktop (e.g. a downloaded
/// tool that spawns its own console with `start`). The phone cannot
/// see that window — this banner, plus the note AgentClient appends
/// to the session's terminal, is how the user learns it happened.
private struct WindowAlertBanner: View {
    @ObservedObject var client: AgentClient
    let alert: WindowAlert
    let onDismiss: () -> Void

    /// 「來自 CMD 視窗」 — the shell of the session the alert came
    /// from, when that session is still known.
    private var sourceText: String {
        let shell = client.sessions.first { $0.id == alert.sessionID }?.shell.label
            ?? client.windows.first { $0.id == alert.sessionID }?.session.shell.label
        if let shell {
            return "來自 \(shell) 視窗"
        }
        return "來自電腦上的視窗"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text("⚠️")
                .font(.subheadline)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(alert.processName) 在電腦上開了視窗")
                    .font(.subheadline.weight(.semibold))
                if !alert.windowTitle.isEmpty {
                    Text(alert.windowTitle)
                        .font(.subheadline)
                        .lineLimit(2)
                }
                Text(sourceText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.orange.opacity(0.55), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
        .contentShape(Rectangle())
        .onTapGesture { onDismiss() }
    }
}

/// Dedicated password prompt, presented as a sheet instead of the old
/// alert so the field can use the numeric pad — the connection password
/// is digits-only, and an alert's text field cannot choose a keyboard.
/// The number pad has no return key, so submission is the 解鎖 button
/// only, as intended.
private struct PasswordPromptView: View {
    @ObservedObject var client: AgentClient
    @Binding var passwordInput: String
    let onSubmit: () -> Void
    let onCancel: () -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                    .padding(.top, 36)

                if let error = client.authError {
                    Text(error)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                } else {
                    Text("電腦端要求驗證。輸入你在電腦端設定的 PIN 或密碼；驗證成功後會存入 Keychain，之後連線自動帶入。")
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                SecureField("PIN 或密碼", text: $passwordInput)
                    .keyboardType(.numberPad)
                    .focused($fieldFocused)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        Color(uiColor: .secondarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 10)
                    )

                Spacer()
            }
            .padding(.horizontal, 24)
            .navigationTitle("需要密碼")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { onCancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("解鎖") { onSubmit() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                // A sheet needs a beat before its field can take focus.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    fieldFocused = true
                }
            }
        }
    }
}
