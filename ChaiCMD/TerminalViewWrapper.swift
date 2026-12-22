import SwiftUI
import SwiftTerm

/// SwiftUI wrapper around SwiftTerm's TerminalView.
///
/// Input model (1.3.0): LIVE mode. The terminal view is the keyboard
/// surface, exactly like a real CMD window: tapping it focuses it, the
/// real keyboard comes up, and every keystroke (including IME commits)
/// reaches the PC through the delegate's send(), which forwards the
/// bytes to the agent verbatim. The DeskIn-style function bar rides as
/// the terminal's inputAccessoryView. The only composed input left is
/// the function bar's 貼上 button: a single line is sent as typed text
/// (never auto-executed), multiple lines go through the phone-side
/// confirmation + line-by-line queue (see SessionWindow).
///
/// Scrollback: the terminal is created with an explicit 10000-line
/// scrollback (SwiftTerm's default is 500). Resizes are forwarded to
/// the agent through AgentClient.sendResize, which coalesces them —
/// see AgentClient for why forwarding every intermediate size of a
/// keyboard animation destroys scrollback on the PC side.
///
/// Focus (1.3.1 hotfix): 1.3.0 shipped with NO app code path that
/// ever calls becomeFirstResponder — focus was left entirely to
/// SwiftTerm's internal tap handling, and on a real device the
/// keyboard never appeared at all. That handler
/// (iOSTerminalView.singleTap in SwiftTerm 1.99.6) does not focus
/// unconditionally: a tap that its link detection claims is routed
/// to requestOpenLink and returns BEFORE the focus branch, and with
/// the defaults (linkReporting .implicit, touchLinkActivation .tap)
/// a finger tap runs implicit URL detection over the tapped text.
/// A CMD screen is mostly paths and dotted version strings, and
/// this app's requestOpenLink is a deliberate no-op — so the taps
/// were consumed with no visible effect and no keyboard. The fix
/// asks for focus explicitly, at this layer:
///   - the wrapper's own tap recogniser calls
///     becomeFirstResponder() on the active window's terminal;
///   - entering a window (the inactive -> active edge in
///     updateUIView) summons the keyboard once, after layout
///     settles;
///   - touchLinkActivation is set to .none, so a tap on
///     link-detected text focuses / shows the menu like a tap on
///     any other text (the library's documented behaviour for
///     .none) instead of being routed away.
///
/// Selection (1.3.1): the 1.3.0 custom long-press-drag selection
/// layer is REMOVED. Selection is SwiftTerm's built-in flow again —
/// its own long-press opens the context menu, Select seeds a
/// selection, and the range is then adjusted with the library's
/// selection gesture (the native start/end handles) before Copy.
/// Nothing in this wrapper touches the selection anymore.
struct TerminalViewWrapper: UIViewRepresentable {
    let window: SessionWindow
    let client: AgentClient
    var isActive: Bool
    /// A multi-line paste from the function bar needs the view layer's
    /// confirmation alert before SessionWindow.confirmQueue is called.
    var onMultiLinePaste: (SessionWindow, [String]) -> Void

    /// The app's one terminal font. The size never changes at runtime:
    /// glyph size must stay identical with the keyboard up or down.
    static var terminalFont: UIFont {
        UIFont(name: "Menlo", size: 13)
            ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    }

    /// Terminal options with the scrollback raised from SwiftTerm's
    /// 500-line default to 10000 lines.
    static var terminalOptions: TerminalOptions {
        var options = TerminalOptions.default
        options.scrollback = 10_000
        return options
    }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(
            frame: .zero,
            font: Self.terminalFont,
            options: Self.terminalOptions
        )
        view.terminalDelegate = context.coordinator
        view.nativeBackgroundColor = .black
        view.nativeForegroundColor = UIColor(white: 0.93, alpha: 1)
        // Scrolling stays the view's own (it is a UIScrollView), and
        // mouse reporting stays off so a program on the PC can never
        // hijack pans away from local scrolling and selection.
        view.isScrollEnabled = true
        view.allowMouseReporting = false
        // Taps must focus, never detour into link handling (see the
        // type comment): with the default touchLinkActivation (.tap),
        // a tap on text the implicit detector reads as a link goes to
        // requestOpenLink instead of focusing.
        view.touchLinkActivation = .none
        // The function bar replaces SwiftTerm's own accessory view.
        // inputView is deliberately NOT touched: the real keyboard is
        // the input surface in live mode.
        context.coordinator.terminalView = view
        context.coordinator.isActive = isActive
        view.inputAccessoryView = context.coordinator.makeFunctionBar()

        // Tap: ask for focus ourselves (see the type comment for why
        // the library's tap-to-focus cannot be relied on).
        // cancelsTouchesInView is false so the terminal's own tap
        // handling (its menu, its selection dismissal) is unaffected.
        // The tap deliberately does NOT resign first responder — in
        // live mode the keyboard is dismissed with the bar's
        // 收起鍵盤 button, not by tapping.
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.terminalTapped(_:))
        )
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)

        window.attachView(view)
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {
        context.coordinator.window = window
        context.coordinator.onMultiLinePaste = onMultiLinePaste
        context.coordinator.isActive = isActive
        context.coordinator.refreshPasteButton()
        if isActive {
            // Entering a window summons the keyboard — once, on the
            // inactive -> active edge, after layout settles (the
            // Phosphor client's lesson: becomeFirstResponder during
            // the layout pass itself can be dropped). Deliberately
            // NOT on every update: a later update pass must never
            // undo a deliberate 收起鍵盤.
            if !context.coordinator.wasActive,
               uiView.window != nil, !uiView.isFirstResponder {
                DispatchQueue.main.async {
                    if context.coordinator.isActive,
                       uiView.window != nil, !uiView.isFirstResponder {
                        uiView.becomeFirstResponder()
                    }
                }
            }
        } else if uiView.isFirstResponder {
            // A hidden window must not keep the responder chain (and
            // the keyboard).
            uiView.resignFirstResponder()
        }
        context.coordinator.wasActive = isActive
    }

    static func dismantleUIView(_ uiView: TerminalView, coordinator: Coordinator) {
        coordinator.window.detachView(uiView)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(window: window, client: client, onMultiLinePaste: onMultiLinePaste)
    }

    final class Coordinator: NSObject, TerminalViewDelegate {
        var window: SessionWindow
        let client: AgentClient
        var onMultiLinePaste: (SessionWindow, [String]) -> Void
        weak var terminalView: TerminalView?
        private weak var pasteButton: UIButton?
        private weak var toastLabel: UILabel?
        private var toastWorkItem: DispatchWorkItem?
        private var pasteboardObserverInstalled = false

        /// Whether this wrapper's window is the visible (entered)
        /// one. Maintained by makeUIView/updateUIView; the tap
        /// handler and the entry-focus edge trigger key off it.
        var isActive = false
        /// The isActive value seen by the previous updateUIView, so
        /// updateUIView can edge-trigger the entry focus.
        var wasActive = false

        init(
            window: SessionWindow,
            client: AgentClient,
            onMultiLinePaste: @escaping (SessionWindow, [String]) -> Void
        ) {
            self.window = window
            self.client = client
            self.onMultiLinePaste = onMultiLinePaste
        }

        // MARK: Tap (focus)

        @objc func terminalTapped(_ sender: UITapGestureRecognizer) {
            guard let view = sender.view as? TerminalView else { return }
            // 1.3.1: the app asks for focus itself (see the type
            // comment for why the library's tap-to-focus cannot be
            // relied on). This recogniser is independent of the
            // library's policy branches, so a tap on the active
            // window's terminal always raises the keyboard. The
            // selection is NOT touched here: clearing it is the
            // library's own tap handling's job, and selection as a
            // whole is the library's built-in flow again.
            if isActive, !view.isFirstResponder {
                view.becomeFirstResponder()
            }
        }

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // Live mode: keystrokes (and IME commits, and the library
            // menu's Paste) go to the agent verbatim. A CR in the
            // stream means the user submitted a line: light the
            // waiting indicator until output comes back.
            if data.contains(0x0D) {
                window.markAwaitingResponse()
            }
            client.sendInput(sessionID: window.session.id, bytes: data)
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            // AgentClient coalesces: during a keyboard animation this
            // fires for every intermediate layout pass, and only the
            // settled size is forwarded to the agent.
            client.sendResize(sessionID: window.session.id, cols: newCols, rows: newRows)
        }

        func setTerminalTitle(source: TerminalView, title: String) {}

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func terminalBell(source: TerminalView) {}

        func terminalIsProcessRunning(source: TerminalView) -> Bool? { nil }

        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            // Deliberately ignored: links inside terminal output are not
            // opened automatically.
        }

        func clipboardCopy(source: TerminalView, content: Data) {}

        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

        func scrolled(source: TerminalView, position: Double) {}

        // MARK: Function bar (input accessory view)
        //
        // Every button has a FIXED width, set once when the bar is
        // built. Nothing in the bar ever changes its layout at
        // runtime — in particular the 貼上 button's title never
        // changes — so the bar cannot jump or shift sideways the way
        // the 1.2.0 bar did when the paste button briefly grew to fit
        // 「剪貼簿無文字」. That message is now a floating toast that
        // overlays the bar without touching its layout.

        func makeFunctionBar() -> UIView {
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

            stack.addArrangedSubview(makeButton("Esc", width: 54) { [weak self] in
                self?.window.sendImmediate("\u{1B}")
            })
            stack.addArrangedSubview(makeButton("Tab", width: 54) { [weak self] in
                self?.window.sendImmediate("\t")
            })
            stack.addArrangedSubview(makeButton("Ctrl+C", width: 78) { [weak self] in
                guard let self else { return }
                self.window.sendImmediate("\u{03}")
                self.window.cancelQueue()
            })
            stack.addArrangedSubview(makeButton("Ctrl+Z", width: 78) { [weak self] in
                self?.window.sendImmediate("\u{1A}")
            })
            let paste = makeButton("貼上", width: 62) { [weak self] in
                self?.pasteFromClipboard()
            }
            pasteButton = paste
            stack.addArrangedSubview(paste)
            installPasteboardObserverIfNeeded()
            refreshPasteButton()
            // In live mode the shell keeps its own command history, so
            // the arrows send the real key sequences and cmd /
            // PowerShell recall natively — there is no local history.
            stack.addArrangedSubview(makeButton("↑", width: 46) { [weak self] in
                self?.window.sendImmediate("\u{1B}[A")
            })
            stack.addArrangedSubview(makeButton("↓", width: 46) { [weak self] in
                self?.window.sendImmediate("\u{1B}[B")
            })
            stack.addArrangedSubview(makeButton("收起鍵盤", width: 88) { [weak self] in
                self?.terminalView?.resignFirstResponder()
            })

            // Floating feedback (e.g. 「剪貼簿無文字」): overlays the
            // bar, never affects its layout.
            let toast = UILabel()
            toast.textColor = .white
            toast.font = UIFont(name: "Menlo", size: 13)
                ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            toast.textAlignment = .center
            toast.backgroundColor = UIColor(white: 0.3, alpha: 0.95)
            toast.layer.cornerRadius = 10
            toast.layer.masksToBounds = true
            toast.alpha = 0
            toast.isUserInteractionEnabled = false
            toast.translatesAutoresizingMaskIntoConstraints = false
            bar.addSubview(toast)
            NSLayoutConstraint.activate([
                toast.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
                toast.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
                toast.heightAnchor.constraint(equalToConstant: 30),
                toast.widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
            ])
            toastLabel = toast
            return bar
        }

        private func makeButton(
            _ title: String,
            width: CGFloat,
            action: @escaping () -> Void
        ) -> UIButton {
            var config = UIButton.Configuration.filled()
            config.title = title
            config.baseBackgroundColor = UIColor(white: 0.26, alpha: 1)
            config.baseForegroundColor = .white
            config.cornerStyle = .medium
            config.contentInsets = NSDirectionalEdgeInsets(
                top: 6, leading: 4, bottom: 6, trailing: 4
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
            // Fixed width: the button can never grow or shrink, so
            // the bar's layout is constant (see the section comment).
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
            return button
        }

        // MARK: Paste button

        /// Paste semantics in live mode:
        /// - empty pasteboard: floating toast, nothing sent;
        /// - a single line: sent as typed input, WITHOUT a trailing
        ///   Enter — the user reviews it at the prompt and presses
        ///   Enter himself, so pasted text can never execute itself;
        /// - multiple lines: handed to the view layer for the
        ///   confirmation alert, then SessionWindow's line-by-line
        ///   queue (the only path that ever sends pasted text with
        ///   Enters, and only after an explicit confirmation).
        /// The pasteboard contents are read only here, on an actual
        /// tap; the enabled state below uses the detection-only
        /// hasStrings API, which never triggers the iOS paste prompt.
        private func pasteFromClipboard() {
            guard let text = UIPasteboard.general.string, !text.isEmpty else {
                showToast("剪貼簿無文字")
                return
            }
            let normalized = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            var lines = normalized.components(separatedBy: "\n")
            if lines.count > 1, lines.last == "" {
                lines.removeLast()
            }
            if lines.count <= 1 {
                if let line = lines.first, !line.isEmpty {
                    window.sendImmediate(line)
                }
            } else {
                onMultiLinePaste(window, lines)
            }
        }

        private func showToast(_ message: String) {
            guard let toast = toastLabel else { return }
            toastWorkItem?.cancel()
            toast.text = "  \(message)  "
            UIView.animate(withDuration: 0.15) { toast.alpha = 1 }
            let item = DispatchWorkItem { [weak toast] in
                UIView.animate(withDuration: 0.3) { toast?.alpha = 0 }
            }
            toastWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: item)
        }

        /// Enable 貼上 only while the pasteboard holds text.
        func refreshPasteButton() {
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
    }
}
