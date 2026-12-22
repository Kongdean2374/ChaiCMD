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
    /// Password being typed in the auth alert. Kept in view-local state
    /// and cleared on submit/cancel; AgentClient moves it into the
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
        .alert("需要密碼", isPresented: $client.needsAuth) {
            SecureField("PIN 或密碼", text: $passwordInput)
            Button("解鎖") {
                client.submitPassword(passwordInput)
                passwordInput = ""
            }
            Button("取消", role: .cancel) {
                passwordInput = ""
                client.disconnect()
            }
        } message: {
            if let error = client.authError {
                Text(error)
            } else {
                Text("電腦端要求驗證。輸入你在電腦端設定的 PIN 或密碼；驗證成功後會存入 Keychain，之後連線自動帶入。")
            }
        }
    }
}
