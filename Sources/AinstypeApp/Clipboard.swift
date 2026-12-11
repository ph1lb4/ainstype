import AinstypeCore
import AppKit
import CoreGraphics
import ApplicationServices
import os

/// Bookkeeping for restoring the user's clipboard after synthetic pastes.
/// Restores are delayed (see `Clipboard.restoreDelay`), so two dictations in
/// quick succession overlap: the second paste sees *our* transcription as the
/// "previous" clipboard, and the first restore could fire mid-paste. The ledger
/// keeps the original user clipboard across overlapping pastes and only lets
/// the latest paste's timer restore it.
struct RestoreLedger<Value> {
    private(set) var generation = 0
    private var hasPending = false
    private var pendingValue: Value?

    /// Record a paste about to happen; `previousClipboard` is what the
    /// clipboard held just before. Returns a generation token for `takeRestore`.
    /// While a restore is pending, the clipboard holds *our* transcription, so
    /// only the first overlapping paste captures the user's real clipboard.
    mutating func recordPaste(previousClipboard: Value?) -> Int {
        if !hasPending {
            hasPending = true
            pendingValue = previousClipboard
        }
        generation += 1
        return generation
    }

    /// The value the timer for paste `generation` should restore, or nil to do
    /// nothing (superseded by a newer paste, nothing pending, or the original
    /// clipboard was empty).
    mutating func takeRestore(for generation: Int) -> Value? {
        guard generation == self.generation, hasPending else { return nil }
        hasPending = false
        defer { pendingValue = nil }
        return pendingValue
    }

    /// Drop a pending restore so no timer can overwrite the clipboard again.
    /// Used when text is deliberately left on the clipboard for the user to
    /// paste by hand (a failed paste, "Copy Latest", the bubble's Copy button):
    /// restoring their old clipboard over it would throw the text away. Bumping
    /// the generation also neutralizes any timer already in flight.
    mutating func cancelPending() {
        hasPending = false
        pendingValue = nil
        generation += 1
    }
}

/// What could be determined about a synthetic paste after the fact. A posted
/// ⌘V is fire-and-forget, so "did it land?" has to be answered by watching the
/// focused accessibility element instead of by a return code.
enum PasteOutcome {
    /// The focused element visibly changed — the text is in the app.
    case delivered
    /// The app doesn't expose enough through accessibility to tell. Treated as
    /// success: assuming failure here would pop a bubble on every dictation in
    /// apps with custom text engines.
    case unknown
    /// Nothing could have received the paste (no focused element, or focus was
    /// on something that can't take text and didn't change).
    case failed
}

/// A cheap fingerprint of the focused text element, taken before and after a
/// paste to see whether anything actually changed.
///
/// Privacy: this never reads the focused field's *text*, only its character
/// count and caret position (`kAXNumberOfCharacters`, `kAXSelectedTextRange`).
/// Reading `kAXValue` would pull whatever the user has open — including
/// password fields — into this process.
struct FocusSnapshot {
    let element: AXUIElement?
    let role: String?
    /// Whether this element looks like something that accepts typed text.
    let textCapable: Bool
    let characterCount: Int?
    let caretLocation: Int?
    /// Set when no focused element was found but the frontmost app has a
    /// focused window. Electron and Chromium apps (Claude, Slack, VS Code…)
    /// keep their accessibility tree switched off, so their text fields never
    /// show up as focused even though ⌘V lands fine.
    var appHasFocusedWindow = false

    static func capture() -> FocusSnapshot {
        guard let element = focusedElement() else {
            return FocusSnapshot(
                element: nil, role: nil, textCapable: false, characterCount: nil, caretLocation: nil,
                appHasFocusedWindow: frontmostAppHasFocusedWindow()
            )
        }
        return FocusSnapshot(
            element: element,
            role: string(element, kAXRoleAttribute),
            textCapable: isTextCapable(element),
            characterCount: int(element, kAXNumberOfCharactersAttribute),
            caretLocation: caret(element)
        )
    }

    /// Roles that take typed text even when their selected-text/value attributes
    /// aren't settable (common in Electron and browser-hosted editors).
    private static let textRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField",
    ]

    private static func isTextCapable(_ element: AXUIElement) -> Bool {
        if settable(element, kAXSelectedTextAttribute) { return true }
        if settable(element, kAXValueAttribute) { return true }
        if let role = string(element, kAXRoleAttribute), textRoles.contains(role) { return true }
        return false
    }

    /// Compare a before/after pair.
    ///
    /// Deliberately asymmetric: any observed change counts as delivery, but
    /// `.failed` is only returned when the target could not plausibly have
    /// accepted text. An editable element that reports no change lands on
    /// `.unknown`, because plenty of editors (canvas- and web-based ones above
    /// all) never update these attributes.
    static func compare(before: FocusSnapshot, after: FocusSnapshot) -> PasteOutcome {
        if before.element == nil && after.element == nil {
            // An app with a focused window that hides its elements can't be
            // judged. Only a truly empty focus (no window at all) is a failure.
            return before.appHasFocusedWindow ? .unknown : .failed
        }
        guard let before_ = before.element, let after_ = after.element else { return .unknown }
        // Focus moved while pasting — can't attribute the change either way.
        guard CFEqual(before_, after_) else { return .unknown }

        if let a = before.characterCount, let b = after.characterCount, a != b { return .delivered }
        if let a = before.caretLocation, let b = after.caretLocation, a != b { return .delivered }

        // Nothing changed. Only call that a failure when the target wasn't
        // something that takes text in the first place — that's the case the
        // user can act on ("you were focused on a button, not a text field").
        // A focused window means the app exposes no element for its text view
        // (custom-drawn editors), so no change proves nothing there.
        if before.textCapable || before.role == kAXWindowRole { return .unknown }
        return .failed
    }

    // MARK: - Accessibility reads

    /// The system-wide query intermittently fails with `cannotComplete`, so
    /// fall back to asking the frontmost app directly.
    static func focusedElement() -> AXUIElement? {
        if let element = focusedElement(of: AXUIElementCreateSystemWide()) { return element }
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return focusedElement(of: AXUIElementCreateApplication(app.processIdentifier))
    }

    static func frontmostAppHasFocusedWindow() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(app.processIdentifier),
            kAXFocusedWindowAttribute as CFString,
            &value
        ) == .success && value != nil
    }

    /// Web content (browsers, Electron apps) can accept a selected-text write
    /// and still insert nothing, so it must use the paste path.
    static func isInWebContent(_ element: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<40 {
            if string(current, kAXRoleAttribute) == "AXWebArea" { return true }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { return false }
            current = parent as! AXUIElement
        }
        return false
    }

    private static func focusedElement(of container: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            container,
            kAXFocusedUIElementAttribute as CFString,
            &value
        ) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private static func settable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var flag = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute as CFString, &flag) == .success
        else { return false }
        return flag.boolValue
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    private static func int(_ element: AXUIElement, _ attribute: String) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return (value as? NSNumber)?.intValue
    }

    private static func caret(_ element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &value
        ) == .success, let value, CFGetTypeID(value) == AXValueGetTypeID()
        else { return nil }
        let axValue = value as! AXValue
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return nil }
        return range.location
    }
}

/// Everything on the general pasteboard, every item in every type, so a
/// restore brings back images, files and rich text, not just plain text.
struct ClipboardContents {
    /// nspasteboard.org marker that tells clipboard managers to skip an entry.
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let items: [[NSPasteboard.PasteboardType: Data]]

    static func capture(from pasteboard: NSPasteboard = .general) -> ClipboardContents {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            var data: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let value = item.data(forType: type) { data[type] = value }
            }
            return data
        }
        return ClipboardContents(items: items)
    }

    /// Put the contents back. Marked transient and local so clipboard managers
    /// don't record the user's own clipboard a second time.
    func restore(to pasteboard: NSPasteboard = .general) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        let restored = items.map { data -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, value) in data { item.setData(value, forType: type) }
            return item
        }
        restored.first?.setData(Data(), forType: Self.transientType)
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}

enum Clipboard {
    /// Virtual keycode for the V key (Cmd+V paste).
    private static let vKeyCode: CGKeyCode = 9

    /// How long to give the focused app to process the synthetic ⌘V before
    /// checking whether anything changed. Must exceed `restoreDelay` so the
    /// clipboard is still intact while the app reads it.
    static let verifyDelay: TimeInterval = 0.35

    /// How long to wait before restoring the user's previous clipboard after a
    /// synthetic paste. This is a best-effort race: the synthetic Cmd+V is delivered
    /// asynchronously, so we must wait long enough for the focused app to read the
    /// pasteboard before we overwrite it. Too short and a slow app (e.g. Electron)
    /// pastes the *restored* value instead; too long and the user's clipboard is
    /// "wrong" for a noticeable window. 0.3s balances both for typical apps.
    static let restoreDelay: TimeInterval = 0.3

    /// Copy text to the system clipboard.
    static func copy(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Copy text that is only on the clipboard for the moment of a synthetic
    /// paste: kept off Universal Clipboard and skipped by clipboard managers.
    private static func copyTemporarily(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        pasteboard.setString(text, forType: .string)
        pasteboard.setData(Data(), forType: ClipboardContents.transientType)
    }

    /// Copy `text` and keep it there: cancels any pending restore from an
    /// earlier paste or clipboard hold, which would otherwise fire seconds later
    /// and overwrite it. For text the user must be able to paste by hand.
    static func copyPinned(_ text: String) {
        restoreLedger.withLock { $0.cancelPending() }
        copy(text)
    }

    /// Copy `text`, then restore the previous clipboard after `duration`.
    /// Backs the clipboard-hold setting: the latest transcription stays
    /// pasteable with a manual ⌘V for a while, then the user's own clipboard
    /// comes back. A `duration` of 0 or less pins the text instead of holding it.
    static func copyAndHold(_ text: String, for duration: TimeInterval) {
        guard duration > 0 else { return copyPinned(text) }
        let previous = ClipboardContents.capture()
        copy(text)
        scheduleRestore(previous: previous, after: duration)
    }

    /// Post a synthetic Cmd+V to the focused app. Returns false if the events
    /// couldn't be created. Note: a `true` return only means the events were posted,
    /// not that the target app accepted them.
    @discardableResult
    private static func postPasteEvent() -> Bool {
        let source = CGEventSource(stateID: CGEventSourceStateID.hidSystemState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else {
            Logger.error("Failed to create CGEvent for paste")
            return false
        }

        keyDown.flags = CGEventFlags.maskCommand
        keyUp.flags = CGEventFlags.maskCommand

        keyDown.post(tap: CGEventTapLocation.cghidEventTap)
        keyUp.post(tap: CGEventTapLocation.cghidEventTap)
        return true
    }

    private static let restoreLedger = OSAllocatedUnfairLock(initialState: RestoreLedger<ClipboardContents>())

    /// Copy text to the clipboard, post ⌘V, check whether it actually landed,
    /// then restore the user's previous clipboard.
    ///
    /// `hold` (the clipboard-hold setting) extends how long the text stays on the
    /// clipboard after the paste, so the user can repeat the paste by hand if the
    /// automatic one didn't land where they wanted.
    ///
    /// The user's clipboard is restored in every case, including `.failed`;
    /// the caller offers the text through the recovery bubble instead.
    static func pasteToFocusedApp(_ text: String, holdFor hold: TimeInterval = 0) async -> PasteOutcome {
        // Snapshot the target *before* touching the clipboard, so the comparison
        // isn't confused by focus changes our own work might cause.
        let before = FocusSnapshot.capture()
        let previous = ClipboardContents.capture()
        if hold > 0 { copy(text) } else { copyTemporarily(text) }

        guard postPasteEvent() else {
            scheduleRestore(previous: previous, after: 0)
            return .failed
        }

        try? await Task.sleep(nanoseconds: UInt64(verifyDelay * 1_000_000_000))
        let outcome = FocusSnapshot.compare(before: before, after: FocusSnapshot.capture())
        Logger.log("Paste outcome: \(outcome) (focus role: \(before.role ?? "none"))")

        // The wait above already covered `restoreDelay`, so only a configured
        // hold delays the restore any further.
        scheduleRestore(previous: previous, after: max(0, max(restoreDelay, hold) - verifyDelay))
        return outcome
    }

    /// Restore `previous` after `delay`. The ledger keeps the original value
    /// across rapid overlapping pastes and lets only the newest one's timer
    /// restore it.
    private static func scheduleRestore(previous: ClipboardContents, after delay: TimeInterval) {
        let generation = restoreLedger.withLock { $0.recordPaste(previousClipboard: previous) }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            restoreLedger.withLock { $0.takeRestore(for: generation) }?.restore()
        }
    }

    /// Insert `text` into the focused editable element. Used for every
    /// dictation, in live mode once per confirmed chunk.
    ///
    /// It normally writes the focused element's selected-text attribute.
    /// That is an atomic insert/selection replacement, preserves boundary spaces,
    /// and leaves the clipboard untouched. It also avoids synthetic keyboard
    /// events while the push-to-talk modifier is physically held.
    ///
    /// Quartz Unicode keyboard events are unsuitable here: application frameworks
    /// may ignore their Unicode payload and translate virtual keycode 0 as `A`
    /// using the physical modifier state. With Right Command held that becomes
    /// Cmd+A and selects the target's contents. If the focused app does not expose
    /// an editable accessibility element, fall back to the regular paste path.
    ///
    /// Returns false only when both routes failed, i.e. the text did not reach
    /// the focused app and has to be recovered by the user.
    ///
    /// Never applies the clipboard hold; callers apply it to the finished text.
    @discardableResult
    static func typeText(_ text: String) async -> Bool {
        guard !text.isEmpty else { return true }
        if insertIntoFocusedElement(text) { return true }

        Logger.log("Focused element does not support direct text insertion; using paste fallback")
        return await pasteToFocusedApp(text) != .failed
    }

    /// Replace the current selection (or the zero-length insertion-point
    /// selection) in the focused editable accessibility element.
    private static func insertIntoFocusedElement(_ text: String) -> Bool {
        guard let focused = FocusSnapshot.focusedElement(),
              !FocusSnapshot.isInWebContent(focused),
              !ignoresSelectedTextWrites(focused)
        else { return false }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(
            focused,
            kAXSelectedTextAttribute as CFString,
            &settable
        ) == .success,
        settable.boolValue
        else { return false }

        return AXUIElementSetAttributeValue(
            focused,
            kAXSelectedTextAttribute as CFString,
            text as CFString
        ) == .success
    }

    /// JetBrains IDEs accept the write but put it into the terminal's screen
    /// buffer instead of the shell, so the text lands on the wrong line.
    static func isUnreliableInsertTarget(bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return bundleID.hasPrefix("com.jetbrains.") || bundleID == "com.google.android.studio"
    }

    private static func ignoresSelectedTextWrites(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return false }
        return isUnreliableInsertTarget(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }

    static let insertFailedNote = "Nothing was focused that accepts text. Click Copy, then press \u{2318}V in a text field."

    /// Check if the app has Accessibility permission (needed for CGEvent paste).
    static func checkAccessibility() -> Bool {
        AXIsProcessTrusted()
    }

    /// Prompt for Accessibility permission.
    static func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }
}
