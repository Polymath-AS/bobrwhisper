import Foundation

/// Atomic persistence store for `SharedLiveSnapshot`.
/// Writes an atomic JSON file in the App Group container (when available) AND
/// mirrors the encoded payload in the App Group `UserDefaults` suite so IPC
/// works reliably both on devices with App Group provisioning and on unsigned
/// Simulator builds.
public final class SharedStateStore: @unchecked Sendable {
    public static let stateFilename = "live-state.json"
    public static let defaultsKey = "whispy.liveState.v2"

    private let fileURL: URL?
    private let userDefaults: UserDefaults?
    private let lock = NSLock()

    public init(directoryURL: URL?, userDefaults: UserDefaults?) {
        self.fileURL = directoryURL?.appendingPathComponent(Self.stateFilename, isDirectory: false)
        self.userDefaults = userDefaults
    }

    public func write(_ snapshot: SharedLiveSnapshot) {
        lock.lock()
        defer { lock.unlock() }
        writeUnlocked(snapshot)
    }

    public func read() -> SharedLiveSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return readUnlocked()
    }

    @discardableResult
    public func update(_ mutate: (inout SharedLiveSnapshot) -> Void) -> SharedLiveSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var snapshot = readUnlocked()
        mutate(&snapshot)
        snapshot.updatedAtUnixMs = SharedLiveSnapshot.nowUnixMs()
        writeUnlocked(snapshot)
        return snapshot
    }

    private func writeUnlocked(_ snapshot: SharedLiveSnapshot) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(snapshot) else { return }
        if let fileURL {
            let dir = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: [.atomic])
        }
        userDefaults?.set(data, forKey: Self.defaultsKey)
    }

    private func readUnlocked() -> SharedLiveSnapshot {
        let decoder = JSONDecoder()
        var fileSnapshot: SharedLiveSnapshot?
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? decoder.decode(SharedLiveSnapshot.self, from: data) {
            fileSnapshot = decoded
        }

        var defaultsSnapshot: SharedLiveSnapshot?
        if let data = userDefaults?.data(forKey: Self.defaultsKey),
           let decoded = try? decoder.decode(SharedLiveSnapshot.self, from: data) {
            defaultsSnapshot = decoded
        }

        switch (fileSnapshot, defaultsSnapshot) {
        case let (lhs?, rhs?):
            return lhs.updatedAtUnixMs >= rhs.updatedAtUnixMs ? lhs : rhs
        case let (lhs?, nil):
            return lhs
        case let (nil, rhs?):
            return rhs
        case (nil, nil):
            return SharedLiveSnapshot()
        }
    }
}

public enum KeyboardSharedState {
    public static let appGroupID = "group.com.whispy.shared"

    public static let store: SharedStateStore = {
        let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID
        )
        let defaults = UserDefaults(suiteName: appGroupID)
        return SharedStateStore(directoryURL: container, userDefaults: defaults)
    }()

    public static func modelsDirectory() -> URL {
        if let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupID
        ) {
            return container.appendingPathComponent("models", isDirectory: true)
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("models", isDirectory: true)
    }

    public static func readSnapshot() -> SharedLiveSnapshot {
        store.read()
    }

    public static func writeSnapshot(_ snapshot: SharedLiveSnapshot) {
        store.write(snapshot)
    }

    @discardableResult
    public static func updateSnapshot(_ mutate: (inout SharedLiveSnapshot) -> Void) -> SharedLiveSnapshot {
        store.update(mutate)
    }
}
