import SwiftUI

/// The entered window's 選取文字 page (1.3.2): the window's whole
/// received output as plain text in a native UITextView.
///
/// Why this exists: SwiftTerm 1.99.6's in-terminal selection cannot
/// give the iOS-native copy experience (its long-press only opens a
/// UIMenuController menu and never seeds a selection; its range
/// adjustment is a pan near an endpoint, not the native grabber
/// handles — see TerminalViewWrapper's type comment for the source
/// evidence). A UITextView with isEditable = false has the system's
/// own selection: long-press magnifier, two draggable handles, and
/// the standard edit menu — exactly the system behaviour everywhere
/// else in iOS.
///
/// The text is a SNAPSHOT of SessionWindow's local buffer taken
/// when the page opens (and when its refresh button is tapped);
/// output that arrives while the page is open does not stream into
/// it, so a selection the user is adjusting can never be moved by
/// new output. 複製全文 copies the same snapshot.
struct WindowTextView: View {
    @ObservedObject var window: SessionWindow
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(window: SessionWindow) {
        self.window = window
        _text = State(initialValue: window.plainTextSnapshot())
    }

    var body: some View {
        NavigationStack {
            Group {
                if text.isEmpty {
                    VStack(spacing: 14) {
                        Spacer()
                        Image(systemName: "text.alignleft")
                            .font(.system(size: 36))
                            .foregroundStyle(.gray)
                        Text("這個視窗還沒有任何輸出")
                            .foregroundStyle(.gray)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    NativeTextView(text: text)
                }
            }
            .background(Color.black)
            .navigationTitle("選取文字")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("關閉") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 16) {
                        Button {
                            text = window.plainTextSnapshot()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        Button {
                            UIPasteboard.general.string = text
                        } label: {
                            Label("複製全文", systemImage: "doc.on.doc")
                        }
                        .disabled(text.isEmpty)
                    }
                }
            }
        }
    }
}

/// A read-only, selectable UITextView: the system's native text
/// selection (handles, magnifier, edit menu) with no editing and no
/// data detectors turning output into tappable links.
private struct NativeTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.dataDetectorTypes = []
        view.backgroundColor = .black
        view.textColor = UIColor(white: 0.93, alpha: 1)
        view.font = TerminalViewWrapper.terminalFont
        view.textContainerInset = UIEdgeInsets(
            top: 12, left: 10, bottom: 12, right: 10)
        view.text = text
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        // Only a refresh changes the text; guard on equality so a
        // re-render never resets an in-progress selection.
        if uiView.text != text {
            uiView.text = text
        }
    }
}
