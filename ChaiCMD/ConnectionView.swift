import SwiftUI

/// Connection tab: agent address settings and connection/auth status.
/// Host and port are persisted in UserDefaults; the password lives in
/// the Keychain after the first accepted sign-in — see AgentClient.
struct ConnectionView: View {
    @ObservedObject var client: AgentClient
    @AppStorage("agentHost") private var host: String = ""
    @AppStorage("agentPort") private var port: Int = 8765

    var body: some View {
        NavigationStack {
            Form {
                Section("連線設定") {
                    LabeledContent("PC 位址") {
                        TextField("主機名或 IP", text: $host)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                    }
                    LabeledContent("連接埠") {
                        TextField("8765", value: $port, format: .number)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.numberPad)
                    }
                }

                Section("狀態") {
                    LabeledContent("連線狀態") {
                        HStack(spacing: 6) {
                            if isBusy {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(stateText)
                                .foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent("驗證狀態", value: client.isAuthenticated ? "已驗證" : "未驗證")
                    ForEach(client.agentInfo, id: \.key) { item in
                        LabeledContent(item.key, value: item.value)
                    }
                    if let error = client.lastError {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }

                Section {
                    if isConnectedOrConnecting {
                        Button("中斷連線", role: .destructive) {
                            client.disconnect()
                        }
                    } else {
                        Button("連線") {
                            client.connect(host: host, port: port)
                        }
                        .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }

                Section("已儲存的密碼") {
                    LabeledContent("狀態", value: client.hasStoredPassword ? "已存入 Keychain" : "尚未儲存")
                    if client.hasStoredPassword {
                        Button("清除已儲存的密碼", role: .destructive) {
                            client.clearStoredPassword()
                        }
                    }
                }

                Section {
                    Text("密碼由電腦端管理與驗證。首次手動輸入並驗證成功後，密碼會存入 iOS Keychain（僅限本機、裝置解鎖時可讀取），之後連線自動帶入，不必每次重打；App 本身由 Face ID／裝置密碼鎖定保護。若在電腦端更改密碼，下次自動驗證失敗時會請你重新輸入，新密碼會覆寫已儲存的。清除已儲存的密碼會同時中斷目前連線。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("連線")
        }
    }

    private var isConnectedOrConnecting: Bool {
        switch client.state {
        case .connecting, .awaitingAuth, .authenticated:
            return true
        case .disconnected, .failed:
            return false
        }
    }

    /// A request has been sent and we are waiting for the agent:
    /// socket connecting or password being verified.
    private var isBusy: Bool {
        client.state == .connecting || client.state == .awaitingAuth
    }

    private var stateText: String {
        switch client.state {
        case .disconnected:
            return "未連線"
        case .connecting:
            return "連線中…"
        case .awaitingAuth:
            return "已連線，等待驗證"
        case .authenticated:
            return "已連線"
        case .failed(let message):
            return "失敗：\(message)"
        }
    }
}
