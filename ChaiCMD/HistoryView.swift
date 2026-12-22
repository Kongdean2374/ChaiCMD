import SwiftUI
import SwiftTerm

/// History tab (1.3.0): the transcripts the PC agent kept.
///
/// The agent records every session that ends and exposes them over
/// the history protocol: `history_list` returns the metadata of all
/// finished sessions, `history_get` returns one session's complete
/// output bytes (base64). This tab lists those records; opening one
/// renders its bytes in a read-only terminal — fed through the same
/// ANSI interpreter as the live view, so it looks the way it looked
/// live — and the full text can be copied.
///
/// Agents older than the history protocol never answer `history_list`
/// (unknown types are ignored by design), which AgentClient detects
/// with a timeout; this tab then explains instead of spinning.
struct HistoryView: View {
    @ObservedObject var client: AgentClient
    @Binding var selectedTab: AppTab

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("歷史")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            client.requestHistory()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(!client.isAuthenticated)
                    }
                }
        }
        .onAppear {
            if client.isAuthenticated, client.historySupported == nil {
                client.requestHistory()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !client.isAuthenticated {
            VStack(spacing: 14) {
                placeholder(
                    icon: "clock.arrow.circlepath",
                    title: "尚未連線",
                    message: "連線並驗證後，這裡會列出電腦上每個已結束視窗的文字紀錄（由電腦端的 agent 保存）。"
                )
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
        } else if client.historySupported == false {
            placeholder(
                icon: "clock.badge.xmark",
                title: "這個 agent 還沒有歷史功能",
                message: "連線的 agent 版本尚未支援文字紀錄，請把電腦端的 ChaiCMD Agent 更新到最新版後再試一次。"
            )
        } else if client.historySupported == nil {
            VStack(spacing: 14) {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                    .tint(.gray)
                Text("正在向電腦讀取歷史紀錄…")
                    .foregroundStyle(.gray)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if client.historyRecords.isEmpty {
            placeholder(
                icon: "clock.arrow.circlepath",
                title: "還沒有歷史紀錄",
                message: "在電腦上結束的視窗，其完整文字輸出會由 agent 保存並列在這裡。"
            )
        } else {
            List(client.historyRecords) { record in
                NavigationLink(value: record.id) {
                    HistoryRow(record: record)
                }
                .listRowBackground(Color(white: 0.09))
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationDestination(for: String.self) { id in
                if let record = client.historyRecords.first(where: { $0.id == id }) {
                    HistoryDetailView(record: record, client: client)
                }
            }
        }
    }

    private func placeholder(icon: String, title: String, message: String) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.gray)
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.footnote)
                .multilineTextAlignment(.center)
                .foregroundStyle(.gray)
                .padding(.horizontal, 32)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct HistoryRow: View {
    let record: HistoryRecord

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal")
                .foregroundStyle(.gray)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(record.shell.label)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.white)
                    if let exitCode = record.exitCode {
                        Text("結束碼 \(exitCode)")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.12))
                            .clipShape(Capsule())
                            .foregroundStyle(.gray)
                    }
                }
                Text("\(record.startedAtText) · \(record.durationText) · \(record.sizeText)")
                    .font(.caption)
                    .foregroundStyle(.gray)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.gray)
        }
        .padding(.vertical, 4)
    }
}

/// One transcript: a read-only terminal fed with the recorded bytes.
private struct HistoryDetailView: View {
    let record: HistoryRecord
    @ObservedObject var client: AgentClient

    var body: some View {
        Group {
            if let data = client.historyContents[record.id] {
                ReadOnlyTerminalView(data: data)
            } else if client.historyLoadingIDs.contains(record.id) {
                loadingState
            } else {
                retryState
            }
        }
        .background(Color.black)
        .navigationTitle(record.shell.label)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    copyFullText()
                } label: {
                    Label("複製全文", systemImage: "doc.on.doc")
                }
                .disabled(client.historyContents[record.id] == nil)
            }
        }
        .onAppear {
            client.fetchHistoryContent(id: record.id)
        }
    }

    private var loadingState: some View {
        VStack(spacing: 14) {
            Spacer()
            ProgressView()
                .controlSize(.regular)
                .tint(.gray)
            Text("正在從電腦讀取紀錄…")
                .foregroundStyle(.gray)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var retryState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 36))
                .foregroundStyle(.orange)
            Text("讀取失敗")
                .foregroundStyle(.white)
            if let error = client.lastError {
                Text(error)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.gray)
                    .padding(.horizontal, 32)
            }
            Button("重試") {
                client.fetchHistoryContent(id: record.id)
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

    /// Copy the whole transcript as plain text (ANSI escapes stripped)
    /// so it pastes cleanly anywhere.
    private func copyFullText() {
        guard let data = client.historyContents[record.id],
              let text = String(data: data, encoding: .utf8)
        else { return }
        UIPasteboard.general.string = stripANSIEscapes(text)
    }
}

/// A SwiftTerm view used purely as a renderer: fed once with recorded
/// output bytes, never a keyboard target. The inputView is an empty
/// view so even a stray focus cannot raise a keyboard, and the
/// delegate drops anything that would be sent.
private struct ReadOnlyTerminalView: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(
            frame: .zero,
            font: TerminalViewWrapper.terminalFont,
            options: TerminalViewWrapper.terminalOptions
        )
        view.terminalDelegate = context.coordinator
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.93, alpha: 1)
        view.isScrollEnabled = true
        view.allowMouseReporting = false
        view.inputView = UIView()
        view.inputAccessoryView = UIView()
        view.feed(byteArray: [UInt8](data)[...])
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {}

    func makeCoordinator() -> ReadOnlyCoordinator {
        ReadOnlyCoordinator()
    }

    final class ReadOnlyCoordinator: NSObject, TerminalViewDelegate {
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // Read-only: anything the view would send is dropped.
        }
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func terminalBell(source: TerminalView) {}
        func terminalIsProcessRunning(source: TerminalView) -> Bool? { nil }
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func scrolled(source: TerminalView, position: Double) {}
    }
}
