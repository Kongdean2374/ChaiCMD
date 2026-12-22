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
/// Tap semantics (1.3.2): the wrapper's tap recogniser now owns the
/// whole plain-tap policy, because the library's own tap routing
/// proved unreliable on device (its selection-clearing path sits
/// behind a first-responder guard, so a tap spent on focusing never
/// cleared the selection):
///   - a tap while a selection is active clears it, through the
///     library's PUBLIC hasActiveSelection / clearSelection()
///     accessors (added by the library for exactly this embedder
///     use);
///   - a tap in the genuinely blank area below the last line of
///     text resigns first responder (keyboard dismisses); a tap on
///     text focuses as in 1.3.1. "Blank" is decided by
///     SessionWindow's content-row estimate — see
///     Coordinator.isBlankAreaTap for the exact rules;
///   - the function bar's 收起鍵盤 button still dismisses too.
///
/// Keyboard ownership (1.3.3): through 1.3.2 the wrapper's
/// isActive meant "window.id == activeWindowID", and
/// AgentClient.exitToGrid() clears only enteredWindowID — so on
/// returning to the grid isActive stayed true, updateUIView's
/// resign branch (the else under `if isActive`) was unreachable,
/// and the terminal kept first responder under the grid overlay.
/// The keyboard and the function bar are window-level surfaces:
/// they rendered above the grid, and grid taps never reach the
/// terminal, so nothing on screen could dismiss them (the user's
/// screenshots show exactly that). The fix makes isActive mean
/// "entered AND on the terminal tab" (TerminalTabView computes it
/// from enteredWindowID and the selected tab), so leaving a window
/// — for the grid or for another tab — flips it false and this
/// updateUIView resigns; entering flips it true and the 1.3.1
/// entry edge summons the keyboard, including when returning to
/// the terminal tab with a window still entered. As a second,
/// explicit path, the navigation changes themselves call
/// AgentClient.dismissTerminalKeyboard() from onChange handlers
/// (TerminalTabView for enteredWindowID, ContentView for the
/// selected tab), so the dismissal does not hinge on an update
/// pass being scheduled.
///
/// Startup answers (1.3.4): a new PowerShell window opened with
/// three or four CommandNotFoundExceptions for an invisible term
/// already on screen. At a PowerShell session's start the far end
/// asks the terminal questions (ConPTY's DA/status handshake,
/// PSReadLine's cursor-position query); SwiftTerm answers them
/// through this delegate's send — the same channel as keystrokes —
/// and because the answers are generated while the view and the
/// output pipeline are still spinning up, they arrive after the
/// asker stopped waiting and are drained by PSReadLine's first
/// ReadLine as editing keys, whose residue is what got executed.
/// cmd.exe asks nothing at startup, so CMD windows never showed
/// it. The fix is shape-based, not time-based filtering of input:
/// during SessionWindow's startup answer gate, send() drops only
/// chunks matching a known terminal-answer shape (see
/// Coordinator.isTerminalAnswer); everything else passes instantly.
///
/// Selection (1.3.2): SwiftTerm 1.99.6's built-in selection was
/// checked against its source and cannot deliver the iOS-native
/// copy experience: its long-press (0.7 s) only opens a menu via
/// UIMenuController — an API deprecated since iOS 16 — and never
/// seeds a selection itself (selection starts from the menu's
/// Select item); and its range adjustment is not the native
/// grabber handles — the library paints its own handle marks and
/// adjusts via panSelectionHandler, which only extends the range
/// when a pan STARTS within ±3 columns / ±2 rows of an endpoint.
/// On the user's device the long-press produced nothing at all.
/// So precise selecting/copying lives in the entered window's
/// 選取文字 page (TerminalTabView): a native UITextView over the
/// window's plain-text snapshot, with 100% native iOS selection,
/// handles and edit menu. The in-terminal selection stays at the
/// library default, untouched apart from the tap-to-clear above.
///
/// Scrollback integrity (1.3.5): the user scrolled up after a few
/// commands and found the whole session repeated in the scrollback
/// — banner, banner+netstat, banner+netstat+ipconfig — each copy a
/// prefix of the stream, separated by a screenful of black. Two
/// mechanisms, one on each side of the wire:
///   - AGENT side: every settled size report used to reach the
///     agent, and every ResizePseudoConsole makes conhost reframe
///     and re-emit its whole viewport; the reframe pushes the
///     previous screen (content + its blank rows — the black gaps)
///     into this terminal's scrollback and prints the viewport
///     again below it. The reports were nearly all ROWS changes
///     (entering a window adds the top bar / status strip; the
///     keyboard opens and closes around every command), so
///     AgentClient.sendResize now forwards only the first report
///     per connection and genuine COLS changes — rows are handled
///     locally by SwiftTerm and never reach the ConPTY again.
///   - APP side: makeUIView used to attach (and thus rebuild-feed
///     the whole local buffer) while the new terminal still had
///     the default 80x24 geometry; the first layout then narrowed
///     it to ~50 cols, running the full history through
///     SwiftTerm's narrowing reflow — the path upstream issue #494
///     documents as producing duplicate/orphan lines. The attach
///     is now deferred to the first sizeChanged (see makeUIView),
///     so a rebuild is parsed once, at its final width. The
///     SessionWindow scroll gate additionally holds output while
///     a resize sweep is in flight, so a flush can no longer land
///     in the middle of one.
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

        // Tap: the wrapper owns the plain-tap policy (focus, clear
        // selection, blank-area keyboard dismissal — see the type
        // comment). cancelsTouchesInView is false so the terminal's
        // own recognisers (double/triple tap word/line selection,
        // the library's single-tap) still see every tap as before.
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.terminalTapped(_:))
        )
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)

        // 1.3.5: the view is deliberately NOT attached here.
        // attachView rebuilds a fresh view by feeding it the whole
        // local buffer — but at this moment the terminal still has
        // the DEFAULT 80x24 geometry (frame is .zero), so the
        // history would be parsed at 80 cols and then re-wrapped to
        // the real ~50 cols by the first layout's resize.
        // SwiftTerm's narrowing reflow is exactly the code path
        // upstream issue #494 documents as producing duplicate /
        // orphan lines that never heal — every view recreation
        // (App Lock rebuild, tab teardown) would bake a fresh set
        // into the scrollback. Instead the coordinator attaches on
        // the FIRST sizeChanged for this view instance, when the
        // terminal already has its real geometry, so the history
        // is parsed exactly once, at the width it will be shown at.
        // Bytes arriving before that simply accumulate in the
        // window's local buffer / scroll gate, as they do whenever
        // no view is attached.
        return view
    }

    func updateUIView(_ uiView: TerminalView, context: Context) {
        context.coordinator.window = window
        context.coordinator.onMultiLinePaste = onMultiLinePaste
        context.coordinator.isActive = isActive
        context.coordinator.refreshPasteButton()
        // 1.3.5 fallback for the deferred attach (see makeUIView):
        // sizeChanged is the primary trigger, but if this view was
        // laid out at exactly the default geometry no sizeChanged
        // ever fires — attach here once real bounds exist instead,
        // so the window can never sit unattached with content
        // waiting in its local buffer.
        if context.coordinator.attachedView !== uiView,
           uiView.bounds.width > 0, uiView.bounds.height > 0 {
            context.coordinator.attachedView = uiView
            window.attachView(uiView)
        }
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
        // 1.3.3: a dismantled view must not take the keyboard with
        // it — closing the entered window removes its view while it
        // may still be first responder.
        if uiView.isFirstResponder {
            uiView.resignFirstResponder()
        }
        // 1.3.5: forget the deferred-attach marker for this view,
        // so a recreated view (the coordinator can outlive it)
        // attaches afresh.
        if coordinator.attachedView === uiView {
            coordinator.attachedView = nil
        }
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
        /// The view instance this coordinator has already handed to
        /// SessionWindow.attachView (1.3.5 deferred attach — see
        /// makeUIView). Tracked per instance so a recreated view
        /// attaches (and rebuilds) exactly once, and a live view is
        /// never re-fed its own history.
        weak var attachedView: TerminalView?
        private weak var pasteButton: UIButton?
        private weak var toastLabel: UILabel?
        private var toastWorkItem: DispatchWorkItem?
        private var pasteboardObserverInstalled = false

        /// Whether this wrapper's window owns the keyboard: it is
        /// the entered window and the terminal tab is selected
        /// (1.3.3 — see the type comment). Maintained by
        /// makeUIView/updateUIView; the tap handler and the
        /// entry-focus edge trigger key off it.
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

        // MARK: Tap (focus / clear selection / blank-area dismiss)

        @objc func terminalTapped(_ sender: UITapGestureRecognizer) {
            guard let view = sender.view as? TerminalView else { return }
            // 1.3.2: a plain tap dismisses an active selection
            // first, through the library's public accessors. The
            // library's own tap-to-clear sits behind its
            // first-responder guard (a tap spent on focusing returns
            // before the clearing branch), so on device the
            // selection box survived taps; this recogniser sees
            // every tap unconditionally, so the clear is
            // deterministic. A selection-adjusting drag is a pan,
            // not a tap, and never reaches this handler.
            if view.hasActiveSelection {
                view.clearSelection()
            }
            guard isActive else { return }
            if isBlankAreaTap(view: view, point: sender.location(in: view)) {
                // Blank area below the text: the tap dismisses the
                // keyboard (and any selection, cleared above).
                if view.isFirstResponder {
                    view.resignFirstResponder()
                }
            } else if !view.isFirstResponder {
                // 1.3.1: the app asks for focus itself (see the
                // type comment for why the library's tap-to-focus
                // cannot be relied on).
                view.becomeFirstResponder()
            }
        }

        /// Whether a tap landed in the empty area below the last
        /// line of text — the only place a tap dismisses the
        /// keyboard. Rules (an approximation, biased towards
        /// treating area as text so a text tap can never dismiss):
        /// - the window's content must fit within one screen
        ///   (SessionWindow.estimatedContentRows <= lastRows); with
        ///   more content than that, every visible row is text —
        ///   including when scrolled into scrollback — and no blank
        ///   area exists;
        /// - the view must be resting at its normal offset (not
        ///   scrolled up into history);
        /// - the tap's row (from the view height and the current
        ///   row count, the same geometry the grid is laid out by)
        ///   must be at least one full row BELOW the estimate's
        ///   last content row — the slack absorbs the estimate's
        ///   off-by-a-row cases (the prompt line itself counts as
        ///   content, and tapping IT is a text tap).
        private func isBlankAreaTap(view: TerminalView, point: CGPoint) -> Bool {
            let rows = window.lastRows
            guard rows > 0,
                  window.estimatedContentRows <= rows,
                  view.contentOffset.y <= 1,
                  view.bounds.height > 0
            else { return false }
            let cellHeight = view.bounds.height / CGFloat(rows)
            guard cellHeight > 0 else { return false }
            let tapRow = Int(floor(point.y / cellHeight))
            return tapRow >= window.estimatedContentRows + 1
        }

        // MARK: TerminalViewDelegate

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            // 1.3.4: while a PowerShell session's startup answer
            // gate is active (see SessionWindow), drop chunks that
            // are unambiguously terminal-generated ANSWERS to the
            // startup questions (ConPTY's DA/status handshake,
            // PSReadLine's cursor-position query, focus reports).
            // SwiftTerm funnels those answers through this very
            // delegate (Terminal.sendResponse -> tdel.send), and
            // delivered late they land in PSReadLine's first
            // ReadLine as editing keys and surface as executed
            // garbage commands. The matcher below only recognises
            // answer shapes — a real keystroke (single keys, IME
            // text, key encodings like ESC[A or ESC[OR) can never
            // equal one — so user input is neither dropped nor
            // delayed, in the gate or out of it.
            if window.isStartupAnswerGateActive,
               Self.isTerminalAnswer(data) {
                return
            }
            // Live mode: keystrokes (and IME commits, and the library
            // menu's Paste) go to the agent verbatim. A CR in the
            // stream means the user submitted a line: light the
            // waiting indicator until output comes back.
            if data.contains(0x0D) {
                window.markAwaitingResponse()
            }
            client.sendInput(sessionID: window.session.id, bytes: data)
        }

        /// Whether a delegate chunk is a terminal-generated answer
        /// to a host query, as opposed to user input. The shapes are
        /// exactly the ones SwiftTerm 1.99.6's sendResponse call
        /// sites produce (Terminal.swift: cmdSendDeviceAttributes,
        /// cmdDeviceStatus, the DECRQM handler, the Kitty keyboard
        /// query handler, XTWINOPS reports, OSC colour reports, DCS
        /// request replies, and setTerminalFocus for focus reports):
        ///   ESC [ I / ESC [ O            focus in / out (mode 1004)
        ///   ESC [ ?65;…c                 primary device attributes
        ///   ESC [ >65;…c                 secondary device attributes
        ///   ESC [ 0n                     DSR "terminal OK"
        ///   ESC [ r;cR                   cursor position report
        ///   ESC [ ?…n / ESC [ ?…;…;1R    DEC status reports
        ///   ESC [ …$y                    mode report (DECRQM reply)
        ///   ESC [ ?…u                    Kitty keyboard flags reply
        ///   ESC [ d;…t                   window size reports
        ///   ESC ] …                      OSC replies (colours, …)
        ///   ESC P …                      DCS replies (termcap, …)
        /// User-originated chunks never match: typed text does not
        /// begin with these sequences, and the library's key
        /// encodings end in other finals (arrows ~A/B/C/D, F-keys
        /// ~ or letters like ESC[OR for F3 — no ';' parameter, so
        /// the CPR shape does not claim it).
        static func isTerminalAnswer(_ data: ArraySlice<UInt8>) -> Bool {
            let b = [UInt8](data)
            guard b.count >= 3, b[0] == 0x1B else { return false }
            // Focus reports are the only three-byte answers.
            if b == [0x1B, 0x5B, 0x49] || b == [0x1B, 0x5B, 0x4F] {
                return true // ESC [ I / ESC [ O
            }
            switch b[1] {
            case 0x5D, 0x50: // ']' OSC reply, 'P' DCS reply
                return true
            case 0x5B: // '[' CSI reply
                return isCSIAnswer(b)
            default:
                return false
            }
        }

        private static func isCSIAnswer(_ b: [UInt8]) -> Bool {
            var i = 2
            var prefix: UInt8 = 0
            if i < b.count, b[i] == 0x3F || b[i] == 0x3E { // '?' or '>'
                prefix = b[i]
                i += 1
            }
            let paramStart = i
            while i < b.count,
                  (0x30...0x39).contains(b[i]) || b[i] == 0x3B { // 0-9 ;
                i += 1
            }
            let params = b[paramStart..<i]
            // DECRQM reply: parameters, then "$y".
            if i + 1 < b.count, b[i] == 0x24, b[i + 1] == 0x79 {
                return true
            }
            guard i == b.count - 1 else { return false }
            switch b[i] {
            case 0x63: // 'c' — device attributes (DA1 / DA2)
                return true
            case 0x6E: // 'n' — status reports: ESC[0n, ESC[?10n, …
                return prefix == 0x3F || params.elementsEqual([0x30])
            case 0x52: // 'R' — cursor position: ESC[r;cR, ESC[?r;c;1R
                return params.contains(0x3B)
            case 0x75: // 'u' — Kitty keyboard flags: ESC[?flags u
                return prefix == 0x3F
            case 0x74: // 't' — window reports: ESC[8;r;ct, ESC[4;h;wt
                return params.contains(0x3B)
            default:
                return false
            }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            // 1.3.5 deferred attach (see makeUIView): the first
            // sizeChanged means this view's terminal has reached
            // real geometry — hand it to the window now, so the
            // history rebuild is parsed at the final width instead
            // of the 80-col default (upstream reflow issue #494).
            if attachedView !== source {
                attachedView = source
                window.attachView(source)
            }
            // 1.3.5: the scroll gate also holds output while a
            // resize sweep is in flight (see SessionWindow).
            window.noteTerminalResized()
            // AgentClient coalesces, and since 1.3.5 forwards only
            // the first report per connection and cols changes:
            // during a keyboard animation this fires for every
            // intermediate layout pass, none of which reaches the
            // agent (see AgentClient.sendResize).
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
