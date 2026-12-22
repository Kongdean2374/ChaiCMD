import SwiftUI
import UIKit

/// Line-mode command editor shown under the terminal (1.1.0).
///
/// Everything typed here stays on the phone — including Chinese IME
/// composition — until the user presses Return:
/// - Return (a lone "\n" from the keyboard) is intercepted in
///   textView(_:shouldChangeTextIn:replacementText:) and submits the
///   draft via SessionWindow.submitDraft(). Pasted text that merely
///   *contains* newlines is inserted as-is and never submits.
/// - Multi-line drafts ask for confirmation first (handled by
///   TerminalTabView through onNeedsConfirmation); SessionWindow then
///   sends the lines one by one, waiting for the shell prompt between
///   lines.
///
/// The inputAccessoryView is a DeskIn-style key bar (Esc / Tab /
/// Ctrl+C / Ctrl+Z / paste / history / newline / dismiss). It rides
/// along with the keyboard and disappears with it, which is the native
/// accessory behaviour. Accessory keys act immediately — they exist to
/// control a running program — so they bypass line mode, except ↑/↓
/// which only fill the editor from the local command history, and 貼上
/// which inserts the pasteboard text into the editor, verbatim, at the
/// cursor (it is a local edit like ↑/↓, not a send: a multi-line paste
/// just becomes a multi-line draft and goes through the usual
/// confirmation + line-by-line queue when the user submits).
struct CommandInputView: UIViewRepresentable {
    let window: SessionWindow
    /// Called when a Return submit turns out to be a multi-line draft.
    /// The view layer shows the confirmation alert; confirming calls
    /// SessionWindow.confirmQueue(_:).
    var onNeedsConfirmation: ([String]) -> Void

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.delegate = context.coordinator
        textView.font = UIFont(name: "Menlo", size: 14)
            ?? UIFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        textView.textColor = UIColor(white: 0.93, alpha: 1)
        textView.backgroundColor = UIColor(white: 0.09, alpha: 1)
        textView.tintColor = .white
        // Commands must reach the PC verbatim: no auto-correct, no
        // capitalisation, no smart punctuation.
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartQuotesType = .no
        textView.smartDashesType = .no
        textView.smartInsertDeleteType = .no
        textView.returnKeyType = .send
        textView.textContainerInset = UIEdgeInsets(top: 9, left: 6, bottom: 9, right: 6)
        textView.text = window.draftText
        context.coordinator.textView = textView
        context.coordinator.currentWindowID = window.id
        context.coordinator.lastDraftVersion = window.draftVersion
        textView.inputAccessoryView = context.coordinator.makeAccessoryView()
        return textView
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        let coordinator = context.coordinator
        coordinator.window = window
        coordinator.onNeedsConfirmation = onNeedsConfirmation
        if coordinator.currentWindowID != window.id {
            // Switched to another window: load its own draft.
            coordinator.currentWindowID = window.id
            coordinator.lastDraftVersion = window.draftVersion
            uiView.text = window.draftText
        } else if coordinator.lastDraftVersion != window.draftVersion {
            // The model changed the draft (submit sent / queue
            // confirmed): re-sync the editor.
            coordinator.lastDraftVersion = window.draftVersion
            uiView.text = window.draftText
        }
    }

    /// Grow with the content: one line by default, capped so the
    /// terminal keeps most of the screen.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width
        let fitting = uiView.sizeThatFits(
            CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        )
        return CGSize(width: width, height: min(max(fitting.height, 40), 110))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(window: window, onNeedsConfirmation: onNeedsConfirmation)
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var window: SessionWindow
        var onNeedsConfirmation: ([String]) -> Void
        weak var textView: UITextView?
        var currentWindowID: String?
        var lastDraftVersion: Int = 0
        weak var pasteButton: UIButton?
        private var pasteboardObserverInstalled = false
        private var pasteFeedbackWorkItem: DispatchWorkItem?

        init(window: SessionWindow, onNeedsConfirmation: @escaping ([String]) -> Void) {
            self.window = window
            self.onNeedsConfirmation = onNeedsConfirmation
        }

        // MARK: UITextViewDelegate

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            // A lone "\n" is the keyboard Return key: submit, don't
            // insert. Anything longer that contains newlines is a paste
            // (or an IME commit) and is inserted without submitting.
            if text == "\n" {
                handleReturn()
                return false
            }
            return true
        }

        func textViewDidChange(_ textView: UITextView) {
            window.draftText = textView.text ?? ""
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            // The pasteboard may have changed while the keyboard was
            // down; re-check the Paste button's enabled state.
            refreshPasteButton()
        }

        private func handleReturn() {
            switch window.submitDraft() {
            case .sent:
                textView?.text = ""
            case .needsConfirmation(let lines):
                onNeedsConfirmation(lines)
            }
        }

        // MARK: Accessory key bar

        func makeAccessoryView() -> UIView {
            let bar = UIView(
                frame: CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: 46)
            )
            bar.backgroundColor = UIColor(white: 0.13, alpha: 1)
            bar.autoresizingMask = [.flexibleWidth]

            let scrollView = UIScrollView()
            scrollView.showsHorizontalScrollIndicator = false
            scrollView.frame = bar.bounds
            scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            bar.addSubview(scrollView)

            let stack = UIStackView()
            stack.axis = .horizontal
            stack.alignment = .center
            stack.spacing = 8
            stack.translatesAutoresizingMaskIntoConstraints = false
            scrollView.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(
                    equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 8),
                stack.trailingAnchor.constraint(
                    equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -8),
                stack.topAnchor.constraint(
                    equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 7),
                stack.bottomAnchor.constraint(
                    equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -7),
            ])

            // Immediate keys: sent at once, bypassing line mode, because
            // their job is to act on a program that is already running.
            stack.addArrangedSubview(makeButton("Esc") { [weak self] in
                self?.window.sendImmediate("\u{1B}")
            })
            stack.addArrangedSubview(makeButton("Tab") { [weak self] in
                self?.window.sendImmediate("\t")
            })
            stack.addArrangedSubview(makeButton("Ctrl+C") { [weak self] in
                guard let self else { return }
                self.window.sendImmediate("\u{03}")
                self.window.cancelQueue()
            })
            stack.addArrangedSubview(makeButton("Ctrl+Z") { [weak self] in
                self?.window.sendImmediate("\u{1A}")
            })
            // Paste inserts the pasteboard text into the editor at the
            // cursor, verbatim; it never sends by itself. The button is
            // disabled while the pasteboard holds no text (tracked via
            // UIPasteboard.changedNotification + hasStrings, neither of
            // which reads the actual contents).
            let paste = makeButton("貼上") { [weak self] in
                self?.pasteFromClipboard()
            }
            pasteButton = paste
            stack.addArrangedSubview(paste)
            installPasteboardObserverIfNeeded()
            refreshPasteButton()
            // History keys only fill the editor; they never send.
            stack.addArrangedSubview(makeButton("↑") { [weak self] in
                guard let self, let text = self.window.historyBack() else { return }
                self.setEditorText(text)
            })
            stack.addArrangedSubview(makeButton("↓") { [weak self] in
                guard let self, let text = self.window.historyForward() else { return }
                self.setEditorText(text)
            })
            stack.addArrangedSubview(makeButton("換行") { [weak self] in
                self?.insertNewline()
            })
            stack.addArrangedSubview(makeButton("收起鍵盤") { [weak self] in
                self?.textView?.resignFirstResponder()
            })
            return bar
        }

        private func makeButton(_ title: String, action: @escaping () -> Void) -> UIButton {
            var config = UIButton.Configuration.filled()
            config.title = title
            config.baseBackgroundColor = UIColor(white: 0.26, alpha: 1)
            config.baseForegroundColor = .white
            config.cornerStyle = .medium
            config.contentInsets = NSDirectionalEdgeInsets(
                top: 6, leading: 13, bottom: 6, trailing: 13
            )
            config.titleTextAttributesTransformer =
                UIConfigurationTextAttributesTransformer { incoming in
                    var outgoing = incoming
                    outgoing.font = UIFont(name: "Menlo", size: 13)
                        ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
                    return outgoing
                }
            let button = UIButton(configuration: config)
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
            return button
        }

        /// Replace the editor content (history recall) and park the
        /// cursor at the end. Programmatic sets do not trigger
        /// textViewDidChange, so the draft is synced by hand.
        private func setEditorText(_ text: String) {
            guard let textView else { return }
            textView.text = text
            window.draftText = text
            textView.selectedRange = NSRange(
                location: (text as NSString).length, length: 0
            )
        }

        // MARK: Paste button

        /// Insert the pasteboard's text into the editor at the cursor,
        /// byte for byte: no trimming, no line-ending conversion, no
        /// smart punctuation (the editor has autocorrect/smart quotes
        /// off, and this path adds none of its own). Done by direct
        /// text manipulation — the same technique as insertNewline() —
        /// so pasted text can never be mistaken for keystrokes by
        /// shouldChangeTextIn: a pasted "\n" is just draft text, never
        /// a submit. A multi-line paste therefore lands in the draft
        /// untouched and, when the user submits it, goes through the
        /// existing multi-line confirmation and line-by-line queue.
        private func pasteFromClipboard() {
            guard let textView else { return }
            guard let text = UIPasteboard.general.string, !text.isEmpty else {
                flashPasteFeedback()
                return
            }
            let current = textView.text ?? ""
            let range = textView.selectedRange
            let newText = (current as NSString)
                .replacingCharacters(in: range, with: text)
            textView.text = newText
            window.draftText = newText
            textView.selectedRange = NSRange(
                location: range.location + (text as NSString).length, length: 0
            )
        }

        /// The button was tapped with nothing usable on the pasteboard
        /// (normally unreachable — the button is disabled then — but
        /// the pasteboard can change between the state check and the
        /// tap): flash a short explanation in place of the title.
        private func flashPasteFeedback() {
            guard pasteButton != nil else { return }
            pasteFeedbackWorkItem?.cancel()
            setPasteButtonTitle("剪貼簿無文字")
            let item = DispatchWorkItem { [weak self] in
                self?.setPasteButtonTitle("貼上")
            }
            pasteFeedbackWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
        }

        private func setPasteButtonTitle(_ title: String) {
            guard let button = pasteButton else { return }
            var config = button.configuration
            config?.title = title
            button.configuration = config
        }

        /// Enable 貼上 only while the pasteboard holds text.
        /// hasStrings is a detection-only API: it does not read the
        /// contents, so merely tracking state never triggers the iOS
        /// pasteboard access prompt — the contents are only read on an
        /// actual tap, in pasteFromClipboard().
        private func refreshPasteButton() {
            pasteButton?.isEnabled = UIPasteboard.general.hasStrings
        }

        private func installPasteboardObserverIfNeeded() {
            guard !pasteboardObserverInstalled else { return }
            pasteboardObserverInstalled = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(pasteboardChanged),
                name: UIPasteboard.changedNotification,
                object: nil
            )
        }

        @objc private func pasteboardChanged() {
            refreshPasteButton()
        }

        /// Insert a newline at the cursor, for composing a multi-line
        /// command by hand. Done by direct text manipulation so it can
        /// never be mistaken for the Return key by shouldChangeTextIn.
        private func insertNewline() {
            guard let textView else { return }
            let current = textView.text ?? ""
            let range = textView.selectedRange
            let newText = (current as NSString)
                .replacingCharacters(in: range, with: "\n")
            textView.text = newText
            window.draftText = newText
            textView.selectedRange = NSRange(location: range.location + 1, length: 0)
        }
    }
}
