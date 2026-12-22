import SwiftUI

enum AppTab: Hashable {
    case terminal
    case history
    case connection
}

struct ContentView: View {
    @StateObject private var client = AgentClient()
    @State private var selectedTab: AppTab = .terminal
    /// Password being typed in the auth alert. Deliberately kept in
    /// view-local state only: never persisted, cleared on submit/cancel.
    @State private var passwordInput = ""

    var body: some View {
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
        .preferredColorScheme(.dark)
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
                Text("電腦端要求驗證。輸入你在電腦端設定的 PIN 或密碼；App 不會儲存它。")
            }
        }
    }
}
