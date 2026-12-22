import SwiftUI

/// Connection tab: agent address settings and connection/auth status.
/// Only host and port are persisted (UserDefaults). The password is
/// never stored anywhere — see AgentClient.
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
                    LabeledContent("連線狀態", value: stateText)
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

                Section {
                    Text("密碼由電腦端管理與驗證。App 不會儲存密碼，每次建立新連線（包括斷線重連）都需要重新輸入。")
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
