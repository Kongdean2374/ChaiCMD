import SwiftUI

/// The entered window's 選取文字 page: the window's whole received
/// output as plain text in a native UITextView.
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
///
/// Rendering (1.3.4): the first cut of this page used a plain
/// `UITextView()`, which on current iOS is backed by TextKit 2.
/// TextKit 2 renders a document as lazily materialised viewport
/// fragments, and with a snapshot that can run to ~2 MB that falls
/// apart exactly the way the user reported: drag to adjust a
/// selection or scroll, and the whole page goes black except the
/// one line holding the selection — the only fragment the layout
/// was forced to materialise. Two more defects compounded it:
/// updateUIView compared against `uiView.text` (the view's own
/// getter) and rewrote the text whenever it differed, which can
/// fire mid-gesture because this page re-renders on every
/// SessionWindow publish while the terminal behind it streams;
/// and the text colour lived only in `textColor`, one property
/// assignment away from being lost. The page now builds an
/// explicit TextKit 1 stack (the layout engine whose incremental
/// glyph layout has rendered large read-only logs reliably for a
/// decade), bakes colour and font into the attributed string
/// itself, and never rewrites the text while the user is touching
/// the view (see NativeTextView).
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
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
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

/// A read-only, selectable UITextView on an explicit TextKit 1
/// stack: the system's native text selection (handles, magnifier,
/// edit menu) with no editing and no data detectors turning output
/// into tappable links.
///
/// Update discipline (1.3.4): the coordinator remembers the text
/// IT last applied, and updateUIView compares against that —
/// never against the view's own `text` getter, whose value the
/// view may normalise, which would read as a permanent difference
/// and reset the text (and the user's selection and scroll
/// position) on every SwiftUI re-render. A refresh that arrives
/// while the user is dragging a selection handle or scrolling is
/// deferred until the gesture settles, then applied with the
/// scroll offset and selection preserved as far as they still
/// fit the new text.
private struct NativeTextView: UIViewRepresentable {
    let text: String

    /// The snapshot rendered as an attributed string with the
    /// terminal font and the light-on-black colour baked into the
    /// attributes themselves, so no property-assignment ordering
    /// (textColor vs text) can ever leave black text on the black
    /// background.
    private static func attributed(_ text: String) -> NSAttributedString {
        NSAttributedString(
            string: text,
            attributes: [
                .font: TerminalViewWrapper.terminalFont,
                .foregroundColor: UIColor(white: 0.93, alpha: 1),
            ]
        )
    }

    func makeUIView(context: Context) -> UITextView {
        // An explicit TextKit 1 stack: building the container by
        // hand is what opts OUT of TextKit 2 (a bare UITextView()
        // is TextKit 2 backed on current iOS — see the type
        // comment for why that cannot be used here).
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(
            size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)
        let view = UITextView(frame: .zero, textContainer: container)

        view.isEditable = false
        view.isSelectable = true
        view.dataDetectorTypes = []
        view.isOpaque = true
        view.backgroundColor = .black
        view.textColor = UIColor(white: 0.93, alpha: 1)
        view.font = TerminalViewWrapper.terminalFont
        view.textContainerInset = UIEdgeInsets(
            top: 12, left: 10, bottom: 12, right: 10)
        view.attributedText = Self.attributed(text)
        context.coordinator.appliedText = text
        context.coordinator.textView = view
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.textView = uiView
        guard coordinator.appliedText != text else {
            // Already showing exactly this text; any deferred
            // refresh is by definition stale now.
            coordinator.pendingText = nil
            return
        }
        if uiView.isTracking || uiView.isDragging || uiView.isDecelerating {
            // The user is mid-gesture (adjusting a selection by
            // its handles counts: a drag is a tracking scroll).
            // Rewriting the text now would tear the selection and
            // the scroll position out from under the gesture;
            // apply once it settles instead.
            coordinator.pendingText = text
            coordinator.schedulePendingApply()
            return
        }
        coordinator.apply(text, to: uiView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        /// The text this coordinator last wrote into the view.
        var appliedText: String?
        /// A refresh deferred because the user was mid-gesture.
        var pendingText: String?
        weak var textView: UITextView?
        private var applyScheduled = false

        func schedulePendingApply() {
            guard !applyScheduled else { return }
            applyScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.applyScheduled = false
                guard let pending = self.pendingText,
                      let view = self.textView
                else { return }
                if view.isTracking || view.isDragging || view.isDecelerating {
                    self.schedulePendingApply()
                    return
                }
                self.pendingText = nil
                self.apply(pending, to: view)
            }
        }

        /// Write a new snapshot into the view, keeping the scroll
        /// offset and the selection wherever they still fit.
        func apply(_ newText: String, to view: UITextView) {
            let oldOffset = view.contentOffset
            let oldSelection = view.selectedRange
            view.attributedText = NativeTextView.attributed(newText)
            appliedText = newText
            if oldSelection.location != NSNotFound,
               oldSelection.location + oldSelection.length
                   <= (newText as NSString).length {
                view.selectedRange = oldSelection
            }
            view.layoutIfNeeded()
            let maxY = max(
                0,
                view.contentSize.height + view.adjustedContentInset.bottom
                    - view.bounds.height
            )
            view.contentOffset = CGPoint(
                x: oldOffset.x,
                y: min(oldOffset.y, maxY)
            )
        }
    }
}
