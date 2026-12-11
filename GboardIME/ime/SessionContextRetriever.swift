import Foundation

struct SessionInputContext {
    let beforeSelection: String
    let selectedText: String
    let afterSelection: String
}

enum SessionContextRetriever {
    static let maximumUTF16Length = 20
    static let maximumSnapshotUTF16Length = 50

    static func retrieve(
        selection: NSRange,
        attributedSubstring: (NSRange) -> NSAttributedString?
    ) -> String? {
        retrieveBeforeSelection(
            selection: selection,
            maximumLength: maximumUTF16Length,
            attributedSubstring: attributedSubstring
        )
    }

    static func retrieveInputContext(
        selection: NSRange,
        attributedSubstring: (NSRange) -> NSAttributedString?
    ) -> SessionInputContext? {
        guard selection.location != NSNotFound else { return nil }

        let before = retrieveBeforeSelection(
            selection: selection,
            maximumLength: maximumSnapshotUTF16Length,
            attributedSubstring: attributedSubstring
        )
        guard let before else { return nil }

        let selected: String
        if selection.length == 0 {
            selected = ""
        } else {
            guard let value = attributedSubstring(selection)?.string else {
                return nil
            }
            selected = value
        }

        let after = retrieveAfterSelection(
            selection: selection,
            maximumLength: maximumSnapshotUTF16Length,
            attributedSubstring: attributedSubstring
        ) ?? ""
        return SessionInputContext(
            beforeSelection: before,
            selectedText: selected,
            afterSelection: after
        )
    }

    private static func retrieveBeforeSelection(
        selection: NSRange,
        maximumLength: Int,
        attributedSubstring: (NSRange) -> NSAttributedString?
    ) -> String? {
        guard selection.location != NSNotFound else { return nil }
        guard selection.location > 0 else { return "" }

        let maximumRequestLength = min(
            maximumLength + 1,
            selection.location
        )
        for length in stride(
            from: maximumRequestLength,
            through: 1,
            by: -1
        ) {
            let range = NSRange(
                location: selection.location - length,
                length: length
            )
            guard let text = attributedSubstring(range)?.string else {
                continue
            }

            let suffix = trailingContext(in: text, maximumLength: maximumLength)
            if !suffix.isEmpty {
                return suffix
            }
        }
        return nil
    }

    private static func retrieveAfterSelection(
        selection: NSRange,
        maximumLength: Int,
        attributedSubstring: (NSRange) -> NSAttributedString?
    ) -> String? {
        let start = NSMaxRange(selection)
        for length in stride(
            from: maximumLength + 1,
            through: 1,
            by: -1
        ) {
            let range = NSRange(location: start, length: length)
            guard let text = attributedSubstring(range)?.string else {
                continue
            }
            return leadingContext(in: text, maximumLength: maximumLength)
        }
        return attributedSubstring(NSRange(location: start, length: 0)) == nil
            ? nil
            : ""
    }

    static func trailingContext(in text: String) -> String {
        trailingContext(in: text, maximumLength: maximumUTF16Length)
    }

    private static func trailingContext(
        in text: String,
        maximumLength: Int
    ) -> String {
        let utf16 = text as NSString
        var start = max(0, utf16.length - maximumLength)
        var end = utf16.length

        if start < end, isLowSurrogate(utf16.character(at: start)) {
            start += 1
        }
        if start < end, isHighSurrogate(utf16.character(at: end - 1)) {
            end -= 1
        }

        guard start < end else { return "" }
        return utf16.substring(with: NSRange(location: start, length: end - start))
    }

    private static func leadingContext(
        in text: String,
        maximumLength: Int
    ) -> String {
        let utf16 = text as NSString
        var end = min(utf16.length, maximumLength)
        if end > 0, isHighSurrogate(utf16.character(at: end - 1)) {
            end -= 1
        }
        guard end > 0 else { return "" }
        return utf16.substring(to: end)
    }

    private static func isHighSurrogate(_ unit: unichar) -> Bool {
        unit >= 0xd800 && unit <= 0xdbff
    }

    private static func isLowSurrogate(_ unit: unichar) -> Bool {
        unit >= 0xdc00 && unit <= 0xdfff
    }
}

/// Detects when IMKit starts routing events for a different text client.
struct SessionClientTracker {
    private(set) weak var current: AnyObject?

    /// Records `client` and returns true if it replaces a different one.
    mutating func update(to client: AnyObject?) -> Bool {
        let previous = current
        current = client
        guard let previous else { return false }
        return previous !== client
    }

    mutating func clear() {
        current = nil
    }
}

struct SessionContextTracker {
    private(set) var fallbackContext = ""

    mutating func resolve(clientContext: String?) -> String {
        guard let clientContext else {
            return fallbackContext
        }
        fallbackContext = clientContext
        return clientContext
    }

    mutating func recordInsertedText(_ text: String) {
        fallbackContext = SessionContextRetriever.trailingContext(
            in: fallbackContext + text
        )
    }

    mutating func invalidate() {
        fallbackContext = ""
    }
}

/// Decides when inserted text is first shown as marked text. Chromium
/// reports a key down whose only effect is inserting one UTF-16 unit, with
/// no marked text before or after, as that plain key, so xterm.js (the VS
/// Code terminal) types the key's own character, like an ASCII comma, and
/// drops the inserted text. Marked text at the end of the key down makes
/// Chromium report an IME key (keyCode 229) instead, so such text is marked
/// and inserted once the key down returns.
struct DeferredTextInsertion<Client: AnyObject> {
    enum Kind { case mark, insert }

    struct Step {
        let kind: Kind
        let text: String
        let client: Client
        /// The part of `text` not yet reported as typed context.
        let newText: String
    }

    private(set) var pending: (text: String, client: Client)?
    /// Whether the current client shows marked text this IME left there.
    private(set) var clientHasMarkedText = false
    var isHandlingKeyDown = false

    mutating func insert(_ text: String, into client: Client) -> [Step] {
        var steps: [Step] = []
        if let pending {
            self.pending = nil
            if pending.client === client {
                clientHasMarkedText = false
                return [Step(kind: .insert, text: pending.text + text,
                             client: client, newText: text)]
            }
            steps.append(Step(kind: .insert, text: pending.text,
                              client: pending.client, newText: ""))
            clientHasMarkedText = false
        }
        if isHandlingKeyDown && !clientHasMarkedText && text.utf16.count == 1 {
            pending = (text, client)
            clientHasMarkedText = true
            steps.append(Step(kind: .mark, text: text, client: client, newText: text))
        } else {
            clientHasMarkedText = false
            steps.append(Step(kind: .insert, text: text, client: client, newText: text))
        }
        return steps
    }

    /// Inserts the pending text, which was already reported as context.
    mutating func flush() -> Step? {
        guard let pending else { return nil }
        self.pending = nil
        clientHasMarkedText = false
        return Step(kind: .insert, text: pending.text, client: pending.client, newText: "")
    }

    /// Records marked text set for the current client; flush first.
    mutating func markedTextChanged(isEmpty: Bool) {
        clientHasMarkedText = !isEmpty
    }

    /// Forgets the marked text state when the client changes.
    mutating func clientChanged() {
        clientHasMarkedText = false
    }
}
