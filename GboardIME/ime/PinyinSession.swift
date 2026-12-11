// PinyinSession — pure composition logic, no IMKit dependency.
// Used by GboardInputController and directly by tests.

import Foundation

/// Callback protocol for UI actions (insertText, setMarkedText, candidate display).
protocol PinyinSessionDelegate: AnyObject {
    func sessionContextBeforeInput() -> String
    func sessionInsertText(_ text: String)
    func sessionSetMarkedText(_ text: String)
    /// Composition with candidates selected but not yet committed before
    /// the remaining pinyin.
    func sessionSetMarkedText(_ pinyin: String, converted: String)
    func sessionShowCandidates(
        _ candidates: [String],
        pinyin: PinyinReading,
        selectedIndex: Int,
        canGoPrevious: Bool,
        canGoNext: Bool
    )
    func sessionHideCandidates()
}

extension PinyinSessionDelegate {
    func sessionContextBeforeInput() -> String { "" }
    func sessionSetMarkedText(_ pinyin: String, converted: String) {
        sessionSetMarkedText(converted + pinyin)
    }
}

/// Result of handling a key action.
enum KeyResult {
    case handled        // IME consumed the key
    case passThrough    // let the system handle it
    case commitAndPass  // committed text, then pass key through
}

class PinyinSession {
    private let preferences: Preferences
    private var preferencesObserver: NSObjectProtocol?
    private var dictionaryObservers: [NSObjectProtocol] = []
    private var candidatePageSize: Int
    private var contextEnabled: Bool
    private var pinyinDisplayMode: PinyinDisplayMode
    private var fuzzyPinyinMask: UInt32
    private var shortcutsEnabled: Bool
    private var shuangpinKeyCorrectionEnabled: Bool
    private var pinyinCorrectionEnabled: Bool
    private var chaiziEnabled: Bool
    private var requestedPinyinScheme: PinyinScheme
    private var traditionalEnabled: Bool
    private var correctionStyle: CorrectionStyle
    private var correctionAlignment: CorrectionAlignment

    var isTraditional: Bool {
        get { preferences.isTraditional }
        set {
            guard preferences.isTraditional != newValue else { return }
            preferences.isTraditional = newValue
        }
    }

    init(preferences: Preferences = .shared) {
        self.preferences = preferences
        candidatePageSize = preferences.candidatePageSize.rawValue
        contextEnabled = preferences.contextEnabled
        pinyinDisplayMode = preferences.pinyinDisplayMode
        fuzzyPinyinMask = gboard_get_fuzzy_pinyin()
        shortcutsEnabled = gboard_get_shortcuts_enabled()
        pinyinCorrectionEnabled = gboard_get_pinyin_correction()
        chaiziEnabled = preferences.chaiziEnabled
        requestedPinyinScheme = preferences.pinyinScheme
        traditionalEnabled = preferences.isTraditional
        correctionStyle = preferences.correctionStyle
        correctionAlignment = preferences.correctionAlignment
        shuangpinKeyCorrectionEnabled = preferences.shuangpinKeyCorrectionEnabled
        gboard_set_shuangpin_key_correction(shuangpinKeyCorrectionEnabled)
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: Preferences.didChangeNotification, object: preferences, queue: nil
        ) { [weak self] _ in
            self?.preferencesDidChange()
        }
        dictionaryObservers = [UserDictionary.didClearNotification,
                               UserDictionary.didChangeNotification,
                               ShortcutStore.didChangeNotification].map { name in
            NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                self?.userDictionaryDidChange()
            }
        }
    }

    private func userDictionaryDidChange() {
        lastLearning = nil
        dismissPredictions()
        if isComposing {
            invalidatePendingLearning()
            fetchCandidates()
            updateMarkedText()
        }
    }

    deinit {
        if let observer = preferencesObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        dictionaryObservers.forEach { NotificationCenter.default.removeObserver($0) }
        preferences.endPinyinComposition(self)
    }

    private func preferencesDidChange() {
        if requestedPinyinScheme != preferences.pinyinScheme {
            requestedPinyinScheme = preferences.pinyinScheme
            dismissPredictions()
        }
        let displayModeChanged = pinyinDisplayMode != preferences.pinyinDisplayMode
        pinyinDisplayMode = preferences.pinyinDisplayMode
        if !preferences.learningEnabled && isComposing {
            invalidatePendingLearning()
        }
        let chaiziChanged = chaiziEnabled != preferences.chaiziEnabled
        chaiziEnabled = preferences.chaiziEnabled
        let pageSizeChanged = candidatePageSize != preferences.candidatePageSize.rawValue
        candidatePageSize = preferences.candidatePageSize.rawValue
        let contextChanged = contextEnabled != preferences.contextEnabled
        contextEnabled = preferences.contextEnabled
        let traditionalChanged = traditionalEnabled != preferences.isTraditional
        traditionalEnabled = preferences.isTraditional
        let readingChanged = correctionStyle != preferences.correctionStyle ||
            correctionAlignment != preferences.correctionAlignment
        correctionStyle = preferences.correctionStyle
        correctionAlignment = preferences.correctionAlignment
        // Compare with this session's copy: another session may already
        // have updated the shared engine flag.
        let keyCorrectionChanged = shuangpinKeyCorrectionEnabled !=
            preferences.shuangpinKeyCorrectionEnabled
        shuangpinKeyCorrectionEnabled = preferences.shuangpinKeyCorrectionEnabled
        gboard_set_shuangpin_key_correction(shuangpinKeyCorrectionEnabled)
        let fuzzyChanged = !preferences.fuzzyPinyinApplyFailed &&
            fuzzyPinyinMask != preferences.fuzzyPinyinMask
        if fuzzyChanged {
            guard gboard_set_fuzzy_pinyin(preferences.fuzzyPinyinMask) else {
                NSLog("Unable to update fuzzy pinyin: mask=%u", preferences.fuzzyPinyinMask)
                return
            }
            fuzzyPinyinMask = preferences.fuzzyPinyinMask
            dismissPredictions()
        }
        let shortcutsChanged = !preferences.shortcutsApplyFailed &&
            shortcutsEnabled != preferences.shortcutsEnabled
        if shortcutsChanged {
            guard gboard_set_shortcuts_enabled(preferences.shortcutsEnabled) else {
                NSLog("Unable to update shortcuts: enabled=%d", preferences.shortcutsEnabled)
                return
            }
            shortcutsEnabled = preferences.shortcutsEnabled
            dismissPredictions()
        }

        let pinyinCorrectionChanged = !preferences.pinyinCorrectionApplyFailed &&
            pinyinCorrectionEnabled != preferences.pinyinCorrectionEnabled
        if pinyinCorrectionChanged {
            guard gboard_set_pinyin_correction(preferences.pinyinCorrectionEnabled) else {
                NSLog("Unable to update pinyin correction: enabled=%d",
                      preferences.pinyinCorrectionEnabled)
                return
            }
            pinyinCorrectionEnabled = preferences.pinyinCorrectionEnabled
        }

        if contextChanged {
            contextBeforeInput = ""
            predictionContext = ""
            for i in selections.indices {
                selections[i].predictionContextBefore = ""
            }
            dismissPredictions()
            if !contextEnabled {
                _ = gboard_update_input_context("", "", "")
            }
        }
        if !preferences.predictionsEnabled {
            dismissPredictions()
        }
        if isComposing {
            if traditionalChanged {
                candidates = displayCandidates()
            }
            if displayModeChanged || traditionalChanged {
                updateMarkedText()
            }
            if contextChanged || fuzzyChanged || shortcutsChanged ||
                keyCorrectionChanged || pinyinCorrectionChanged {
                fetchCandidates()
                updateMarkedText()
            } else if pageSizeChanged || chaiziChanged ||
                        (traditionalChanged && chaiziTotal > 0) {
                candidatePage = 0
                fillCandidatePage()
            } else if traditionalChanged || displayModeChanged || readingChanged {
                notifyCandidates()
            }
        } else if isPredicting {
            if traditionalChanged {
                predictions = enginePredictions.map(toTraditionalIfEnabled)
            }
            if pageSizeChanged {
                predictionPage = 0
            }
            if traditionalChanged || pageSizeChanged {
                notifyPredictions()
            }
        }
    }

    private(set) var composition = ""
    /// Display candidates (converted to Traditional when enabled).
    private(set) var candidates: [String] = []
    /// Original Simplified candidates from the engine, used for user dictionary learning.
    private var engineCandidates: [String] = []
    /// User-defined shortcut phrases are committed exactly as entered.
    private var verbatimCandidates: [Bool] = []
    private(set) var selectedIndex = 0
    private(set) var candidatePage = 0
    private(set) var hasNextPage = false

    /// Next-word predictions shown after a commit while nothing is composing.
    private(set) var predictions: [String] = []
    private var enginePredictions: [String] = []
    private(set) var predictionPage = 0
    private var predictionContext = ""
    var isPredicting: Bool { !predictions.isEmpty }
    private static let maxPredictions = 50

    private func displayCandidates() -> [String] {
        zip(engineCandidates, verbatimCandidates).map { text, verbatim in
            verbatim ? text : toTraditionalIfEnabled(text)
        }
    }

    func toTraditionalIfEnabled(_ text: String) -> String {
        guard preferences.isTraditional else { return text }
        return Self.toTraditional(text)
    }

    static func toTraditional(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return (text as NSString).applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? text
    }

    static func toSimplified(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        return (text as NSString).applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? text
    }

    /// The engine works in Simplified Chinese. Client text only needs
    /// normalizing in Traditional mode; Simplified text such as 乾隆 or
    /// 显著 must reach the engine unchanged.
    func engineContext(_ text: String) -> String {
        Self.engineContext(text, traditional: preferences.isTraditional)
    }

    static func engineContext(_ text: String, traditional: Bool) -> String {
        traditional ? toSimplified(text) : text
    }

    /// Predictions on the current page, selectable with 1-9.
    var visiblePredictions: [String] {
        let start = predictionPage * candidatePageSize
        guard start < predictions.count else { return [] }
        let end = min(start + candidatePageSize, predictions.count)
        return Array(predictions[start..<end])
    }

    weak var delegate: PinyinSessionDelegate?

    // MARK: - Chinese punctuation

    private static let punctuationMap: [Character: String] = [
        ",": "，", ".": "。", "?": "？", "!": "！",
        ":": "：", ";": "；", "\\": "、",
        "(": "（", ")": "）",
        "[": "【", "]": "】",
        "<": "《", ">": "》",
        "^": "……", "_": "——",
        "$": "￥", "~": "～",
    ]

    /// Paired punctuation: toggles between opening and closing forms.
    private static let pairedPunctuation: [Character: (String, String)] = [
        "\"": ("\u{201C}", "\u{201D}"),  // " "
        "'":  ("\u{2018}", "\u{2019}"),  // ' '
    ]

    private var doubleQuoteOpen = true
    private var singleQuoteOpen = true
    private var pendingLearningText = ""
    private var pendingLearningTokens: [String] = []
    private var pendingLearningTypes: [Int32] = []
    private var pendingLearningValid = true
    private var pendingLearningInvalidated = false

    // MARK: - Key actions (called by InputController or test harness)

    func appendLetter(_ ch: String) -> KeyResult {
        if composition.isEmpty {
            lastLearning = nil
            preferences.beginPinyinComposition(self)
            dismissPredictions()
            let rawContext = preferences.contextEnabled
                ? delegate?.sessionContextBeforeInput() ?? "" : ""
            contextBeforeInput = engineContext(rawContext)
        }
        composition += ch
        if selections.isEmpty {
            if !appendInPlace(ch) { fetchCandidates() }
        } else {
            // Extend the input after the converted part, as Gboard does.
            guard gboard_append(ch) else {
                composition.removeLast()
                return .handled
            }
            inputsAfterSelection += 1
            refillCandidates()
        }
        updateMarkedText()
        return .handled
    }

    func deleteBack() -> KeyResult {
        guard !composition.isEmpty else { return .passThrough }
        // Like Gboard's operation stack, Backspace undoes the selection
        // once the input typed after it is deleted.
        if let last = selections.last,
           inputsAfterSelection == 0 ||
            composition.filter({ $0 != "'" }).count <= last.consumedLetters {
            undoLastSelection()
            return .handled
        }
        let removed = composition.removeLast()
        if !selections.isEmpty {
            // Delete natively so converted selections survive.
            if removed == "'" {
                if !composition.hasSuffix("'") {
                    let position = Int32(composition.filter { $0 != "'" }.count)
                    separatorPositions.removeAll { $0 == position }
                    _ = gboard_set_separator(position, 0)  // 0 = NO_SEPARATOR
                }
            } else if !gboard_delete_last_input() {
                composition.append(removed)
                return .handled
            }
            inputsAfterSelection = max(0, inputsAfterSelection - 1)
            if gboard_input_edges_stale() {
                fetchCandidates()
            } else {
                refillCandidates()
            }
            updateMarkedText()
            return .handled
        }
        if removed == "'" {
            // Recalculate separator positions from remaining composition
            separatorPositions = []
            var letterCount: Int32 = 0
            for c in composition {
                if c == "'" { separatorPositions.append(letterCount) }
                else { letterCount += 1 }
            }
        }
        if composition.isEmpty {
            cancel()
        } else {
            if removed == "'" || !deleteInPlace() { fetchCandidates() }
            updateMarkedText()
        }
        return .handled
    }

    func commitRawPinyin() -> KeyResult {
        guard !composition.isEmpty else { return .passThrough }
        delegate?.sessionInsertText(convertedText + remainingComposition)
        reset()
        return .handled
    }

    func selectCurrent() -> KeyResult {
        if composition.isEmpty && isPredicting {
            return selectPrediction(index: 0)
        }
        guard !composition.isEmpty else { return .passThrough }
        guard !candidates.isEmpty else {
            // No candidates — commit raw pinyin
            return commitRawPinyin()
        }
        return selectCandidate(index: selectedIndex)
    }

    @discardableResult
    func selectCandidate(index: Int) -> KeyResult {
        guard index >= 0 && index < candidates.count else {
            return selectCurrent()
        }
        let text = candidates[index]
        guard let engineIndex = engineIndex(forVisible: index) else {
            return commitChaizi(text, tableText: engineCandidates[index])
        }
        let engineText = index < engineCandidates.count
            ? engineCandidates[index] : engineContext(text)
        lastLearning = nil

        // Get the vertex range BEFORE selecting (like Android does)
        let consumed = Int(gboard_get_candidate_consumed(Int32(engineIndex)))

        // Capture this segment before selection mutates the engine state.
        let tokenCount = preferences.learningEnabled
            ? gboard_user_dict_extract_token_count(Int32(engineIndex)) : 0
        let letterCount = composition.filter { $0 != "'" }.count
        let selection = ConvertedSelection(
            compositionCount: composition.count,
            preparedLetters: selections.first?.preparedLetters ?? preparedLetterCount,
            consumedLetters: consumed,
            engineText: engineText,
            verbatim: index < verbatimCandidates.count && verbatimCandidates[index],
            inputsBefore: inputsAfterSelection,
            committedBefore: committedInComposition,
            predictionContextBefore: predictionContext,
            learningTextBefore: pendingLearningText,
            learningTokensBefore: pendingLearningTokens,
            learningTypesBefore: pendingLearningTypes,
            learningValidBefore: pendingLearningValid)
        if committedInComposition.isEmpty {
            predictionContext = contextBeforeInput
        }
        committedInComposition += engineText
        accumulateLearningSegment(text: engineText,
                                  engineIndex: engineIndex,
                                  tokenCount: Int(tokenCount))

        let convertedBefore = gboard_get_converted_count()
        let selected = gboard_select(Int32(engineIndex))

        if consumed > 0 && consumed < letterCount {
            guard selected else {
                restore(selection)
                return .handled
            }
            guard gboard_get_converted_count() == convertedBefore + 1 else {
                // The engine converted without a recorded range; decode again
                // so the native state matches the remaining selections.
                restore(selection)
                fetchCandidates()
                updateMarkedText()
                return .handled
            }
            // Keep the selection in the composition, like Gboard, so
            // Backspace can still restore its pinyin.
            selections.append(selection)
            inputsAfterSelection = 0
            // An odd-length selection re-pairs the remaining Shuangpin keys,
            // so their swapped-key edges must be added again.
            if gboard_input_edges_stale() {
                fetchCandidates()
            } else {
                refillCandidates()
            }
            if !candidates.isEmpty {
                updateMarkedText()
                return .handled
            }
            // Undecodable remainder: commit its letters rather than drop them.
            let raw = remainingComposition.filter { $0 != "'" }
            delegate?.sessionInsertText(convertedText + raw)
            committedInComposition += raw
        } else {
            commitPendingLearning()
            delegate?.sessionInsertText(convertedText + text)
        }
        let committedContext = predictionContext + committedInComposition
        reset()
        showPredictions(context: committedContext)
        return .handled
    }

    func selectNumber(_ n: Int) -> KeyResult {
        guard n >= 1 && n <= 9 else { return .passThrough }
        if composition.isEmpty && isPredicting {
            let result = selectPrediction(index: n - 1)
            if result == .passThrough { dismissPredictions() }
            return result
        }
        guard !composition.isEmpty else { return .passThrough }
        guard n <= candidates.count else { return .handled }
        return selectCandidate(index: n - 1)
    }

    // MARK: - Next-word prediction

    /// Commits a prediction and chains the next one, like Gboard's
    /// AbstractHmmChineseDecodeProcessor.Z(): plain commit, no learning.
    @discardableResult
    func selectPrediction(index: Int) -> KeyResult {
        let visible = visiblePredictions
        guard composition.isEmpty, index >= 0, index < visible.count else {
            return .passThrough
        }
        let text = visible[index]
        lastLearning = nil
        let absolute = predictionPage * candidatePageSize + index
        let engineText = absolute < enginePredictions.count
            ? enginePredictions[absolute] : engineContext(text)
        delegate?.sessionInsertText(text)
        showPredictions(context: predictionContext + engineText)
        return .handled
    }

    func dismissPredictions() {
        guard isPredicting else { return }
        predictions = []
        enginePredictions = []
        predictionPage = 0
        predictionContext = ""
        delegate?.sessionHideCandidates()
    }

    func previousPredictionPage() {
        guard isPredicting, predictionPage > 0 else { return }
        predictionPage -= 1
        notifyPredictions()
    }

    func nextPredictionPage() {
        guard isPredicting,
              (predictionPage + 1) * candidatePageSize < predictions.count
        else { return }
        predictionPage += 1
        notifyPredictions()
    }

    /// `context` is engine text (Simplified), not text read from the client.
    func showPredictions(context: String) {
        predictions = []
        enginePredictions = []
        predictionPage = 0
        predictionContext = context
        defer {
            if !isPredicting {
                predictionContext = ""
                delegate?.sessionHideCandidates()
            }
        }
        guard preferences.predictionsEnabled, !context.isEmpty else { return }

        context.withCString { _ = gboard_set_context($0) }
        let maxCount = Self.maxPredictions
        var bufs = [UnsafeMutablePointer<CChar>?](repeating: nil, count: maxCount)
        let count = Int(gboard_get_predictions(&bufs, Int32(maxCount)))
        for i in 0..<count {
            if let ptr = bufs[i] {
                enginePredictions.append(String(cString: ptr))
                free(ptr)
            }
        }
        predictions = enginePredictions.map(toTraditionalIfEnabled)
        if isPredicting { notifyPredictions() }
    }

    private func notifyPredictions() {
        delegate?.sessionShowCandidates(
            visiblePredictions,
            pinyin: .empty,
            selectedIndex: 0,
            canGoPrevious: predictionPage > 0,
            canGoNext: (predictionPage + 1) * candidatePageSize
                < predictions.count
        )
    }

    func moveLeft() -> KeyResult {
        guard !composition.isEmpty && !candidates.isEmpty else { return .passThrough }
        if selectedIndex > 0 {
            selectedIndex -= 1
            notifyCandidates()
        } else if candidatePage > 0 {
            _ = previousPage()
            selectedIndex = candidates.count - 1
            notifyCandidates()
        }
        return .handled
    }

    func moveRight() -> KeyResult {
        guard !composition.isEmpty && !candidates.isEmpty else { return .passThrough }
        if selectedIndex < candidates.count - 1 {
            selectedIndex += 1
            notifyCandidates()
        } else {
            _ = nextPage()
        }
        return .handled
    }

    func previousPage() -> KeyResult {
        guard !composition.isEmpty && candidatePage > 0 else { return .handled }
        candidatePage -= 1
        fillCandidatePage()
        return .handled
    }

    func nextPage() -> KeyResult {
        guard !composition.isEmpty && !candidates.isEmpty else { return .passThrough }
        guard hasNextPage else { return .handled }
        candidatePage += 1
        fillCandidatePage()
        return .handled
    }

    func cancel() {
        delegate?.sessionSetMarkedText("")
        reset()
    }

    var isComposing: Bool { !composition.isEmpty }

    // MARK: - Punctuation

    /// Returns true if the character has a Chinese punctuation mapping.
    static func isPunctuation(_ ch: Character) -> Bool {
        punctuationMap[ch] != nil || pairedPunctuation[ch] != nil
    }

    /// Returns the Chinese punctuation for the given character, or nil if not mapped.
    func chinesePunctuation(for ch: Character) -> String? {
        if let mapped = Self.punctuationMap[ch] {
            return mapped
        }
        if let pair = Self.pairedPunctuation[ch] {
            if ch == "\"" {
                let result = doubleQuoteOpen ? pair.0 : pair.1
                doubleQuoteOpen.toggle()
                return result
            } else {
                let result = singleQuoteOpen ? pair.0 : pair.1
                singleQuoteOpen.toggle()
                return result
            }
        }
        return nil
    }

    /// Handles a punctuation key: commits composition if needed, then inserts Chinese punctuation.
    /// Exception: apostrophe while composing sets a separator in the engine (e.g. xi'an).
    func handlePunctuation(_ ch: Character) -> KeyResult {
        if ch == ";" && isComposing && usesSemicolonForPinyin {
            return appendLetter(";")
        }
        if (ch == "'" || ch == "\u{2019}" || ch == "\u{2018}") && isComposing {
            composition += "'"
            if !selections.isEmpty { inputsAfterSelection += 1 }
            // Track separator at the vertex matching the letter count up to this apostrophe
            let vertexPos = Int32(composition.filter { $0 != "'" }.count)
            if !separatorPositions.contains(vertexPos) {
                separatorPositions.append(vertexPos)
            }
            _ = gboard_set_separator(vertexPos, 1)  // 1 = TOKEN_SEPARATOR
            refillCandidates()
            updateMarkedText()
            return .handled
        }
        guard preferences.chinesePunctuationEnabled else {
            return commitAndInsert(String(ch))
        }
        guard let punct = chinesePunctuation(for: ch) else { return .passThrough }
        finishComposition()
        // Text now follows the learned word, so Delete must not unlearn it.
        lastLearning = nil
        dismissPredictions()
        delegate?.sessionInsertText(punct)
        return .handled
    }

    private var usesSemicolonForPinyin: Bool {
        let scheme = gboard_get_pinyin_scheme()
        return scheme == HMM_PINYIN_SHUANGPIN_MS ||
            scheme == HMM_PINYIN_SHUANGPIN_ZIGUANG
    }

    // MARK: - Non-letter while composing

    /// Commits every remaining segment so a boundary key never leaves an
    /// active composition behind after a partial candidate pick.
    private func finishComposition() {
        var rounds = 0
        while isComposing && rounds < 32 {
            let before = (composition, selections.count)
            _ = selectCurrent()
            if composition == before.0 && selections.count == before.1 { break }
            rounds += 1
        }
        if isComposing {
            _ = commitRawPinyin()
        }
    }

    /// Drops all state owned by a client that IMKit no longer routes to,
    /// clearing its marked text first. Call while the old client is current.
    func handleClientSwitch() {
        lastLearning = nil
        if isComposing && !selections.isEmpty {
            // Selected text was already chosen; keep it like a commit.
            delegate?.sessionInsertText(convertedText)
            reset()
        } else if isComposing {
            cancel()
        } else {
            dismissPredictions()
        }
    }

    func commitAndPassThrough() -> KeyResult {
        guard !composition.isEmpty else { return .passThrough }
        finishComposition()
        lastLearning = nil
        dismissPredictions()
        return .commitAndPass
    }

    /// Commits the composition and then inserts `text` itself; a key passed
    /// through after a commit would be swallowed by `handle`. Not composing,
    /// the key passes through unchanged.
    func commitAndInsert(_ text: String) -> KeyResult {
        guard !composition.isEmpty else { return .passThrough }
        finishComposition()
        lastLearning = nil
        dismissPredictions()
        delegate?.sessionInsertText(text)
        return .handled
    }

    /// Whether a key's text is a printable character the IME can insert,
    /// rather than a control or AppKit function key (U+F700–U+F8FF).
    static func isInsertableKeyText(_ text: String) -> Bool {
        guard text.count == 1 else { return false }
        return text.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0) &&
                !(0xF700...0xF8FF).contains($0.value)
        }
    }

    // MARK: - Pinyin segmentation

    /// Reading text from the engine's current segment/token structure.
    private(set) var segmentedPinyin: String = ""

    private func updateSegmentation() {
        guard !composition.isEmpty else { segmentedPinyin = ""; return }
        var buffer = [CChar](repeating: 0, count: 256)
        if gboard_get_segmented_pinyin(&buffer, Int32(buffer.count)) > 0 {
            segmentedPinyin = String(cString: buffer)
        } else {
            segmentedPinyin = String(remainingComposition.filter { $0 != "'" })
        }

        if composition.hasSuffix("'") && !segmentedPinyin.hasSuffix("'") {
            segmentedPinyin += "'"
        }
    }

    // MARK: - User dictionary learning

    private func accumulateLearningSegment(text: String, engineIndex: Int,
                                           tokenCount: Int) {
        guard preferences.learningEnabled, gboard_user_dict_is_ready() else {
            pendingLearningValid = false
            return
        }
        guard tokenCount > 0 else {
            pendingLearningValid = false
            return
        }

        var tokenStrings: [String] = []
        var types: [Int32] = []

        for i in 0..<tokenCount {
            var tokBuf = [CChar](repeating: 0, count: 16)
            var typeVal: Int32 = 0
            if gboard_user_dict_get_token(Int32(engineIndex), Int32(i), &tokBuf, &typeVal) {
                let s = String(cString: tokBuf)
                if !s.isEmpty {
                    tokenStrings.append(s)
                    types.append(typeVal)
                }
            }
        }

        guard tokenStrings.count == tokenCount, types.count == tokenCount else {
            pendingLearningValid = false
            return
        }

        pendingLearningText += text
        pendingLearningTokens.append(contentsOf: tokenStrings)
        pendingLearningTypes.append(contentsOf: types)
    }

    private func commitPendingLearning() {
        guard preferences.learningEnabled, pendingLearningValid,
              !pendingLearningText.isEmpty,
              !pendingLearningTokens.isEmpty,
              pendingLearningTokens.count == pendingLearningTypes.count else {
            return
        }

        let learned = pendingLearningTokens.withCString2DArray { cTokens in
            pendingLearningTypes.withUnsafeMutableBufferPointer { cTypes in
                pendingLearningText.withCString { cValue in
                    gboard_user_dict_learn(
                        cTokens, cTypes.baseAddress!,
                        Int32(pendingLearningTokens.count), cValue, true)
                }
            }
        }
        if learned {
            lastLearning = LearnedCommit(
                tokens: pendingLearningTokens,
                types: pendingLearningTypes,
                text: pendingLearningText
            )
        }
    }

    /// The most recent learned commit, undoable by the next Delete.
    /// Mirrors Gboard's AbstractHmmChineseDecodeProcessor learning record.
    private struct LearnedCommit {
        let tokens: [String]
        var types: [Int32]
        let text: String
    }

    private var lastLearning: LearnedCommit?

    var canUndoLearning: Bool { lastLearning != nil }

    /// Forgets the undo record; any key other than Delete makes it stale.
    func forgetLearningUndo() {
        lastLearning = nil
    }

    /// Like Gboard's Backspace after a commit: decrements the learned entry
    /// once. Returns true if the dictionary was updated. The caller still
    /// lets the Delete key remove the text.
    @discardableResult
    func undoLastLearning() -> Bool {
        guard var learned = lastLearning else { return false }
        lastLearning = nil
        guard !isComposing, preferences.learningEnabled,
              gboard_user_dict_is_ready() else { return false }
        let rawContext = preferences.contextEnabled
            ? delegate?.sessionContextBeforeInput() ?? "" : ""
        guard Self.contextEndsWith(engineContext(rawContext),
                                   learned.text) else { return false }
        let count = Int32(learned.tokens.count)
        return learned.tokens.withCString2DArray { cTokens in
            learned.types.withUnsafeMutableBufferPointer { cTypes in
                learned.text.withCString { cValue in
                    gboard_user_dict_unlearn(
                        cTokens, cTypes.baseAddress!, count, cValue)
                }
            }
        }
    }

    /// True when `context` (a bounded trailing window, possibly empty when
    /// unavailable) is consistent with `text` being just before the caret.
    static func contextEndsWith(_ context: String, _ text: String) -> Bool {
        guard !context.isEmpty else { return true }
        let overlap = min(context.count, text.count)
        return context.suffix(overlap) == text.suffix(overlap)
    }

    // MARK: - Removing learned candidates

    /// Removes the selected candidate if it came only from the user
    /// dictionary, like Gboard's DELETE_CANDIDATE action. The candidate
    /// list is refilled on the same input; the change is saved later.
    @discardableResult
    func removeSelectedCandidate() -> Bool {
        guard isComposing, selectedIndex >= 0,
              selectedIndex < candidates.count else { return false }
        guard let engineIndex = engineIndex(forVisible: selectedIndex),
              gboard_user_dict_remove_candidate(Int32(engineIndex)) else {
            return false
        }
        let previousSelection = selectedIndex
        if gboard_user_dict_decoder_refresh_pending() {
            // After a save the decoder still holds the old snapshot and
            // would refill the removed word; re-decode to refresh it.
            let page = candidatePage
            fetchCandidates()
            if page > 0 {
                candidatePage = page
                fillCandidatePage()
            }
        } else {
            fillCandidatePage()
        }
        var selection = previousSelection
        if candidates.isEmpty && candidatePage > 0 {
            // The removed word was alone on the last page; stay nearby.
            candidatePage -= 1
            fillCandidatePage()
            selection = candidates.count - 1
        }
        if !candidates.isEmpty {
            selectedIndex = max(0, min(selection, candidates.count - 1))
            notifyCandidates()
        }
        updateMarkedText()
        return true
    }

    // MARK: - u-mode character composition

    /// Input and script the cached matches were looked up for.
    private var chaiziInput: (text: String, traditional: Bool)?
    private var chaiziMatches: [ChaiziDictionary.Match] = []
    /// Composed characters listed before the engine's candidates.
    private var chaiziTotal = 0
    private var pageChaizi: [ChaiziDictionary.Match] = []

    /// In full pinyin no syllable starts with `u`, so a leading `u` spells
    /// a character by its components, like Sogou's u-mode. The engine's
    /// candidates, such as English words, still follow the matches.
    private func currentChaiziMatches() -> [ChaiziDictionary.Match] {
        guard chaiziEnabled, selections.isEmpty, composition.first == "u",
              gboard_get_pinyin_scheme() == HMM_PINYIN_FULL else { return [] }
        let input = String(composition.dropFirst())
        let traditional = preferences.isTraditional
        if chaiziInput?.text != input || chaiziInput?.traditional != traditional {
            chaiziInput = (input, traditional)
            var matches = ChaiziDictionary.shared.lookup(input)
            if traditional {
                // The table lists pairs such as 骉 and 驫 that convert alike.
                var shown: Set<String> = []
                matches = matches.filter {
                    shown.insert(toTraditionalIfEnabled($0.character)).inserted
                }
            }
            chaiziMatches = matches
        }
        return chaiziMatches
    }

    /// Engine candidate index for a visible candidate; nil for a composed
    /// character.
    private func engineIndex(forVisible index: Int) -> Int? {
        let global = candidatePage * candidatePageSize + index
        return global < chaiziTotal ? nil : global - chaiziTotal
    }

    /// Commits a composed character for the whole input. It is not learned:
    /// the engine has no tokens for the component spelling. Predictions use
    /// the table's character, as converting back may not restore it.
    private func commitChaizi(_ text: String, tableText: String) -> KeyResult {
        lastLearning = nil
        let context = contextBeforeInput + tableText
        delegate?.sessionInsertText(text)
        reset()
        showPredictions(context: context)
        return .handled
    }

    static func chaiziReading(_ match: ChaiziDictionary.Match) -> PinyinReading {
        var text = "u " + match.readings.joined(separator: "'")
        let toned = ChaiziDictionary.tonedReading(of: match.character)
        if !toned.isEmpty { text += "  (\(toned))" }
        return .plain(text)
    }

    // MARK: - Internal

    func reset() {
        composition = ""
        candidates = []
        engineCandidates = []
        verbatimCandidates = []
        selectedIndex = 0
        candidatePage = 0
        hasNextPage = false
        separatorPositions = []
        contextBeforeInput = ""
        pendingLearningText = ""
        pendingLearningTokens = []
        pendingLearningTypes = []
        pendingLearningValid = true
        pendingLearningInvalidated = false
        committedInComposition = ""
        selections = []
        inputsAfterSelection = 0
        preparedLetterCount = 0
        predictions = []
        enginePredictions = []
        predictionPage = 0
        predictionContext = ""
        chaiziInput = nil
        chaiziMatches = []
        chaiziTotal = 0
        pageChaizi = []
        gboard_reset()
        delegate?.sessionHideCandidates()
        preferences.endPinyinComposition(self)
    }

    /// Separator vertex positions set by user apostrophes.
    private var separatorPositions: [Int32] = []
    private var contextBeforeInput = ""
    /// Text committed from the current composition across segmented picks.
    private var committedInComposition = ""

    /// A candidate selected for part of the input. Like Gboard's partial
    /// selection, it stays in the composition before the remaining pinyin
    /// until everything is selected, and Backspace right after it restores
    /// its pinyin.
    private struct ConvertedSelection {
        let compositionCount: Int
        /// Input length that chose the engine, kept while selections exist.
        let preparedLetters: Int
        let consumedLetters: Int
        let engineText: String
        let verbatim: Bool
        /// Input operations after the previous selection.
        let inputsBefore: Int
        let committedBefore: String
        var predictionContextBefore: String
        let learningTextBefore: String
        let learningTokensBefore: [String]
        let learningTypesBefore: [Int32]
        let learningValidBefore: Bool
    }
    private var selections: [ConvertedSelection] = []
    /// Letters and separators typed after the last selection.
    private var inputsAfterSelection = 0
    /// Input length last used to choose the engine.
    private var preparedLetterCount = 0
    /// Engine input generation after this session last decoded its input;
    /// in-place edits require that no other reset happened since.
    private var decodedGeneration = UInt64.max

    /// Selected text shown before the remaining pinyin.
    var convertedText: String {
        selections.map {
            $0.verbatim ? $0.engineText : toTraditionalIfEnabled($0.engineText)
        }.joined()
    }

    /// Composition after the last selection, without leading separators.
    var remainingComposition: String {
        guard let consumed = selections.last?.consumedLetters else {
            return composition
        }
        var letters = 0
        var rest = Substring(composition)
        while letters < consumed, let first = rest.first {
            if first != "'" { letters += 1 }
            rest = rest.dropFirst()
        }
        return String(rest.drop { $0 == "'" })
    }

    private func updateMarkedText() {
        delegate?.sessionSetMarkedText(segmentedPinyin, converted: convertedText)
    }

    private func restore(_ selection: ConvertedSelection) {
        committedInComposition = selection.committedBefore
        predictionContext = selection.predictionContextBefore
        pendingLearningText = selection.learningTextBefore
        pendingLearningTokens = selection.learningTokensBefore
        pendingLearningTypes = selection.learningTypesBefore
        pendingLearningValid = selection.learningValidBefore &&
            !pendingLearningInvalidated
    }

    /// Learning can no longer be trusted for this composition, even if a
    /// selection made before the change is undone.
    private func invalidatePendingLearning() {
        pendingLearningValid = false
        pendingLearningInvalidated = true
    }

    private func undoLastSelection() {
        guard let last = selections.popLast() else { return }
        inputsAfterSelection = last.inputsBefore
        if gboard_unconvert_last() {
            restore(last)
            if gboard_input_edges_stale() {
                fetchCandidates()
            } else {
                refillCandidates()
            }
        } else {
            restore(selections.first ?? last)
            selections = []
            inputsAfterSelection = 0
            fetchCandidates()
        }
        updateMarkedText()
    }

    private func fetchCandidates() {
        contextBeforeInput.withCString { context in
            _ = gboard_set_context(context)
        }
        // Append only letters (skip apostrophes)
        let letters = Array(composition.filter { $0 != "'" })
        var appended = 0
        func restart(preparing count: Int) {
            String(letters.prefix(count)).withCString { gboard_prepare_input($0) }
            preparedLetterCount = count
            gboard_reset()
            appended = 0
        }

        // Re-decode in chunks, re-selecting each converted candidate at its
        // boundary so changed settings keep the selections. The engine chosen
        // for the first selection stays, so the candidates still match.
        func appendLetters(upTo end: Int) -> Bool {
            guard end > appended else { return true }
            // Restore user-set separators before the letters after them, as
            // typing does, so input edges cannot span a separator.
            let boundaries = separatorPositions.map(Int.init)
                .filter { $0 > appended && $0 < end }.sorted() + [end]
            for boundary in boundaries where boundary > appended {
                guard gboard_append(String(letters[appended..<boundary])) else {
                    return false
                }
                if separatorPositions.contains(Int32(boundary)) {
                    gboard_set_separator(Int32(boundary), 1)
                }
                appended = boundary
            }
            return true
        }
        let replayed = selections
        selections = []
        restart(preparing: replayed.first.map {
            min($0.preparedLetters, letters.count)
        } ?? letters.count)
        var untracked = false
        for selection in replayed {
            guard selection.consumedLetters <= letters.count,
                  appendLetters(upTo: selection.consumedLetters) else {
                restore(selection)
                break
            }
            let result = reselect(selection)
            guard result == .selected else {
                restore(selection)
                untracked = result == .untracked
                break
            }
            selections.append(selection)
        }
        // Inputs after dropped selections now follow the last kept one.
        inputsAfterSelection += replayed.dropFirst(selections.count)
            .reduce(0) { $0 + $1.inputsBefore }
        if untracked && !replayed.isEmpty {
            // The engine converted without a recorded range; drop them all.
            restore(replayed[0])
            selections = []
        }
        if selections.isEmpty {
            inputsAfterSelection = 0
        }
        if selections.isEmpty && !replayed.isEmpty {
            // Start over without selections from a known state.
            restart(preparing: letters.count)
        }
        guard appendLetters(upTo: letters.count) else {
            candidates = []
            engineCandidates = []
            verbatimCandidates = []
            delegate?.sessionHideCandidates()
            return
        }
        decodedGeneration = gboard_input_generation()
        candidatePage = 0
        fillCandidatePage()
    }

    /// Appends typed letters to the decoded input, as Gboard does, instead
    /// of decoding the whole composition again. Fails when the decoder does
    /// not hold the rest of the composition or would change with its length.
    private func appendInPlace(_ text: String) -> Bool {
        let letters = composition.filter { $0 != "'" }.count
        // The first letters always restart, so the decoder adopts the
        // composition's context and any pending settings.
        guard !text.isEmpty, !text.contains("'"), letters > text.count,
              gboard_can_edit_in_place(decodedGeneration,
                                       Int32(letters - text.count),
                                       Int32(letters)),
              gboard_append(text) else { return false }
        preparedLetterCount = letters
        refillCandidates()
        return true
    }

    /// Deletes the last letter natively, like Gboard's deleteInputRange.
    private func deleteInPlace() -> Bool {
        let letters = composition.filter { $0 != "'" }.count
        guard letters > 0,
              gboard_can_edit_in_place(decodedGeneration, Int32(letters + 1),
                                       Int32(letters)),
              gboard_delete_last_input() else { return false }
        preparedLetterCount = letters
        refillCandidates()
        return true
    }

    /// Selects the candidate matching a converted selection after its
    /// input is decoded again.
    private enum ReselectResult { case selected, notFound, untracked }

    private func reselect(_ selection: ConvertedSelection) -> ReselectResult {
        let pageSize: Int32 = 100
        let converted = gboard_get_converted_count()
        var offset: Int32 = 0
        while true {
            var bufs = [UnsafeMutablePointer<CChar>?](repeating: nil, count: Int(pageSize))
            let count = Int(gboard_get_candidates_page(&bufs, offset, pageSize))
            defer { bufs.prefix(count).forEach { free($0) } }
            for i in 0..<count {
                let index = offset + Int32(i)
                guard let ptr = bufs[i],
                      String(cString: ptr) == selection.engineText,
                      Int(gboard_get_candidate_consumed(index)) ==
                        selection.consumedLetters else { continue }
                guard gboard_select(index) else { return .notFound }
                return gboard_get_converted_count() == converted + 1
                    ? .selected : .untracked
            }
            guard count == Int(pageSize) else { return .notFound }
            offset += pageSize
        }
    }

    /// Refill candidates on current engine state (no reset), used after setting a separator.
    private func refillCandidates() {
        candidatePage = 0
        fillCandidatePage()
    }

    private func fillCandidatePage() {
        let maxCount = candidatePageSize + 1
        let offset = candidatePage * candidatePageSize
        let matches = currentChaiziMatches()
        let chaizi = offset < matches.count
            ? Array(matches[offset..<min(matches.count, offset + maxCount)]) : []
        let engineOffset = max(0, offset - matches.count)
        let engineCount = maxCount - chaizi.count
        var bufs = [UnsafeMutablePointer<CChar>?](repeating: nil, count: maxCount)
        let count = engineCount > 0 ? Int(gboard_get_candidates_page(
            &bufs, Int32(engineOffset), Int32(engineCount))) : 0
        defer { bufs.prefix(count).forEach { free($0) } }

        var results = chaizi.map(\.character)
        for i in 0..<count {
            if let ptr = bufs[i] {
                results.append(String(cString: ptr))
            }
        }

        hasNextPage = results.count > candidatePageSize
        chaiziTotal = matches.count
        pageChaizi = Array(chaizi.prefix(candidatePageSize))
        engineCandidates = Array(results.prefix(candidatePageSize))
        // The table is Simplified, so composed characters convert like
        // engine candidates in Traditional mode.
        verbatimCandidates = engineCandidates.indices.map { index in
            guard let engineIndex = engineIndex(forVisible: index) else { return false }
            return shortcutsEnabled && gboard_is_shortcut_candidate(Int32(engineIndex))
        }
        candidates = displayCandidates()
        selectedIndex = 0
        updateSegmentation()
        notifyCandidates()
    }

    private func notifyCandidates() {
        selectedCandidateRemovable = !candidates.isEmpty &&
            selectedIndex < candidates.count &&
            engineIndex(forVisible: selectedIndex).map {
                gboard_user_dict_is_candidate_removable(Int32($0))
            } ?? false
        if candidates.isEmpty {
            pinyinReading = .empty
            delegate?.sessionHideCandidates()
        } else {
            pinyinReading = readingForSelectedCandidate()
            delegate?.sessionShowCandidates(
                candidates,
                pinyin: preferences.pinyinDisplayMode == .candidateWindow
                    ? pinyinReading.styled(preferences.correctionStyle) : .empty,
                selectedIndex: selectedIndex,
                canGoPrevious: candidatePage > 0,
                canGoNext: hasNextPage
            )
        }
    }

    /// True when Shift+Delete can remove the highlighted candidate.
    private(set) var selectedCandidateRemovable = false

    /// Reading shown in the candidate window for the selected candidate.
    private(set) var pinyinReading = PinyinReading.empty

    /// Uses the corrected token spellings when the engine's pinyin corrector
    /// produced the selected candidate; otherwise the plain segmentation.
    private func readingForSelectedCandidate() -> PinyinReading {
        let fallback = PinyinReading.plain(segmentedPinyin)
        guard selectedIndex < candidates.count else { return fallback }
        if selectedIndex < pageChaizi.count {
            return Self.chaiziReading(pageChaizi[selectedIndex])
        }
        guard let visibleEngineIndex = engineIndex(forVisible: selectedIndex) else {
            return fallback
        }
        let engineIndex = Int32(visibleEngineIndex)
        let maxTokens = 64
        var tokens = [HmmTokenReading](repeating: HmmTokenReading(), count: maxTokens)
        let tokenCount = Int(gboard_get_corrected_candidate_reading(
            engineIndex, &tokens, Int32(maxTokens)))
        guard tokenCount > 0 else { return fallback }

        var spans: [PinyinReading.Span] = []
        var consumedLetters = 0
        var previousLatin = false
        for token in tokens.prefix(tokenCount) {
            let typed = Self.tokenText(token.raw)
            let corrected = Self.tokenText(token.normalized)
            let isLatin = token.language == Int32(HMM_TOKEN_LANGUAGE_LATIN)
            // English words arrive as single-letter tokens; keep them joined,
            // matching hmm_engine_get_segmented_pinyin().
            if !spans.isEmpty && !(isLatin && previousLatin) {
                spans.append(.init(text: "'", isCorrected: false))
            }
            if corrected.lowercased() == typed.lowercased() {
                spans.append(.init(text: isLatin ? typed : corrected, isCorrected: false))
            } else {
                spans += Self.correctionSpans(
                    typed: typed, corrected: corrected,
                    alignment: preferences.correctionAlignment)
            }
            consumedLetters += typed.count
            previousLatin = isLatin
        }

        // Keep the engine's segmentation for letters after this candidate.
        var letters = 0
        var rest = Substring(segmentedPinyin)
        while letters < consumedLetters, let first = rest.first {
            if first != "'" { letters += 1 }
            rest = rest.dropFirst()
        }
        let remainder = rest.drop { $0 == "'" }
        if !remainder.isEmpty {
            spans.append(.init(text: "'" + remainder, isCorrected: false))
        } else if rest.hasSuffix("'") {
            spans.append(.init(text: "'", isCorrected: false))
        }
        return PinyinReading(spans: spans)
    }

    /// LCS permits insertions/deletions; restricted DL (OSA) also permits
    /// substitutions and adjacent transpositions, each costing one edit.
    /// Swapped letters appear in corrected order, both highlighted; deletions
    /// are struck out and replacements strike the old letter before the new.
    static func correctionSpans(
        typed: String, corrected: String, alignment: CorrectionAlignment = .lcs
    ) -> [PinyinReading.Span] {
        let a = Array(typed), b = Array(corrected)
        let lowerA = a.map { $0.lowercased() }, lowerB = b.map { $0.lowercased() }
        // A cost of two preserves LCS alignment, with deletion winning ties.
        let replacementCost = alignment == .dl ? 1 : 2
        var distance = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1),
                               count: a.count + 1)
        for i in 0...a.count { distance[i][b.count] = a.count - i }
        for j in 0...b.count { distance[a.count][j] = b.count - j }
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                let substitution = lowerA[i] == lowerB[j] ? 0 : replacementCost
                distance[i][j] = min(distance[i + 1][j] + 1,
                                     distance[i][j + 1] + 1,
                                     distance[i + 1][j + 1] + substitution)
                if alignment == .dl, i + 1 < a.count, j + 1 < b.count,
                   lowerA[i] == lowerB[j + 1], lowerA[i + 1] == lowerB[j] {
                    distance[i][j] = min(distance[i][j], distance[i + 2][j + 2] + 1)
                }
            }
        }

        var spans: [PinyinReading.Span] = []
        func append(_ c: Character, corrected: Bool, typo: Bool) {
            if let last = spans.last, last.isCorrected == corrected, last.isTypo == typo {
                spans[spans.count - 1] = .init(text: last.text + String(c),
                                               isCorrected: corrected, isTypo: typo)
            } else {
                spans.append(.init(text: String(c), isCorrected: corrected, isTypo: typo))
            }
        }
        var i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, lowerA[i] == lowerB[j] {
                append(b[j], corrected: false, typo: false); i += 1; j += 1
            } else if alignment == .dl, i + 1 < a.count, j + 1 < b.count,
                      lowerA[i] == lowerB[j + 1], lowerA[i + 1] == lowerB[j],
                      distance[i][j] == distance[i + 2][j + 2] + 1 {
                append(b[j], corrected: true, typo: false)
                append(b[j + 1], corrected: true, typo: false)
                i += 2; j += 2
            } else if i < a.count, distance[i][j] == distance[i + 1][j] + 1 {
                append(a[i], corrected: false, typo: true); i += 1
            } else if alignment == .dl, i < a.count, j < b.count,
                      distance[i][j] == distance[i + 1][j + 1] + 1 {
                append(a[i], corrected: false, typo: true)
                append(b[j], corrected: true, typo: false)
                i += 1; j += 1
            } else {
                append(b[j], corrected: true, typo: false); j += 1
            }
        }
        return spans
    }

    private static func tokenText<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { bytes in
            let chars = bytes.bindMemory(to: CChar.self)
            let length = chars.firstIndex(of: 0) ?? chars.count
            return String(decoding: bytes.prefix(length), as: UTF8.self)
        }
    }
}

// MARK: - Helper: convert [String] to C string pointer array

extension Array where Element == String {
    func withCString2DArray<R>(_ body: (UnsafeMutablePointer<UnsafePointer<CChar>?>) -> R) -> R {
        let cStrings = self.map { strdup($0) }
        defer { cStrings.forEach { free($0) } }
        var ptrs: [UnsafePointer<CChar>?] = cStrings.map { ptr in
            ptr.map { UnsafePointer($0) }
        }
        return ptrs.withUnsafeMutableBufferPointer { buf in
            body(buf.baseAddress!)
        }
    }
}
