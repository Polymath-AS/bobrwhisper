import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

// MARK: - Dynamic Keyboard Layout Resolution (Carbon UCKeyTranslate)

enum KeyboardLayout {
    static let fallbackVKeyCode: CGKeyCode = CGKeyCode(kVK_ANSI_V) // 0x09

    /// Resolves the virtual key code that produces `"v"` on the active keyboard
    /// layout (Dvorak, Colemak, AZERTY, Norwegian, QWERTY, etc.) via Carbon's
    /// `TISCopyCurrentKeyboardLayoutInputSource` + `UCKeyTranslate`.
    /// Call on the main thread when invoking TIS APIs.
    static func vKeyCode() -> CGKeyCode {
        if let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let code = resolveKeyCode(for: "v", source: source) {
            return code
        }
        if let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let code = resolveKeyCode(for: "v", source: source) {
            return code
        }
        return fallbackVKeyCode
    }

    static func resolveKeyCode(for character: Character, source: TISInputSource) -> CGKeyCode? {
        guard let rawPtr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let cfData = Unmanaged<CFData>.fromOpaque(rawPtr).takeUnretainedValue()
        let data = cfData as Data
        return resolveKeyCode(for: character, layoutData: data, keyboardType: UInt32(LMGetKbdType()))
    }

    /// Pure key-layout table lookup using `UCKeyTranslate` across all 128 ANSI/ISO
    /// virtual key codes with no modifiers.
    static func resolveKeyCode(
        for character: Character,
        layoutData: Data,
        keyboardType: UInt32
    ) -> CGKeyCode? {
        let target = String(character).lowercased()
        guard !target.isEmpty, layoutData.count >= MemoryLayout<UCKeyboardLayout>.size else {
            return nil
        }

        return layoutData.withUnsafeBytes { rawBuffer -> CGKeyCode? in
            guard let baseAddress = rawBuffer.baseAddress else { return nil }
            let layoutPtr = baseAddress.assumingMemoryBound(to: UCKeyboardLayout.self)

            for keyCode in UInt16(0)..<UInt16(128) {
                var deadKeyState: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var actualLength = 0
                let status = UCKeyTranslate(
                    layoutPtr,
                    keyCode,
                    UInt16(kUCKeyActionDisplay),
                    0,
                    keyboardType,
                    OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState,
                    chars.count,
                    &actualLength,
                    &chars
                )
                guard status == noErr, actualLength > 0 else { continue }
                let translated = String(utf16CodeUnits: chars, count: actualLength).lowercased()
                if translated == target {
                    return CGKeyCode(keyCode)
                }
            }
            return nil
        }
    }
}

// MARK: - Bulletproof Paste Engine

/// Posts an isolated, layout-aware `⌘V` via `.privateState` after waiting for
/// any conflicting physical modifiers (`⌥`/`⌃`/`Fn`/`⇧`) to release, and
/// restores the previous clipboard after 450 ms (guarded by `changeCount`).
enum BulletproofPaste {
    static let maxModifierWaitSeconds: TimeInterval = 0.120
    static let modifierPollIntervalSeconds: TimeInterval = 0.010
    static let clipboardRestoreDelaySeconds: TimeInterval = 0.450

    /// Non-Cmd modifiers that would corrupt a synthetic `⌘V` into `⌘⌥V`, `⌘⌃V`,
    /// `⌘FnV`, or `⌘⇧V` if still physically held at paste time.
    static let conflictingModifiers: CGEventFlags = [
        .maskAlternate,
        .maskControl,
        .maskSecondaryFn,
        .maskShift,
    ]

    struct KeyEventStep: Equatable {
        let virtualKey: CGKeyCode
        let keyDown: Bool
        let flags: CGEventFlags
    }

    static func hasConflictingModifiers(_ flags: CGEventFlags) -> Bool {
        !flags.intersection(conflictingModifiers).isEmpty
    }

    /// Explicit 4-step sequence: Cmd down -> V down -> V up -> Cmd up.
    static func pasteKeySequence(vKeyCode: CGKeyCode) -> [KeyEventStep] {
        let cmdKey = CGKeyCode(kVK_Command)
        return [
            KeyEventStep(virtualKey: cmdKey, keyDown: true, flags: .maskCommand),
            KeyEventStep(virtualKey: vKeyCode, keyDown: true, flags: .maskCommand),
            KeyEventStep(virtualKey: vKeyCode, keyDown: false, flags: .maskCommand),
            KeyEventStep(virtualKey: cmdKey, keyDown: false, flags: []),
        ]
    }

    /// Polls `flagsProvider` until no conflicting modifiers remain or `maxWait`
    /// elapses. Returns the total elapsed wait time.
    @discardableResult
    static func waitForModifiersToRelease(
        maxWait: TimeInterval = maxModifierWaitSeconds,
        pollInterval: TimeInterval = modifierPollIntervalSeconds,
        flagsProvider: () -> CGEventFlags = { CGEventSource.flagsState(.hidSystemState) },
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> TimeInterval {
        let start = now()
        while hasConflictingModifiers(flagsProvider()) {
            let elapsed = now() - start
            if elapsed >= maxWait {
                return elapsed
            }
            let remaining = maxWait - elapsed
            sleep(min(pollInterval, remaining))
        }
        return now() - start
    }

    private static let pasteQueue = DispatchQueue(
        label: "com.whispy.bulletproof-paste",
        qos: .userInteractive
    )

    /// Copies `text` to `NSPasteboard.general`, waits off-main up to 120 ms for
    /// conflicting modifiers to release, posts explicit `.privateState` `⌘V`,
    /// and restores the prior clipboard 450 ms later if untouched.
    static func pastePreservingClipboard(
        _ text: String,
        pasteboard: NSPasteboard = .general
    ) {
        guard !text.isEmpty else { return }

        // Resolve V keycode on main thread (Carbon TIS is main-thread-affine).
        let resolvedVKey: CGKeyCode = Thread.isMainThread
            ? KeyboardLayout.vKeyCode()
            : DispatchQueue.main.sync { KeyboardLayout.vKeyCode() }

        let snapshot = PasteboardSnapshot(pasteboard: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        let whispyChangeCount = pasteboard.changeCount
        let steps = pasteKeySequence(vKeyCode: resolvedVKey)

        pasteQueue.async {
            _ = waitForModifiersToRelease()

            let source = CGEventSource(stateID: .privateState)
            for step in steps {
                guard let event = CGEvent(
                    keyboardEventSource: source,
                    virtualKey: step.virtualKey,
                    keyDown: step.keyDown
                ) else { continue }
                event.flags = step.flags
                event.post(tap: .cghidEventTap)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + clipboardRestoreDelaySeconds) {
                guard pasteboard.changeCount == whispyChangeCount,
                      pasteboard.string(forType: .string) == text else { return }
                snapshot.restore(to: pasteboard)
            }
        }
    }
}

// MARK: - Focused Context & Insertion Session

/// Context captured before Whispy's overlay appears. Raw field text is
/// held only for the lifetime of one recording and is never logged.
struct FocusedContext {
    let bundleID: String
    let windowTitle: String
    let textBeforeCursor: String
    let textAfterCursor: String
    let selectedText: String
    let isSecure: Bool
}

final class FocusedFieldSession {
    enum Strategy: Equatable {
        case managedRange
        case finalPaste
        case overlayOnly
    }

    let context: FocusedContext
    private(set) var strategy: Strategy
    /// Records which strategy actually delivered the final transcript commit.
    private(set) var committedStrategy: Strategy = .overlayOnly

    var didCommitViaFinalPaste: Bool {
        committedStrategy == .finalPaste
    }

    private let application: NSRunningApplication?
    private let applicationElement: AXUIElement?
    private let field: AXUIElement?
    private var expectedValue: String?
    private var managedRange: CFRange?
    private var expectedSelection: CFRange?
    private var managedText: String
    private var detached = false

    static func capture(insertionEnabled: Bool) -> FocusedFieldSession {
        guard AXIsProcessTrusted(),
              let application = NSWorkspace.shared.frontmostApplication else {
            let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
            return FocusedFieldSession.empty(bundleID: bundleID)
        }

        let bundleID = application.bundleIdentifier ?? ""
        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.12)
        let contextDeadline = CFAbsoluteTimeGetCurrent() + 0.18

        guard let field: AXUIElement = copyAttribute(appElement, kAXFocusedUIElementAttribute) else {
            let fallbackStrategy = chooseFallbackStrategyWithoutFocusedElement(
                insertionEnabled: insertionEnabled,
                frontmostBundleID: bundleID,
                ownBundleID: Bundle.main.bundleIdentifier
            )
            let window: AXUIElement? = CFAbsoluteTimeGetCurrent() < contextDeadline
                ? copyAttribute(appElement, kAXFocusedWindowAttribute)
                : nil
            let title: String = window.flatMap { copyAttribute($0, kAXTitleAttribute) } ?? ""
            NSLog("Whispy insertion strategy (no AX focused element): %@", fallbackStrategy.diagnosticName)
            return FocusedFieldSession(
                context: FocusedContext(
                    bundleID: bundleID,
                    windowTitle: title.utf8Prefix(maxBytes: 256),
                    textBeforeCursor: "",
                    textAfterCursor: "",
                    selectedText: "",
                    isSecure: false
                ),
                strategy: fallbackStrategy,
                application: fallbackStrategy == .finalPaste ? application : nil,
                applicationElement: fallbackStrategy == .finalPaste ? appElement : nil,
                field: nil,
                expectedValue: nil,
                managedRange: nil,
                expectedSelection: nil,
                managedText: ""
            )
        }

        let secure = isSecureField(field)
        if secure {
            NSLog("Whispy insertion strategy: %@", Strategy.overlayOnly.diagnosticName)
            return FocusedFieldSession(
                context: FocusedContext(
                    bundleID: bundleID,
                    windowTitle: "",
                    textBeforeCursor: "",
                    textAfterCursor: "",
                    selectedText: "",
                    isSecure: true
                ),
                strategy: .overlayOnly,
                application: nil,
                applicationElement: nil,
                field: nil,
                expectedValue: nil,
                managedRange: nil,
                expectedSelection: nil,
                managedText: ""
            )
        }

        let capturedValue: String? = copyAttribute(field, kAXValueAttribute)
        let value = capturedValue ?? ""
        let selectedRange = copyRange(field, kAXSelectedTextRangeAttribute)
        let skipAdditionalContext = CFAbsoluteTimeGetCurrent() >= contextDeadline
        let selectedText: String = skipAdditionalContext ? "" : (copyAttribute(field, kAXSelectedTextAttribute) ?? "")
        let window: AXUIElement? = skipAdditionalContext ? nil : copyAttribute(appElement, kAXFocusedWindowAttribute)
        let title: String = window.flatMap { copyAttribute($0, kAXTitleAttribute) } ?? ""
        let retrievalTimedOut = skipAdditionalContext || CFAbsoluteTimeGetCurrent() >= contextDeadline

        let boundedTitle = title.utf8Prefix(maxBytes: 256)
        var before = ""
        var after = ""
        if !retrievalTimedOut, let range = selectedRange {
            let nsValue = value as NSString
            let start = max(0, min(range.location, nsValue.length))
            let end = max(start, min(range.location + range.length, nsValue.length))
            before = nsValue.substring(with: NSRange(location: 0, length: start)).utf8Suffix(maxBytes: 1_024)
            after = nsValue.substring(from: end).utf8Prefix(maxBytes: 512)
        }

        let supportsManagedRange = insertionEnabled && capturedValue != nil
            && isSettable(field, kAXSelectedTextRangeAttribute)
            && isSettable(field, kAXSelectedTextAttribute) && selectedRange != nil
        let strategy = chooseStrategy(
            insertionEnabled: insertionEnabled,
            secure: secure,
            supportsManagedRange: supportsManagedRange
        )

        NSLog("Whispy insertion strategy: %@", strategy.diagnosticName)
        return FocusedFieldSession(
            context: FocusedContext(
                bundleID: bundleID,
                windowTitle: retrievalTimedOut ? "" : boundedTitle,
                textBeforeCursor: retrievalTimedOut ? "" : before,
                textAfterCursor: retrievalTimedOut ? "" : after,
                selectedText: retrievalTimedOut ? "" : selectedText.utf8Prefix(maxBytes: 512),
                isSecure: false
            ),
            strategy: strategy,
            application: application,
            applicationElement: appElement,
            field: field,
            expectedValue: capturedValue,
            managedRange: selectedRange,
            expectedSelection: selectedRange,
            managedText: selectedText
        )
    }

    static func chooseStrategy(insertionEnabled: Bool, secure: Bool, supportsManagedRange: Bool) -> Strategy {
        if !insertionEnabled || secure { return .overlayOnly }
        return supportsManagedRange ? .managedRange : .finalPaste
    }

    /// Fallback strategy when `kAXFocusedUIElementAttribute` fails (common in
    /// Electron, terminals, Chromium webviews, and custom toolkits): allow
    /// `.finalPaste` whenever `autoPaste` is enabled and the frontmost app is
    /// not Whispy itself.
    static func chooseFallbackStrategyWithoutFocusedElement(
        insertionEnabled: Bool,
        frontmostBundleID: String?,
        ownBundleID: String?
    ) -> Strategy {
        guard insertionEnabled else { return .overlayOnly }
        if let frontmost = frontmostBundleID, !frontmost.isEmpty,
           let own = ownBundleID, frontmost == own {
            return .overlayOnly
        }
        return .finalPaste
    }

    private static func empty(bundleID: String = "") -> FocusedFieldSession {
        FocusedFieldSession(
            context: FocusedContext(
                bundleID: bundleID,
                windowTitle: "",
                textBeforeCursor: "",
                textAfterCursor: "",
                selectedText: "",
                isSecure: false
            ),
            strategy: .overlayOnly,
            application: nil,
            applicationElement: nil,
            field: nil,
            expectedValue: nil,
            managedRange: nil,
            expectedSelection: nil,
            managedText: ""
        )
    }

    private init(
        context: FocusedContext,
        strategy: Strategy,
        application: NSRunningApplication?,
        applicationElement: AXUIElement?,
        field: AXUIElement?,
        expectedValue: String?,
        managedRange: CFRange?,
        expectedSelection: CFRange?,
        managedText: String
    ) {
        self.context = context
        self.strategy = strategy
        self.application = application
        self.applicationElement = applicationElement
        self.field = field
        self.expectedValue = expectedValue
        self.managedRange = managedRange
        self.expectedSelection = expectedSelection
        self.managedText = managedText
    }

    /// Replace only text previously owned by this session. Any focus,
    /// selection, process, or content mismatch permanently detaches it.
    /// Returns the strategy that actually delivered text on this call.
    @discardableResult
    func apply(text: String, isFinal: Bool) -> Strategy {
        guard !detached else { return .overlayOnly }
        switch strategy {
        case .managedRange:
            guard replaceManagedRange(with: text) else {
                detach(reason: "managed-range ownership changed")
                return .overlayOnly
            }
            if isFinal {
                committedStrategy = .managedRange
            }
            return .managedRange
        case .finalPaste:
            guard isFinal else { return .overlayOnly }
            guard !text.isEmpty else {
                detach(reason: "empty final transcript")
                return .overlayOnly
            }
            guard stillOwnsOriginalFocus() else {
                detach(reason: "original field lost focus")
                return .overlayOnly
            }
            guard stillMatchesOriginalField() else {
                detach(reason: "original field contents or selection changed")
                return .overlayOnly
            }
            BulletproofPaste.pastePreservingClipboard(text)
            committedStrategy = .finalPaste
            detach(reason: "final paste completed")
            return .finalPaste
        case .overlayOnly:
            if isFinal {
                committedStrategy = .overlayOnly
            }
            return .overlayOnly
        }
    }

    func detach(reason: String? = nil) {
        if let reason { NSLog("Whispy insertion detached: %@", reason) }
        detached = true
        strategy = .overlayOnly
    }

    private func replaceManagedRange(with replacement: String) -> Bool {
        guard let field, let range = managedRange, let expectedSelection else { return false }
        guard stillOwnsOriginalFocus(), rangesEqual(copyRange(field, kAXSelectedTextRangeAttribute), expectedSelection) else {
            return false
        }
        guard let current: String = copyAttribute(field, kAXValueAttribute),
              current == expectedValue,
              substring(current, range: range) == managedText else {
            return false
        }

        guard setRange(field, kAXSelectedTextRangeAttribute, range),
              AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, replacement as CFTypeRef) == .success else {
            return false
        }

        let replacementLength = (replacement as NSString).length
        expectedValue = (current as NSString).replacingCharacters(
            in: NSRange(location: range.location, length: range.length),
            with: replacement
        )
        managedRange = CFRange(location: range.location, length: replacementLength)
        let caret = CFRange(location: range.location + replacementLength, length: 0)
        guard setRange(field, kAXSelectedTextRangeAttribute, caret) else { return false }
        self.expectedSelection = caret
        managedText = replacement
        return true
    }

    private func stillOwnsOriginalFocus() -> Bool {
        guard let application, !application.isTerminated,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier else {
            return false
        }
        guard let field else {
            // Fallback final-paste session (no AX focused element exposed at capture):
            // verify original app is still frontmost and that focus hasn't moved into
            // a secure password field.
            if let applicationElement,
               let focused: AXUIElement = copyAttribute(applicationElement, kAXFocusedUIElementAttribute),
               isSecureField(focused) {
                return false
            }
            return true
        }
        guard let applicationElement,
              let focused: AXUIElement = copyAttribute(applicationElement, kAXFocusedUIElementAttribute) else {
            return false
        }
        return CFEqual(focused, field)
    }

    private func stillMatchesOriginalField() -> Bool {
        guard let field else {
            return expectedValue == nil && expectedSelection == nil
        }
        let currentValue: String? = copyAttribute(field, kAXValueAttribute)
        let currentSelection = copyRange(field, kAXSelectedTextRangeAttribute)
        return insertionStateMatches(
            expectedValue: expectedValue,
            currentValue: currentValue,
            expectedSelection: expectedSelection,
            currentSelection: currentSelection
        )
    }
}

private extension FocusedFieldSession.Strategy {
    var diagnosticName: String {
        switch self {
        case .managedRange: return "managed-range"
        case .finalPaste: return "final-paste"
        case .overlayOnly: return "overlay-only"
        }
    }
}

struct PasteboardSnapshot {
    struct Item {
        let values: [(NSPasteboard.PasteboardType, Data)]
    }

    let items: [Item]

    init(pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { item in
            Item(values: item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            })
        }
    }

    func restore(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let restored = items.map { snapshot -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in snapshot.values { item.setData(data, forType: type) }
            return item
        }
        if !restored.isEmpty { pasteboard.writeObjects(restored) }
    }
}

private func copyAttribute<T>(_ element: AXUIElement, _ attribute: String) -> T? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? T
}

private func copyRange(_ element: AXUIElement, _ attribute: String) -> CFRange? {
    guard let value: AXValue = copyAttribute(element, attribute) else { return nil }
    var range = CFRange()
    guard AXValueGetValue(value, .cfRange, &range) else { return nil }
    return range
}

private func setRange(_ element: AXUIElement, _ attribute: String, _ range: CFRange) -> Bool {
    var mutableRange = range
    guard let value = AXValueCreate(.cfRange, &mutableRange) else { return false }
    return AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success
}

private func isSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
    var settable = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(element, attribute as CFString, &settable) == .success && settable.boolValue
}

private func isSecureField(_ field: AXUIElement) -> Bool {
    let subrole: String = copyAttribute(field, kAXSubroleAttribute) ?? ""
    if subrole == "AXSecureTextField" { return true }
    let protected: Bool = copyAttribute(field, "AXProtectedContent") ?? false
    return protected
}

func rangesEqual(_ lhs: CFRange?, _ rhs: CFRange?) -> Bool {
    guard let lhs, let rhs else { return lhs == nil && rhs == nil }
    return lhs.location == rhs.location && lhs.length == rhs.length
}

func insertionStateMatches(
    expectedValue: String?,
    currentValue: String?,
    expectedSelection: CFRange?,
    currentSelection: CFRange?
) -> Bool {
    if let expectedValue, currentValue != expectedValue { return false }
    if let expectedSelection, !rangesEqual(currentSelection, expectedSelection) { return false }
    return true
}

func substring(_ value: String, range: CFRange) -> String? {
    let nsValue = value as NSString
    guard range.location >= 0, range.length >= 0, range.location + range.length <= nsValue.length else { return nil }
    return nsValue.substring(with: NSRange(location: range.location, length: range.length))
}

private extension String {
    func utf8Prefix(maxBytes: Int) -> String {
        guard utf8.count > maxBytes else { return self }
        var result = ""
        var count = 0
        for character in self {
            let bytes = String(character).utf8.count
            if count + bytes > maxBytes { break }
            result.append(character)
            count += bytes
        }
        return result
    }

    func utf8Suffix(maxBytes: Int) -> String {
        guard utf8.count > maxBytes else { return self }
        var result = ""
        var count = 0
        for character in reversed() {
            let fragment = String(character)
            let bytes = fragment.utf8.count
            if count + bytes > maxBytes { break }
            result.insert(contentsOf: fragment, at: result.startIndex)
            count += bytes
        }
        return result
    }
}
