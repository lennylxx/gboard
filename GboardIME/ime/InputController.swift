import Carbon
import Cocoa
import InputMethodKit

/// The client-side text input property IMK exposes as TI application
/// property 6 (`onlyAllowRomanInputSources`). It is true in password fields
/// but, unlike property 3, not in a terminal with Secure Keyboard Entry on.
@objc private protocol TIApplicationPropertyProvider {
    @objc(getApplicationPropertyValue:)
    optional func getApplicationPropertyValue(_ tag: UInt) -> Any?
}

// MARK: - InputController

@objc(GboardInputController)
class GboardInputController: IMKInputController, PinyinSessionDelegate {

    private static var engineReady = false
    private let session = PinyinSession()
    private lazy var symbolPanel = SymbolPanel(session: session)
    private var candidateWindow: CandidateWindowController?

    /// true = Chinese input, false = English passthrough
    private var chineseMode = true
    private var shiftTracker = ShiftToggleTracker()
    private var preferencesObserver: NSObjectProtocol?

    override init!(server: IMKServer!, delegate: Any!, client: Any!) {
        super.init(server: server, delegate: delegate, client: client)
        symbolPanel.delegate = self
        Self.initEngineOnce()
        shiftTracker.isEnabled = Preferences.shared.shiftToggleEnabled
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: Preferences.didChangeNotification,
            object: Preferences.shared, queue: nil
        ) { [weak self] _ in
            guard let self = self else { return }
            self.shiftTracker.isEnabled = Preferences.shared.shiftToggleEnabled
            if !Preferences.shared.shiftToggleEnabled {
                self.chineseMode = true
            }
            if !Preferences.shared.contextEnabled {
                self.contextTracker.invalidate()
            }
        }
        imeLog("InputController init — server=\(String(describing: server))")
    }

    deinit {
        if let observer = preferencesObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private static func initEngineOnce() {
        guard !engineReady else { return }
        let bundle = Bundle.main
        let soPath = bundle.path(forResource: "libintegrated_shared_object", ofType: "so") ?? ""
        let packDir = bundle.resourcePath.map { $0 + "/hmmoemdata/current" } ?? ""

        // User data directory for persistent user dictionary
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory,
                                                   in: .userDomainMask).first
        let userDataDir = appSupport?.appendingPathComponent("GboardIME").path ?? ""

        imeLog("Engine init: so=\(soPath) pack=\(packDir) userData=\(userDataDir)")
        engineReady = gboard_init_with_user_data(soPath, packDir, userDataDir)
        imeLog("Engine ready: \(engineReady)")
        if engineReady {
            Preferences.shared.applyPinyinScheme()
            Preferences.shared.applyFuzzyPinyin()
            Preferences.shared.applyShortcuts()
            Preferences.shared.applyPinyinCorrection()
            if case .failure(let error) = ShortcutStore.shared.loadAndSync() {
                imeLog("Shortcuts sync failed: \(error)")
            }
        }

        if engineReady && gboard_user_dict_is_ready() {
            UserDictionary.shared.startAutomaticSaving()
        }
    }

    // ── Key handling ───────────────────────────────────────────────────────

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        flushPendingInsertion()
        switchClient(to: sender)

        // In a secure text field, pass keys through like Apple Pinyin does.
        // Key ups and modifier changes reuse the last key down's answer.
        if event.type == .keyDown {
            inPasswordField = Self.clientIsPasswordField(sender)
        }
        if inPasswordField {
            shiftTracker.cancelTracking()
            session.forgetLearningUndo()
            symbolPanel.dismiss()
            // Unconfirmed pinyin must never end up in a password.
            if session.isComposing {
                session.cancel()
            } else {
                session.dismissPredictions()
            }
            contextTracker.invalidate()
            return false
        }

        // ── Shift toggle detection ───────────────────────────────────────
        if event.type == .flagsChanged {
            if shiftTracker.handleFlagsChanged(keyCode: event.keyCode, modifierFlags: event.modifierFlags) == .shouldToggle {
                toggleChineseMode()
                return true
            }
            return false
        }

        if event.type == .keyUp {
            if shiftTracker.handleKeyUp(keyCode: event.keyCode) == .shouldToggle {
                toggleChineseMode()
                return true
            }
            return false
        }

        guard event.type == .keyDown else { return false }
        insertion.isHandlingKeyDown = true
        defer {
            insertion.isHandlingKeyDown = false
            if insertion.pending != nil {
                DispatchQueue.main.async { [weak self] in
                    self?.flushPendingInsertion()
                }
            }
        }
        imeLog("handle: keyCode=\(event.keyCode) chars='\(event.characters ?? "")' composition='\(session.composition)' chinese=\(chineseMode)")

        shiftTracker.handleKeyDown(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
        // Shift key itself as keyDown — ignore
        if event.keyCode == 56 || event.keyCode == 60 { return false }

        // Only a Delete right after a learned commit may undo that learning.
        if event.keyCode != 51 || session.isComposing || !chineseMode {
            session.forgetLearningUndo()
        }

        // ── English mode: pass everything through ────────────────────────
        if !chineseMode {
            contextTracker.invalidate()
            return false
        }

        // ── Chinese mode ─────────────────────────────────────────────────
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let keyCode = event.keyCode
        let chars = event.characters ?? ""
        let charsIgnoring = (event.charactersIgnoringModifiers ?? "").lowercased()

        // Chinese-mode shortcuts:
        // 1. Command + Shift + F -> Toggle Simplified / Traditional
        if flags == [.command, .shift], keyCode == 3 || charsIgnoring == "f" {
            toggleTraditional()
            return true
        }

        // 2. Ctrl + 1 or Option + ?/ (with or without Shift) -> Toggle ?123 Symbols Mode
        let isOptionSlashOrQuestion = (flags == .option || flags == [.option, .shift]) &&
            (keyCode == 44 || charsIgnoring == "?" || charsIgnoring == "/")
        if (flags == .control && (keyCode == 18 || charsIgnoring == "1")) ||
           isOptionSlashOrQuestion {
            shiftTracker.cancelTracking()
            symbolPanel.toggle()
            return true
        }

        let symbolPanelWasOpen = symbolPanel.isOpen
        if symbolPanel.isOpen {
            // Arrows carry .numericPad/.function, keypad digits .numericPad.
            let modifiers = flags.subtracting([.capsLock, .numericPad, .function])
            let key = SymbolPanelKey(
                keyCode: keyCode, characters: chars, plain: modifiers.isEmpty,
                vertical: Preferences.shared.candidateLayout == .vertical)
            if symbolPanel.handle(key) { return true }
        }

        let result: KeyResult

        // Predictions take Space, 1-9 and -/= paging; any other key
        // dismisses them and is handled normally.
        if session.isPredicting {
            if keyCode == 53 {
                session.dismissPredictions()
                return true
            }
            if flags.isEmpty || flags == .capsLock {
                switch keyCode {
                case 49:
                    return session.selectCurrent() == .handled
                case 27:
                    session.previousPredictionPage()
                    return true
                case 24:
                    session.nextPredictionPage()
                    return true
                default:
                    break
                }
                if let n = Int(chars), n >= 1 && n <= 9 {
                    if session.selectNumber(n) == .handled { return true }
                    contextTracker.invalidate()
                    return false
                }
            }
            session.dismissPredictions()
        }

        // Arrows carry .numericPad/.function; modified arrows edit text.
        let plainArrow = flags.subtracting([.capsLock, .numericPad, .function]).isEmpty
        switch keyCode {
        case 53: // Escape
            let wasComposing = session.isComposing
            session.cancel()
            return wasComposing
        case 36, 76: // Return / Enter — commit raw pinyin
            result = session.commitRawPinyin()
        case 51 where session.isComposing &&
                flags.subtracting(.capsLock) == .shift: // Shift+Delete
            // The panel hid the candidates; never remove one unseen.
            if symbolPanelWasOpen { return true }
            if !session.removeSelectedCandidate() {
                NSSound.beep()
            }
            return true
        case 51: // Delete
            if !session.isComposing {
                // Like Gboard, only a plain Backspace unlearns; Option or
                // Command+Delete edit more text, so just drop the record.
                if flags.subtracting(.capsLock).isEmpty {
                    session.undoLastLearning()
                } else {
                    session.forgetLearningUndo()
                }
            }
            result = session.deleteBack()
        case 123: // Left arrow
            result = session.moveLeft()
        case 124: // Right arrow
            result = session.moveRight()
        case 126 where session.isComposing && plainArrow &&
                Preferences.shared.candidateLayout == .vertical: // Up arrow
            result = session.moveLeft()
        case 125 where session.isComposing && plainArrow &&
                Preferences.shared.candidateLayout == .vertical: // Down arrow
            result = session.moveRight()
        case 27 where session.isComposing && (flags.isEmpty || flags == .capsLock): // -
            result = session.previousPage()
        case 24 where session.isComposing && (flags.isEmpty || flags == .capsLock): // =
            result = session.nextPage()
        case 49 where session.isComposing: // Space
            result = session.selectCurrent()
        default:
            // Number keys 1-9 while composing
            if session.isComposing, let n = Int(chars), n >= 1 && n <= 9 {
                result = session.selectNumber(n)
            }
            // Chinese punctuation mapping (before modifier check — Shift produces ? " ^ $ etc.)
            else if chars.count == 1,
                    let ch = chars.first,
                    (flags.isEmpty || flags == .capsLock || flags == .shift || flags == [.shift, .capsLock]),
                    PinyinSession.isPunctuation(ch) {
                result = session.handlePunctuation(ch)
            }
            // Shifted printable keys while composing: commit, then insert
            else if session.isComposing,
                    flags == .shift || flags == [.shift, .capsLock],
                    PinyinSession.isInsertableKeyText(chars) {
                result = session.commitAndInsert(chars)
            }
            // Ignore modifier-only combos
            else if !(flags.isEmpty || flags == .capsLock) {
                contextTracker.invalidate()
                return false
            }
            // Accept a-z for Pinyin
            else if chars.count == 1,
                    let scalar = chars.unicodeScalars.first,
                    scalar.value >= 97 && scalar.value <= 122 {
                result = session.appendLetter(chars)
            }
            // Non-letter while composing: commit, then insert a printable key
            else if session.isComposing {
                result = PinyinSession.isInsertableKeyText(chars)
                    ? session.commitAndInsert(chars)
                    : session.commitAndPassThrough()
            } else {
                contextTracker.invalidate()
                return false
            }
        }

        if case .passThrough = result {
            contextTracker.invalidate()
        }
        return result != .passThrough
    }

    /// Only input methods in the secure keyboard input source list receive
    /// keys in password fields. Each query is a synchronous round trip to
    /// the client, so it runs only while secure event input is enabled.
    private static func clientIsPasswordField(
        _ sender: Any?, requireSecureInput: Bool = true
    ) -> Bool {
        guard !requireSecureInput || IsSecureEventInputEnabled(),
              let client = sender as AnyObject?,
              let value = client.getApplicationPropertyValue?(6) as? NSNumber
        else { return false }
        return value.boolValue
    }

    /// Commits the raw pinyin, unless the field may have become a password
    /// field. A page can turn a text field into one mid-composition; the
    /// client then finishes the composition before the field reports it, so
    /// the query skips the secure input prefilter. On deactivation the field
    /// cannot report it yet at all, so any secure input discards the pinyin.
    private func finishComposition(for sender: Any?, deactivating: Bool = false) {
        guard session.isComposing else { return }
        let secure = deactivating
            ? IsSecureEventInputEnabled()
            : Self.clientIsPasswordField(sender, requireSecureInput: false)
        if secure {
            session.cancel()
        } else {
            _ = session.commitRawPinyin()
        }
    }

    /// Drops composition and prediction state that belongs to another client
    /// so it can never be committed into the wrong document.
    private func switchClient(to sender: Any?) {
        if clientTracker.update(to: sender as AnyObject?) {
            symbolPanel.dismiss()
            session.handleClientSwitch()
            contextTracker.invalidate()
            windowAnchor = nil
            clientWindowLevel = nil
            inPasswordField = false
            insertion.clientChanged()
        }
        currentClient = sender
    }

    private func toggleChineseMode() {
        session.forgetLearningUndo()
        symbolPanel.dismiss()
        session.dismissPredictions()
        if session.isComposing {
            _ = session.commitRawPinyin()
        }
        chineseMode.toggle()
        imeLog("Mode switched to \(chineseMode ? "Chinese" : "English")")
    }

    // ── PinyinSessionDelegate ────────────────────────────────────────────

    private var currentClient: Any?
    /// Where the candidate window was last anchored in this client; a
    /// trusted prediction caret advances it along a prediction chain.
    private var windowAnchor: NSRect?
    /// The client's window level, queried once per client because each
    /// query is a synchronous round trip to the client process.
    private var clientWindowLevel: Int?
    /// Whether the client's focused field was a password field at the last
    /// key down.
    private var inPasswordField = false
    private var contextTracker = SessionContextTracker()
    private var clientTracker = SessionClientTracker()
    private var insertion = DeferredTextInsertion<AnyObject>()

    func sessionContextBeforeInput() -> String {
        guard Preferences.shared.contextEnabled else { return "" }
        let clientContext: String?
        var inputContext: SessionInputContext?
        var selection = NSRange(location: NSNotFound, length: 0)
        if let client = currentClient as? IMKTextInput {
            selection = client.selectedRange()
            inputContext = SessionContextRetriever.retrieveInputContext(
                selection: selection
            ) {
                client.attributedSubstring(from: $0)
            }
            clientContext = inputContext.map {
                SessionContextRetriever.trailingContext(
                    in: $0.beforeSelection
                )
            } ?? SessionContextRetriever.retrieve(selection: selection) {
                client.attributedSubstring(from: $0)
            }
        } else {
            clientContext = nil
        }
        let context = contextTracker.resolve(clientContext: clientContext)
        updateNativeInputContext(
            inputContext ?? SessionInputContext(
                beforeSelection: context,
                selectedText: "",
                afterSelection: ""
            )
        )
        let source = clientContext == nil ? "fallback" : "client"
        imeLog(
            "Context: selection=(\(selection.location),\(selection.length)) " +
            "source=\(source) utf16=\((context as NSString).length)"
        )
        return context
    }

    /// Single characters typed by a key down are marked first; see
    /// `DeferredTextInsertion`.
    func sessionInsertText(_ text: String) {
        guard let client = currentClient as? IMKTextInput else { return }
        for step in insertion.insert(text, into: client as AnyObject) {
            perform(step)
        }
    }

    private func flushPendingInsertion() {
        if let step = insertion.flush() {
            perform(step)
        }
    }

    private func perform(_ step: DeferredTextInsertion<AnyObject>.Step) {
        guard let client = step.client as? IMKTextInput else { return }
        let replacement = NSRange(location: NSNotFound, length: 0)
        switch step.kind {
        case .mark:
            client.setMarkedText(step.text,
                                 selectionRange: NSRange(location: step.text.utf16.count, length: 0),
                                 replacementRange: replacement)
        case .insert:
            client.insertText(step.text, replacementRange: replacement)
        }
        // Context is reported once the text shows, marked or not, so the
        // next predictions already see it; a flush reports nothing new.
        if Preferences.shared.contextEnabled && !step.newText.isEmpty {
            contextTracker.recordInsertedText(step.newText)
            updateNativeInputContext(from: client)
        }
    }

    private func updateNativeInputContext(from client: IMKTextInput) {
        guard Preferences.shared.contextEnabled else { return }
        let selection = client.selectedRange()
        guard let context = SessionContextRetriever.retrieveInputContext(
            selection: selection,
            attributedSubstring: { client.attributedSubstring(from: $0) }
        ) else {
            return
        }
        updateNativeInputContext(context)
    }

    private func updateNativeInputContext(_ context: SessionInputContext) {
        let traditional = Preferences.shared.isTraditional
        let beforeText = PinyinSession.engineContext(
            context.beforeSelection, traditional: traditional)
        let selectedText = PinyinSession.engineContext(
            context.selectedText, traditional: traditional)
        let afterText = PinyinSession.engineContext(
            context.afterSelection, traditional: traditional)
        beforeText.withCString { before in
            selectedText.withCString { selected in
                afterText.withCString { after in
                    _ = gboard_update_input_context(before, selected, after)
                }
            }
        }
    }

    func sessionSetMarkedText(_ text: String) {
        sessionSetMarkedText(text, converted: "")
    }

    func sessionSetMarkedText(_ text: String, converted: String) {
        flushPendingInsertion()
        guard let client = currentClient as? IMKTextInput else { return }
        let markedText = text == SymbolPanel.placeholder
            ? "\u{200B}"
            : Preferences.shared.pinyinDisplayMode.markedText(
                for: text, converted: converted)
        insertion.markedTextChanged(isEmpty: markedText.isEmpty)
        if markedText.isEmpty {
            client.setMarkedText("",
                                 selectionRange: NSRange(location: 0, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        } else {
            let attrs = mark(forStyle: kTSMHiliteSelectedRawText,
                             at: NSRange(location: NSNotFound, length: 0))
            let str = NSAttributedString(string: markedText,
                                         attributes: attrs as? [NSAttributedString.Key: Any])
            // Keep the caret before a placeholder, as Squirrel does, so
            // terminals like iTerm2 do not move their cursor past it.
            let caret = markedText == "\u{200B}" ? 0 : markedText.utf16.count
            client.setMarkedText(str,
                                 selectionRange: NSRange(location: caret, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    func sessionShowCandidates(
        _ candidates: [String],
        pinyin: PinyinReading,
        selectedIndex: Int,
        canGoPrevious: Bool,
        canGoNext: Bool
    ) {
        if candidateWindow == nil {
            candidateWindow = CandidateWindowController()
        }
        candidateWindow?.update(
            candidates: candidates,
            pinyin: pinyin,
            selectedIndex: selectedIndex,
            selectedRemovable: !symbolPanel.isOpen && session.isComposing &&
                session.selectedCandidateRemovable,
            canGoPrevious: canGoPrevious,
            canGoNext: canGoNext,
            onSelect: { [weak self] idx in
                guard let self = self else { return }
                let session = self.session
                session.forgetLearningUndo()
                if self.symbolPanel.isOpen {
                    self.symbolPanel.select(index: idx)
                } else if session.isPredicting {
                    session.selectPrediction(index: idx)
                } else {
                    session.selectCandidate(index: idx)
                }
            },
            onPrevious: { [weak self] in
                guard let self = self else { return }
                let session = self.session
                if self.symbolPanel.isOpen {
                    self.symbolPanel.previousPage()
                } else if session.isPredicting {
                    session.previousPredictionPage()
                } else {
                    _ = session.previousPage()
                }
            },
            onNext: { [weak self] in
                guard let self = self else { return }
                let session = self.session
                if self.symbolPanel.isOpen {
                    self.symbolPanel.nextPage()
                } else if session.isPredicting {
                    session.nextPredictionPage()
                } else {
                    _ = session.nextPage()
                }
            },
            onOpenSettings: { [weak self] in
                self?.symbolPanel.dismiss()
                self?.session.dismissPredictions()
                self?.session.cancel()
                SettingsWindowController.shared.show()
            }
        )
        if let client = currentClient as? IMKTextInput {
            let rect = CandidateWindowController.anchorRect(
                isPrediction: session.isPredicting,
                caretRect: {
                    let location = client.selectedRange().location
                    guard location != NSNotFound else { return nil }
                    return client.firstRect(
                        forCharacterRange: NSRange(location: location, length: 0),
                        actualRange: nil)
                },
                markedTextRect: {
                    var rect = NSRect.zero
                    client.attributes(forCharacterIndex: 0,
                                      lineHeightRectangle: &rect)
                    return rect
                },
                previousAnchor: windowAnchor)
            if rect != .zero { windowAnchor = rect }
            let level = clientWindowLevel ?? Int(client.windowLevel())
            clientWindowLevel = level
            candidateWindow?.show(near: rect, clientLevel: level)
        }
    }

    func sessionHideCandidates() {
        candidateWindow?.close()
        candidateWindow = nil
    }

    // ── IMKit required ─────────────────────────────────────────────────────

    override func menu() -> NSMenu! {
        let menu = NSMenu(title: "GboardIME")
        menu.autoenablesItems = false

        let isTrad = Preferences.shared.isTraditional
        let tradItem = NSMenuItem(
            title: isTrad ? "切换为简体中文" : "切换为繁体中文",
            action: #selector(toggleTraditionalMenuAction(_:)),
            keyEquivalent: ""
        )
        tradItem.target = self
        menu.addItem(tradItem)

        let symItem = NSMenuItem(
            title: "标点与符号 (?123)",
            action: #selector(toggleSymbolsMenuAction(_:)),
            keyEquivalent: ""
        )
        symItem.target = self
        symItem.state = symbolPanel.isOpen ? .on : .off
        menu.addItem(symItem)

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(
            title: "设置…",
            action: #selector(showPreferences(_:)),
            keyEquivalent: ""
        )
        settingsItem.target = self
        menu.addItem(settingsItem)
        imeLog("Settings menu requested: \(menu.numberOfItems) item(s)")
        return menu
    }

    private func toggleTraditional() {
        shiftTracker.cancelTracking()
        Preferences.shared.toggleTraditional()
        imeLog("Traditional toggled to: \(Preferences.shared.isTraditional)")
    }

    @objc private func toggleTraditionalMenuAction(_ sender: Any!) {
        toggleTraditional()
    }

    @objc private func toggleSymbolsMenuAction(_ sender: Any!) {
        shiftTracker.cancelTracking()
        if !symbolPanel.isOpen && currentClient == nil {
            // Menu actions can arrive before any key event names a client;
            // without one the panel would be invisible yet capture keys.
            // A known client is kept so its composition is not cancelled.
            guard let client = client() else { return }
            switchClient(to: client)
        }
        if !chineseMode {
            chineseMode = true
        }
        symbolPanel.toggle()
    }

    override func showPreferences(_ sender: Any!) {
        SettingsWindowController.shared.show()
    }

    override func commitComposition(_ sender: Any!) {
        flushPendingInsertion()
        switchClient(to: sender)
        // Clients send this on clicks and caret moves; a later Backspace no
        // longer follows the learned commit.
        session.forgetLearningUndo()
        symbolPanel.dismiss()
        session.dismissPredictions()
        finishComposition(for: sender)
        // Focus may have moved to another field; the next key down re-checks.
        inPasswordField = false
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        // IMK may reuse a controller whose Shift toggle left it in English;
        // switching back to Gboard must always start in Chinese.
        shiftTracker.cancelTracking()
        if !chineseMode {
            chineseMode = true
            imeLog("Mode reset to Chinese on activation")
        }
    }

    override func deactivateServer(_ sender: Any!) {
        flushPendingInsertion()
        session.forgetLearningUndo()
        symbolPanel.dismiss()
        session.dismissPredictions()
        finishComposition(for: sender, deactivating: true)
        contextTracker.invalidate()
        candidateWindow?.close()
        candidateWindow = nil
        currentClient = nil
        windowAnchor = nil
        clientWindowLevel = nil
        inPasswordField = false
        insertion.clientChanged()
        clientTracker.clear()
        super.deactivateServer(sender)
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        let mask: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged]
        return Int(mask.rawValue)
    }

    override func candidates(_ sender: Any!) -> [Any]! { return [] }
}
