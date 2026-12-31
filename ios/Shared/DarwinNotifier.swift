import CoreFoundation
import Foundation

/// Public CoreFoundation Darwin notification names used for low-latency IPC
/// between the Whispy host app and the WhispyKeyboard extension.
public enum DarwinNotificationName: String, CaseIterable, Sendable {
    // Commands: WhispyKeyboard -> Whispy Host App
    case cmdStart = "com.whispy.cmd.start"
    case cmdStop = "com.whispy.cmd.stop"
    case cmdCancel = "com.whispy.cmd.cancel"
    case cmdPing = "com.whispy.cmd.ping"
    case keyboardConsumed = "com.whispy.keyboard.consumed"

    // Events: Whispy Host App -> WhispyKeyboard
    case stateChanged = "com.whispy.state.changed"
    case transcriptChanged = "com.whispy.transcript.changed"
    case hostPong = "com.whispy.host.pong"

    var cfName: CFNotificationName {
        CFNotificationName(rawValue as CFString)
    }
}

/// RAII registration token for a Darwin notification observer.
/// Automatically unregisters from `CFNotificationCenterGetDarwinNotifyCenter()` on deinit.
public final class DarwinNotificationToken {
    private var boxPointer: UnsafeMutableRawPointer?
    private let cfName: CFString

    fileprivate init(boxPointer: UnsafeMutableRawPointer, cfName: CFString) {
        self.boxPointer = boxPointer
        self.cfName = cfName
    }

    public func invalidate() {
        guard let ptr = boxPointer else { return }
        boxPointer = nil
        let box = Unmanaged<DarwinObserverBox>.fromOpaque(ptr).takeUnretainedValue()
        box.markInvalidated()
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterRemoveObserver(center, ptr, CFNotificationName(cfName), nil)
        Unmanaged<DarwinObserverBox>.fromOpaque(ptr).release()
    }

    deinit {
        invalidate()
    }
}

private final class DarwinObserverBox {
    let handler: () -> Void
    private let lock = NSLock()
    private var invalidated = false

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    func markInvalidated() {
        lock.lock()
        invalidated = true
        lock.unlock()
    }

    var isInvalidated: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated
    }
}

private func darwinNotificationTrampoline(
    center: CFNotificationCenter?,
    observer: UnsafeMutableRawPointer?,
    name: CFNotificationName?,
    object: UnsafeRawPointer?,
    userInfo: CFDictionary?
) {
    guard let observer else { return }
    let box = Unmanaged<DarwinObserverBox>.fromOpaque(observer).takeUnretainedValue()
    guard !box.isInvalidated else { return }
    DispatchQueue.main.async {
        guard !box.isInvalidated else { return }
        box.handler()
    }
}

/// Thin, 100% public-API wrapper over `CFNotificationCenterGetDarwinNotifyCenter()`.
public enum DarwinNotifier {
    public static func post(_ name: DarwinNotificationName) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, name.cfName, nil, nil, true)
    }

    public static func observe(
        _ name: DarwinNotificationName,
        handler: @escaping () -> Void
    ) -> DarwinNotificationToken {
        let box = DarwinObserverBox(handler: handler)
        let pointer = Unmanaged.passRetained(box).toOpaque()
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            pointer,
            darwinNotificationTrampoline,
            name.rawValue as CFString,
            nil,
            .deliverImmediately
        )
        return DarwinNotificationToken(boxPointer: pointer, cfName: name.rawValue as CFString)
    }
}
