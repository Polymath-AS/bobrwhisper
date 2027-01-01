import AppKit
import Carbon.HIToolbox
import Foundation

// MARK: - Hotkey Modifiers & Binding Model

/// Device-aware modifier flags for global hotkey matching.
///
/// Tracks `leftOption` and `rightOption` separately so single-modifier
/// `Right ⌥` bindings never collide with `Left ⌥` shortcuts.
struct HotKeyModifiers: OptionSet, Hashable, Equatable {
    let rawValue: UInt32

    static let function    = HotKeyModifiers(rawValue: 1 << 0)
    static let leftOption  = HotKeyModifiers(rawValue: 1 << 1)
    static let rightOption = HotKeyModifiers(rawValue: 1 << 2)
    static let command     = HotKeyModifiers(rawValue: 1 << 3)
    static let control     = HotKeyModifiers(rawValue: 1 << 4)
    static let shift       = HotKeyModifiers(rawValue: 1 << 5)

    static let anyOption: HotKeyModifiers = [.leftOption, .rightOption]

    /// IOKit device-dependent flags (`IOLLEvent.h`).
    private static let nxDeviceLeftAltMask: UInt64  = 0x0000_0020
    private static let nxDeviceRightAltMask: UInt64 = 0x0000_0040

    var hasAnyOption: Bool {
        contains(.leftOption) || contains(.rightOption)
    }

    static func from(cgFlags: CGEventFlags, keyCode: UInt16? = nil) -> HotKeyModifiers {
        var result: HotKeyModifiers = []
        if cgFlags.contains(.maskSecondaryFn) { result.insert(.function) }
        if cgFlags.contains(.maskCommand) { result.insert(.command) }
        if cgFlags.contains(.maskControl) { result.insert(.control) }
        if cgFlags.contains(.maskShift) { result.insert(.shift) }

        if cgFlags.contains(.maskAlternate) {
            let raw = cgFlags.rawValue
            let hasLeft = (raw & nxDeviceLeftAltMask) != 0
            let hasRight = (raw & nxDeviceRightAltMask) != 0
            if hasLeft { result.insert(.leftOption) }
            if hasRight { result.insert(.rightOption) }
            if !hasLeft && !hasRight {
                if keyCode == UInt16(kVK_RightOption) {
                    result.insert(.rightOption)
                } else {
                    result.insert(.leftOption)
                }
            }
        }
        return result
    }

    static func from(nsFlags: NSEvent.ModifierFlags, keyCode: UInt16? = nil) -> HotKeyModifiers {
        var result: HotKeyModifiers = []
        if nsFlags.contains(.function) { result.insert(.function) }
        if nsFlags.contains(.command) { result.insert(.command) }
        if nsFlags.contains(.control) { result.insert(.control) }
        if nsFlags.contains(.shift) { result.insert(.shift) }

        if nsFlags.contains(.option) {
            let raw = UInt64(nsFlags.rawValue)
            let hasLeft = (raw & nxDeviceLeftAltMask) != 0
            let hasRight = (raw & nxDeviceRightAltMask) != 0
            if hasLeft { result.insert(.leftOption) }
            if hasRight { result.insert(.rightOption) }
            if !hasLeft && !hasRight {
                if keyCode == UInt16(kVK_RightOption) {
                    result.insert(.rightOption)
                } else {
                    result.insert(.leftOption)
                }
            }
        }
        return result
    }
}

/// Supported Whispy dictation hotkey bindings.
enum HotKeyBinding: String, CaseIterable, Equatable {
    case fn = "fn"
    case rightOption = "right_option"
    case optionSpace = "option+space"
    case fnOption = "fn+option"
    case fnOptionCommand = "fn+option+cmd"
    case fnCommand = "fn+cmd"
    case optionCommand = "option+cmd"
    case controlOption = "control+option"

    static func fromStoredValue(_ value: String?) -> HotKeyBinding {
        guard let value, let binding = HotKeyBinding(rawValue: value) else {
            return .optionSpace
        }
        return binding
    }

    /// True for single-modifier hotkeys (`Fn` / `Right ⌥`), which enforce the
    /// 0.25 s accidental-tap hold threshold.
    var isSingleModifier: Bool {
        switch self {
        case .fn, .rightOption:
            return true
        case .optionSpace, .fnOption, .fnOptionCommand, .fnCommand, .optionCommand, .controlOption:
            return false
        }
    }

    /// Required trigger key code for chord bindings (e.g. Space for `⌥Space`),
    /// or `nil` for modifier-only bindings.
    var requiredKeyCode: UInt16? {
        switch self {
        case .optionSpace:
            return UInt16(kVK_Space)
        default:
            return nil
        }
    }

    /// True when the given modifier set contains no modifiers outside this
    /// binding's allowed set (used to avoid prematurely marking a valid prefix
    /// as dirty before the final key or modifier arrives).
    func allowsModifiers(_ modifiers: HotKeyModifiers) -> Bool {
        modifiers.isSubset(of: allowedModifiers)
    }

    /// True when the modifier set exactly satisfies this binding's modifier
    /// requirements (with no extraneous modifiers).
    func matchesModifiersExactly(_ modifiers: HotKeyModifiers) -> Bool {
        guard allowsModifiers(modifiers) else { return false }
        switch self {
        case .fn:
            return modifiers == [.function]
        case .rightOption:
            return modifiers == [.rightOption]
        case .optionSpace:
            return modifiers.hasAnyOption && modifiers.subtracting(.anyOption).isEmpty
        case .fnOption:
            return modifiers.contains(.function) && modifiers.hasAnyOption
                && modifiers.subtracting([.function, .leftOption, .rightOption]).isEmpty
        case .fnOptionCommand:
            return modifiers.contains(.function) && modifiers.hasAnyOption && modifiers.contains(.command)
                && modifiers.subtracting([.function, .leftOption, .rightOption, .command]).isEmpty
        case .fnCommand:
            return modifiers == [.function, .command]
        case .optionCommand:
            return modifiers.hasAnyOption && modifiers.contains(.command)
                && modifiers.subtracting([.leftOption, .rightOption, .command]).isEmpty
        case .controlOption:
            return modifiers.contains(.control) && modifiers.hasAnyOption
                && modifiers.subtracting([.control, .leftOption, .rightOption]).isEmpty
        }
    }

    private var allowedModifiers: HotKeyModifiers {
        switch self {
        case .fn: return [.function]
        case .rightOption: return [.rightOption]
        case .optionSpace: return [.leftOption, .rightOption]
        case .fnOption: return [.function, .leftOption, .rightOption]
        case .fnOptionCommand: return [.function, .leftOption, .rightOption, .command]
        case .fnCommand: return [.function, .command]
        case .optionCommand: return [.leftOption, .rightOption, .command]
        case .controlOption: return [.control, .leftOption, .rightOption]
        }
    }
}

// MARK: - Input Event & Output Action

enum HotKeyInputEvent: Equatable {
    case flagsChanged(modifiers: HotKeyModifiers, keyCode: UInt16 = 0)
    case keyDown(keyCode: UInt16, modifiers: HotKeyModifiers, isRepeat: Bool = false)
    case keyUp(keyCode: UInt16, modifiers: HotKeyModifiers)
    case mouseDown(modifiers: HotKeyModifiers = [])
}

enum HotKeyAction: Equatable {
    case none
    case startRecording(locked: Bool)
    case stopRecording
    case cancelRecording(silent: Bool)
    case pasteLastDictation
}

struct HotKeyDecision: Equatable {
    let action: HotKeyAction
    let shouldConsume: Bool

    static let passThrough = HotKeyDecision(action: .none, shouldConsume: false)
}

// MARK: - Pure State Machine (Modeled on Hex)

/// Pure, clock-injected hotkey state machine implementing:
/// - Single-modifier (`Fn`, `Right ⌥`), multi-modifier, and chord (`⌥Space`) triggers
/// - Hybrid press-and-hold + double-tap hands-free lock (`<= 0.32 s`)
/// - Accidental-trigger guards (`0.25 s` single-modifier minimum hold, mouse-click
///   discard, and different-key / extra-modifier dirty state until full release)
/// - `ESC` always cancels active recording (hold, locked, or UI-started)
/// - Global `⌥⇧V` paste-last-dictation shortcut (layout-aware `V` keycode)
final class HotKeyProcessor {
    struct Configuration: Equatable {
        var doubleTapWindow: TimeInterval = 0.32
        var singleModifierMinHold: TimeInterval = 0.25
        var chordDoubleTapMaxHold: TimeInterval = 0.18
        var pasteLastKeyCode: UInt16 = UInt16(kVK_ANSI_V)
    }

    enum State: Equatable {
        case idle
        case holding(startedAt: TimeInterval)
        case locked(awaitingInitialRelease: Bool)
        case stoppingUntilRelease
        case dirty
    }

    var binding: HotKeyBinding {
        didSet {
            if binding != oldValue {
                reset()
            }
        }
    }

    var configuration: Configuration
    private(set) var state: State = .idle
    private var lastQuickTapReleaseAt: TimeInterval?
    private var consumedChordKeyCode: UInt16?

    init(
        binding: HotKeyBinding = .optionSpace,
        configuration: Configuration = Configuration()
    ) {
        self.binding = binding
        self.configuration = configuration
    }

    func reset() {
        state = .idle
        lastQuickTapReleaseAt = nil
        consumedChordKeyCode = nil
    }

    /// Call when recording ends externally (e.g. clicking the Capsule or Logbook Stop button)
    /// so a `.locked` session returns to `.idle`.
    func syncExternalRecordingEnded() {
        switch state {
        case .holding, .locked:
            state = .idle
            lastQuickTapReleaseAt = nil
            consumedChordKeyCode = nil
        case .idle, .stoppingUntilRelease, .dirty:
            break
        }
    }

    func process(
        _ event: HotKeyInputEvent,
        now: TimeInterval,
        isRecordingExternally: Bool = false
    ) -> HotKeyDecision {
        // 1. ESC always cancels active recording (hold, locked, or started from UI).
        if case let .keyDown(keyCode, modifiers, isRepeat) = event,
           keyCode == UInt16(kVK_Escape) {
            if isRepeat {
                return HotKeyDecision(action: .none, shouldConsume: isRecordingActive || isRecordingExternally)
            }
            if isRecordingActive || isRecordingExternally {
                lastQuickTapReleaseAt = nil
                consumedChordKeyCode = nil
                state = modifiers.isEmpty ? .idle : .dirty
                return HotKeyDecision(action: .cancelRecording(silent: false), shouldConsume: true)
            }
        }

        // 2. Global ⌥⇧V Paste Last Dictation (only when not currently recording).
        if case let .keyDown(keyCode, modifiers, isRepeat) = event,
           !isRecordingActive, !isRecordingExternally,
           isPasteLastShortcut(keyCode: keyCode, modifiers: modifiers) {
            if isRepeat {
                return HotKeyDecision(action: .none, shouldConsume: true)
            }
            lastQuickTapReleaseAt = nil
            state = .dirty
            return HotKeyDecision(action: .pasteLastDictation, shouldConsume: true)
        }

        // 3. Mouse click while holding cancels silently and enters dirty state
        //    until all modifiers release (prevents ⌥+Click conflicts).
        if case let .mouseDown(modifiers) = event {
            switch state {
            case .holding:
                lastQuickTapReleaseAt = nil
                consumedChordKeyCode = nil
                state = modifiers.isEmpty ? .idle : .dirty
                return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false)
            case .idle:
                lastQuickTapReleaseAt = nil
                if !modifiers.isEmpty {
                    state = .dirty
                }
                return .passThrough
            case .locked, .stoppingUntilRelease, .dirty:
                return .passThrough
            }
        }

        // 4. Route to modifier-only or chord handler.
        if let chordKey = binding.requiredKeyCode {
            return processChord(event, chordKey: chordKey, now: now)
        } else {
            return processModifierOnly(event, now: now)
        }
    }

    var isRecordingActive: Bool {
        switch state {
        case .holding, .locked:
            return true
        case .idle, .stoppingUntilRelease, .dirty:
            return false
        }
    }

    var isLocked: Bool {
        if case .locked = state { return true }
        return false
    }

    // MARK: - Modifier-Only Processing (Fn, Right ⌥, Fn+⌥, etc.)

    private func processModifierOnly(_ event: HotKeyInputEvent, now: TimeInterval) -> HotKeyDecision {
        switch event {
        case let .flagsChanged(modifiers, _):
            let exactMatch = binding.matchesModifiersExactly(modifiers)

            switch state {
            case .dirty:
                if modifiers.isEmpty {
                    state = .idle
                }
                return .passThrough

            case .stoppingUntilRelease:
                if modifiers.isEmpty {
                    state = .idle
                }
                return .passThrough

            case .idle:
                if exactMatch {
                    if let lastRelease = lastQuickTapReleaseAt,
                       now - lastRelease <= configuration.doubleTapWindow {
                        lastQuickTapReleaseAt = nil
                        state = .locked(awaitingInitialRelease: true)
                        return HotKeyDecision(action: .startRecording(locked: true), shouldConsume: false)
                    }
                    state = .holding(startedAt: now)
                    return HotKeyDecision(action: .startRecording(locked: false), shouldConsume: false)
                }
                if !binding.allowsModifiers(modifiers) {
                    lastQuickTapReleaseAt = nil
                    state = .dirty
                }
                return .passThrough

            case let .holding(startedAt):
                if exactMatch {
                    return .passThrough
                }
                // Extra modifier added while holding (e.g. Right ⌥ + ⌘) -> dirty & silent cancel.
                if !binding.allowsModifiers(modifiers) {
                    lastQuickTapReleaseAt = nil
                    state = .dirty
                    return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false)
                }
                // Binding released (all or part of the modifier combo lifted).
                let elapsed = now - startedAt
                let minHold = binding.isSingleModifier
                    ? configuration.singleModifierMinHold
                    : configuration.chordDoubleTapMaxHold
                if elapsed < minHold {
                    lastQuickTapReleaseAt = now
                    state = modifiers.isEmpty ? .idle : .stoppingUntilRelease
                    return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false)
                } else {
                    lastQuickTapReleaseAt = nil
                    state = modifiers.isEmpty ? .idle : .stoppingUntilRelease
                    return HotKeyDecision(action: .stopRecording, shouldConsume: false)
                }

            case let .locked(awaitingInitialRelease):
                if awaitingInitialRelease {
                    if modifiers.isEmpty || !exactMatch {
                        state = .locked(awaitingInitialRelease: false)
                    }
                    return .passThrough
                }
                if exactMatch {
                    lastQuickTapReleaseAt = nil
                    state = .stoppingUntilRelease
                    return HotKeyDecision(action: .stopRecording, shouldConsume: false)
                }
                return .passThrough
            }

        case let .keyDown(_, modifiers, _):
            switch state {
            case .holding:
                // Another key pressed while holding modifier hotkey (e.g. Right ⌥ + C)
                // -> cancel silently and stay dirty until all modifiers release.
                lastQuickTapReleaseAt = nil
                state = modifiers.isEmpty ? .idle : .dirty
                return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false)
            case .idle:
                if !modifiers.isEmpty {
                    lastQuickTapReleaseAt = nil
                    state = .dirty
                }
                return .passThrough
            case .locked, .stoppingUntilRelease, .dirty:
                return .passThrough
            }

        case .keyUp:
            return .passThrough

        case .mouseDown:
            return .passThrough
        }
    }

    // MARK: - Chord Processing (⌥Space, etc.)

    private func processChord(
        _ event: HotKeyInputEvent,
        chordKey: UInt16,
        now: TimeInterval
    ) -> HotKeyDecision {
        switch event {
        case let .keyDown(keyCode, modifiers, isRepeat):
            let isMatch = (keyCode == chordKey) && binding.matchesModifiersExactly(modifiers)

            switch state {
            case .dirty:
                return .passThrough

            case .stoppingUntilRelease:
                if keyCode == chordKey && consumedChordKeyCode == chordKey {
                    return HotKeyDecision(action: .none, shouldConsume: true)
                }
                return .passThrough

            case .idle:
                if isMatch {
                    if isRepeat {
                        return HotKeyDecision(action: .none, shouldConsume: true)
                    }
                    consumedChordKeyCode = chordKey
                    if let lastRelease = lastQuickTapReleaseAt,
                       now - lastRelease <= configuration.doubleTapWindow {
                        lastQuickTapReleaseAt = nil
                        state = .locked(awaitingInitialRelease: true)
                        return HotKeyDecision(action: .startRecording(locked: true), shouldConsume: true)
                    }
                    state = .holding(startedAt: now)
                    return HotKeyDecision(action: .startRecording(locked: false), shouldConsume: true)
                }
                if !modifiers.isEmpty && keyCode != chordKey {
                    lastQuickTapReleaseAt = nil
                    state = .dirty
                }
                return .passThrough

            case .holding:
                if keyCode == chordKey {
                    // Key repeat while holding chord -> swallow cleanly.
                    return HotKeyDecision(action: .none, shouldConsume: true)
                }
                // Different key pressed while holding chord -> cancel silently & dirty.
                lastQuickTapReleaseAt = nil
                consumedChordKeyCode = nil
                state = modifiers.isEmpty ? .idle : .dirty
                return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false)

            case let .locked(awaitingInitialRelease):
                if isMatch {
                    if isRepeat || awaitingInitialRelease {
                        return HotKeyDecision(action: .none, shouldConsume: true)
                    }
                    consumedChordKeyCode = chordKey
                    lastQuickTapReleaseAt = nil
                    state = .stoppingUntilRelease
                    return HotKeyDecision(action: .stopRecording, shouldConsume: true)
                }
                return .passThrough
            }

        case let .keyUp(keyCode, _):
            let shouldConsumeUp = (keyCode == chordKey && consumedChordKeyCode == chordKey)
            if shouldConsumeUp {
                consumedChordKeyCode = nil
            }

            switch state {
            case let .holding(startedAt):
                guard keyCode == chordKey else { return .passThrough }
                let elapsed = now - startedAt
                if elapsed < configuration.chordDoubleTapMaxHold {
                    lastQuickTapReleaseAt = now
                    state = .idle
                    return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: shouldConsumeUp)
                } else {
                    lastQuickTapReleaseAt = nil
                    state = .idle
                    return HotKeyDecision(action: .stopRecording, shouldConsume: shouldConsumeUp)
                }

            case let .locked(awaitingInitialRelease):
                if awaitingInitialRelease && keyCode == chordKey {
                    state = .locked(awaitingInitialRelease: false)
                }
                return HotKeyDecision(action: .none, shouldConsume: shouldConsumeUp)

            case .stoppingUntilRelease:
                if keyCode == chordKey {
                    state = .idle
                }
                return HotKeyDecision(action: .none, shouldConsume: shouldConsumeUp)

            case .idle, .dirty:
                return HotKeyDecision(action: .none, shouldConsume: shouldConsumeUp)
            }

        case let .flagsChanged(modifiers, _):
            switch state {
            case .dirty:
                if modifiers.isEmpty {
                    state = .idle
                }
                return .passThrough

            case .stoppingUntilRelease:
                if modifiers.isEmpty && consumedChordKeyCode == nil {
                    state = .idle
                }
                return .passThrough

            case let .holding(startedAt):
                if !binding.allowsModifiers(modifiers) {
                    lastQuickTapReleaseAt = nil
                    consumedChordKeyCode = nil
                    state = .dirty
                    return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false)
                }
                if !binding.matchesModifiersExactly(modifiers) {
                    let elapsed = now - startedAt
                    if elapsed < configuration.chordDoubleTapMaxHold {
                        lastQuickTapReleaseAt = now
                        state = .idle
                        return HotKeyDecision(action: .cancelRecording(silent: true), shouldConsume: false)
                    } else {
                        lastQuickTapReleaseAt = nil
                        state = .idle
                        return HotKeyDecision(action: .stopRecording, shouldConsume: false)
                    }
                }
                return .passThrough

            case let .locked(awaitingInitialRelease):
                if awaitingInitialRelease && !binding.matchesModifiersExactly(modifiers) {
                    state = .locked(awaitingInitialRelease: false)
                }
                return .passThrough

            case .idle:
                if !binding.allowsModifiers(modifiers) {
                    lastQuickTapReleaseAt = nil
                    state = .dirty
                }
                return .passThrough
            }

        case .mouseDown:
            return .passThrough
        }
    }

    private func isPasteLastShortcut(keyCode: UInt16, modifiers: HotKeyModifiers) -> Bool {
        guard keyCode == configuration.pasteLastKeyCode else { return false }
        let hasOption = modifiers.hasAnyOption
        let hasShift = modifiers.contains(.shift)
        let extra = modifiers.subtracting([.leftOption, .rightOption, .shift])
        return hasOption && hasShift && extra.isEmpty
    }
}

// MARK: - CGEventTap + NSEvent Fallback Global Hotkey Controller

/// Installs a `CGEventTap` (capable of swallowing matched chords like `⌥Space`,
/// `ESC` during recording, and `⌥⇧V`) with automatic fallback to `NSEvent`
/// monitors when the tap cannot yet be created.
final class GlobalHotKeyController {
    static let hotkeyComboDefaultsKey = "hotkeyCombo"

    let processor: HotKeyProcessor
    var isRecordingProvider: () -> Bool = { false }
    var onAction: (HotKeyAction) -> Void = { _ in }

    private let userDefaults: UserDefaults
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var inputSourceObserver: NSObjectProtocol?
    private var defaultsObserver: NSObjectProtocol?
    private(set) var defaultsRefreshCount: Int = 0

    var isUsingEventTap: Bool { eventTap != nil }

    init(
        binding: HotKeyBinding = .optionSpace,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        var config = HotKeyProcessor.Configuration()
        config.pasteLastKeyCode = KeyboardLayout.vKeyCode()
        self.processor = HotKeyProcessor(binding: binding, configuration: config)
        observeDefaultsChanges()
    }

    deinit {
        stop()
    }

    func start() {
        refreshBindingFromDefaults()
        observeDefaultsChanges()
        refreshKeyboardLayout()
        observeKeyboardLayoutChanges()

        if !installEventTap() {
            installFallbackMonitors()
        }
    }

    /// Re-attempts `CGEventTap` creation (e.g. immediately after Accessibility
    /// permission is granted) and tears down fallback monitors once active.
    func upgradeToEventTapIfPossible() {
        guard eventTap == nil else { return }
        if installEventTap() {
            removeFallbackMonitors()
        }
    }

    func stop() {
        if let observer = defaultsObserver {
            NotificationCenter.default.removeObserver(observer)
            defaultsObserver = nil
        }
        if let observer = inputSourceObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            inputSourceObserver = nil
        }
        removeEventTap()
        removeFallbackMonitors()
        processor.reset()
    }

    func setBinding(_ binding: HotKeyBinding) {
        processor.binding = binding
    }

    func refreshBindingFromDefaults() {
        defaultsRefreshCount += 1
        let raw = userDefaults.string(forKey: Self.hotkeyComboDefaultsKey)
        processor.binding = HotKeyBinding.fromStoredValue(raw)
    }

    func refreshKeyboardLayout() {
        processor.configuration.pasteLastKeyCode = KeyboardLayout.vKeyCode()
    }

    private func observeDefaultsChanges() {
        guard defaultsObserver == nil else { return }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: userDefaults,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                self?.refreshBindingFromDefaults()
            } else {
                DispatchQueue.main.async {
                    self?.refreshBindingFromDefaults()
                }
            }
        }
    }

    private func observeKeyboardLayoutChanges() {
        guard inputSourceObserver == nil else { return }
        inputSourceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshKeyboardLayout()
        }
    }

    // MARK: - CGEventTap

    @discardableResult
    private func installEventTap() -> Bool {
        guard eventTap == nil else { return true }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let controller = Unmanaged<GlobalHotKeyController>.fromOpaque(refcon).takeUnretainedValue()
                return controller.handleCGEvent(type: type, event: event)
            },
            userInfo: userInfo
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        eventTap = tap
        runLoopSource = source
        return true
    }

    private func removeEventTap() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
    }

    private func handleCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = HotKeyModifiers.from(cgFlags: event.flags, keyCode: keyCode)
        let input: HotKeyInputEvent

        switch type {
        case .flagsChanged:
            input = .flagsChanged(modifiers: modifiers, keyCode: keyCode)
        case .keyDown:
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            input = .keyDown(keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat)
        case .keyUp:
            input = .keyUp(keyCode: keyCode, modifiers: modifiers)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            input = .mouseDown(modifiers: modifiers)
        default:
            return Unmanaged.passUnretained(event)
        }

        let now = ProcessInfo.processInfo.systemUptime
        let decision = processor.process(
            input,
            now: now,
            isRecordingExternally: isRecordingProvider()
        )
        if decision.action != .none {
            let action = decision.action
            DispatchQueue.main.async { [weak self] in
                self?.onAction(action)
            }
        }
        return decision.shouldConsume ? nil : Unmanaged.passUnretained(event)
    }

    // MARK: - NSEvent Fallback Monitors

    private func installFallbackMonitors() {
        guard globalMonitor == nil, localMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .flagsChanged, .keyDown, .keyUp,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
        ]
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            _ = self?.handleNSEvent(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            return self.handleNSEvent(event) ? nil : event
        }
    }

    private func removeFallbackMonitors() {
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        if let monitor = localMonitor {
            NSEvent.removeMonitor(monitor)
            localMonitor = nil
        }
    }

    @discardableResult
    func handleNSEvent(_ event: NSEvent) -> Bool {
        let keyCode: UInt16 = (event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged)
            ? event.keyCode
            : 0
        let modifiers = HotKeyModifiers.from(nsFlags: event.modifierFlags, keyCode: keyCode)

        let input: HotKeyInputEvent
        switch event.type {
        case .flagsChanged:
            input = .flagsChanged(modifiers: modifiers, keyCode: keyCode)
        case .keyDown:
            input = .keyDown(keyCode: keyCode, modifiers: modifiers, isRepeat: event.isARepeat)
        case .keyUp:
            input = .keyUp(keyCode: keyCode, modifiers: modifiers)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            input = .mouseDown(modifiers: modifiers)
        default:
            return false
        }

        let decision = processor.process(
            input,
            now: ProcessInfo.processInfo.systemUptime,
            isRecordingExternally: isRecordingProvider()
        )
        if decision.action != .none {
            onAction(decision.action)
        }
        return decision.shouldConsume
    }
}
