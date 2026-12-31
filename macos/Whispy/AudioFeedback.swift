import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

// MARK: - Recording Audio Behavior Setting

/// User-selected behavior for system audio while dictation is active.
enum RecordingAudioBehavior: String, CaseIterable, Identifiable {
    case off = "off"
    case duckVolume = "duck_volume"
    case pauseMedia = "pause_media"

    var id: String { rawValue }

    static func fromStoredValue(_ value: String?) -> RecordingAudioBehavior {
        guard let value, let behavior = RecordingAudioBehavior(rawValue: value) else {
            return .off
        }
        return behavior
    }

    var displayName: String {
        switch self {
        case .off: return "Off"
        case .duckVolume: return "Duck volume"
        case .pauseMedia: return "Pause media"
        }
    }

    var subtitle: String {
        switch self {
        case .off: return "Leave system audio untouched"
        case .duckVolume: return "Lower output volume to 15% while recording"
        case .pauseMedia: return "Pause Music or Spotify while recording"
        }
    }
}

// MARK: - System Volume Backend (CoreAudio)

protocol SystemVolumeBackend {
    func defaultOutputDeviceID() -> AudioDeviceID?
    func getVolume(deviceID: AudioDeviceID) -> Float?
    @discardableResult
    func setVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool
}

struct CoreAudioVolumeBackend: SystemVolumeBackend {
    func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }
        return deviceID
    }

    func getVolume(deviceID: AudioDeviceID) -> Float? {
        var volume: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        var virtualAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualAddress) {
            let status = AudioObjectGetPropertyData(deviceID, &virtualAddress, 0, nil, &size, &volume)
            if status == noErr { return volume }
        }

        // Fallback to scalar channel volume if virtual main volume is unavailable.
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            if AudioObjectHasProperty(deviceID, &address) {
                let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &volume)
                if status == noErr { return volume }
            }
        }
        return nil
    }

    @discardableResult
    func setVolume(_ volume: Float, deviceID: AudioDeviceID) -> Bool {
        var clamped = max(0, min(1, volume))
        let size = UInt32(MemoryLayout<Float32>.size)
        var virtualAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(deviceID, &virtualAddress) {
            var settable = DarwinBoolean(false)
            if AudioObjectIsPropertySettable(deviceID, &virtualAddress, &settable) == noErr,
               settable.boolValue {
                let status = AudioObjectSetPropertyData(deviceID, &virtualAddress, 0, nil, size, &clamped)
                if status == noErr { return true }
            }
        }

        var succeeded = false
        for element: AudioObjectPropertyElement in [kAudioObjectPropertyElementMain, 1, 2] {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: element
            )
            guard AudioObjectHasProperty(deviceID, &address) else { continue }
            var settable = DarwinBoolean(false)
            guard AudioObjectIsPropertySettable(deviceID, &address, &settable) == noErr,
                  settable.boolValue else { continue }
            if AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &clamped) == noErr {
                succeeded = true
            }
        }
        return succeeded
    }
}

// MARK: - Media Playback Backend (Music & Spotify)

enum ManagedMediaPlayer: String, CaseIterable, Equatable, Hashable {
    case music = "Music"
    case spotify = "Spotify"

    var bundleID: String {
        switch self {
        case .music: return "com.apple.Music"
        case .spotify: return "com.spotify.client"
        }
    }
}

protocol MediaPlaybackBackend {
    func isRunning(_ player: ManagedMediaPlayer) -> Bool
    func isPlaying(_ player: ManagedMediaPlayer) -> Bool
    func pause(_ player: ManagedMediaPlayer)
    func play(_ player: ManagedMediaPlayer)
}

struct AppleScriptMediaBackend: MediaPlaybackBackend {
    func isRunning(_ player: ManagedMediaPlayer) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == player.bundleID }
    }

    func isPlaying(_ player: ManagedMediaPlayer) -> Bool {
        guard isRunning(player) else { return false }
        let script = """
        tell application "\(player.rawValue)"
            if player state is playing then
                return "playing"
            else
                return "other"
            end if
        end tell
        """
        return runAppleScript(script) == "playing"
    }

    func pause(_ player: ManagedMediaPlayer) {
        guard isRunning(player) else { return }
        _ = runAppleScript("tell application \"\(player.rawValue)\" to pause")
    }

    func play(_ player: ManagedMediaPlayer) {
        guard isRunning(player) else { return }
        _ = runAppleScript("tell application \"\(player.rawValue)\" to play")
    }

    private func runAppleScript(_ source: String) -> String? {
        guard let script = NSAppleScript(source: source) else { return nil }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        if errorDict != nil { return nil }
        return descriptor.stringValue
    }
}

// MARK: - Recording Audio Ducking / Media Pause Coordinator

/// Coordinates debounced CoreAudio output ducking (15% target after 250 ms)
/// or Music/Spotify pause/resume during active recording, guaranteeing clean
/// restoration on stop, cancel, or app termination.
final class RecordingAudioController {
    static let defaultDebounceSeconds: TimeInterval = 0.25
    static let duckTargetVolume: Float = 0.15

    private let volumeBackend: SystemVolumeBackend
    private let mediaBackend: MediaPlaybackBackend
    private let debounceSeconds: TimeInterval
    private let queue: DispatchQueue

    private var pendingWorkItem: DispatchWorkItem?
    private var duckedState: (deviceID: AudioDeviceID, originalVolume: Float)?
    private var pausedPlayers: [ManagedMediaPlayer] = []
    private var isSessionActive = false

    init(
        volumeBackend: SystemVolumeBackend = CoreAudioVolumeBackend(),
        mediaBackend: MediaPlaybackBackend = AppleScriptMediaBackend(),
        debounceSeconds: TimeInterval = RecordingAudioController.defaultDebounceSeconds,
        queue: DispatchQueue = DispatchQueue(label: "com.whispy.audio-ducking", qos: .userInitiated)
    ) {
        self.volumeBackend = volumeBackend
        self.mediaBackend = mediaBackend
        self.debounceSeconds = debounceSeconds
        self.queue = queue
    }

    func beginRecording(behavior: RecordingAudioBehavior) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingWorkItem?.cancel()
            self.pendingWorkItem = nil
            self.isSessionActive = true

            guard behavior != .off else { return }

            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isSessionActive else { return }
                self.pendingWorkItem = nil
                switch behavior {
                case .off:
                    break
                case .duckVolume:
                    self.applyDuckVolume()
                case .pauseMedia:
                    self.applyPauseMedia()
                }
            }
            self.pendingWorkItem = work
            if self.debounceSeconds <= 0 {
                work.perform()
            } else {
                self.queue.asyncAfter(deadline: .now() + self.debounceSeconds, execute: work)
            }
        }
    }

    /// Restores any ducked volume or paused media. Pass `synchronous: true`
    /// during `applicationWillTerminate` so restoration finishes before exit.
    func endRecording(synchronous: Bool = false) {
        let block: () -> Void = { [weak self] in
            guard let self else { return }
            self.isSessionActive = false
            self.pendingWorkItem?.cancel()
            self.pendingWorkItem = nil
            self.restoreIfNeeded()
        }
        if synchronous {
            queue.sync(execute: block)
        } else {
            queue.async(execute: block)
        }
    }

    private func applyDuckVolume() {
        guard duckedState == nil,
              let deviceID = volumeBackend.defaultOutputDeviceID(),
              let currentVolume = volumeBackend.getVolume(deviceID: deviceID) else {
            return
        }
        let target = min(currentVolume, Self.duckTargetVolume)
        guard target < currentVolume else { return }
        if volumeBackend.setVolume(target, deviceID: deviceID) {
            duckedState = (deviceID: deviceID, originalVolume: currentVolume)
        }
    }

    private func applyPauseMedia() {
        guard pausedPlayers.isEmpty else { return }
        for player in ManagedMediaPlayer.allCases {
            if mediaBackend.isRunning(player) && mediaBackend.isPlaying(player) {
                mediaBackend.pause(player)
                pausedPlayers.append(player)
            }
        }
    }

    private func restoreIfNeeded() {
        if let saved = duckedState {
            _ = volumeBackend.setVolume(saved.originalVolume, deviceID: saved.deviceID)
            duckedState = nil
        }
        if !pausedPlayers.isEmpty {
            let toResume = pausedPlayers
            pausedPlayers.removeAll()
            for player in toResume where mediaBackend.isRunning(player) {
                mediaBackend.play(player)
            }
        }
    }
}

// MARK: - Zero-Idle Tactile Sound Cues (AVAudioEngine + 10 s Idle Shutdown)

enum TactileSoundCue: CaseIterable, Equatable {
    case start
    case stop
    case cancel

    /// All cues are strictly < 35 ms for instantaneous tactile feedback.
    var durationSeconds: Double {
        switch self {
        case .start:  return 0.028
        case .stop:   return 0.030
        case .cancel: return 0.032
        }
    }
}

/// Synthesizes ultra-short (<35 ms) warm tactile PCM cues and plays them via
/// `AVAudioEngine` with Hex's 10-second idle shutdown timer so `coreaudiod`
/// never spins while Whispy is idle.
final class TactileSoundCuePlayer {
    static let sampleRate: Double = 44_100
    static let defaultIdleShutdownSeconds: TimeInterval = 10.0

    private let idleShutdownSeconds: TimeInterval
    private let queue: DispatchQueue
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var idleShutdownWorkItem: DispatchWorkItem?
    private var buffers: [TactileSoundCue: AVAudioPCMBuffer] = [:]

    var isEngineActive: Bool {
        queue.sync { engine != nil }
    }

    init(
        idleShutdownSeconds: TimeInterval = TactileSoundCuePlayer.defaultIdleShutdownSeconds,
        queue: DispatchQueue = DispatchQueue(label: "com.whispy.sound-cues", qos: .userInteractive)
    ) {
        self.idleShutdownSeconds = idleShutdownSeconds
        self.queue = queue
    }

    deinit {
        shutdownNow()
    }

    func play(_ cue: TactileSoundCue) {
        queue.async { [weak self] in
            self?.playOnQueue(cue)
        }
    }

    func shutdownNow() {
        queue.sync {
            teardownEngineLocked()
        }
    }

    // MARK: - PCM Synthesis (Pure & Unit-Testable)

    static func synthesizeSamples(
        for cue: TactileSoundCue,
        sampleRate: Double = TactileSoundCuePlayer.sampleRate
    ) -> [Float] {
        let frameCount = max(1, Int((cue.durationSeconds * sampleRate).rounded()))
        var samples = [Float](repeating: 0, count: frameCount)
        let attackFrames = max(1, Int(0.002 * sampleRate))
        let releaseFrames = max(1, Int(0.004 * sampleRate))

        let startFreq: Double
        let endFreq: Double
        let harmonicMix: Double
        let decayRate: Double
        let gain: Double

        switch cue {
        case .start:
            // Warm rising tactile tap (28 ms)
            startFreq = 520
            endFreq = 700
            harmonicMix = 0.16
            decayRate = 5.5
            gain = 0.18
        case .stop:
            // Soft settling downward tap (30 ms)
            startFreq = 640
            endFreq = 460
            harmonicMix = 0.14
            decayRate = 5.8
            gain = 0.16
        case .cancel:
            // Low damped wooden thud (32 ms)
            startFreq = 330
            endFreq = 210
            harmonicMix = 0.10
            decayRate = 6.8
            gain = 0.17
        }

        var phase = 0.0
        for index in 0..<frameCount {
            let progress = Double(index) / Double(max(1, frameCount - 1))
            let frequency = startFreq + (endFreq - startFreq) * progress
            phase += 2.0 * Double.pi * frequency / sampleRate

            let attackEnv: Double = index < attackFrames
                ? 0.5 * (1.0 - cos(Double.pi * Double(index) / Double(attackFrames)))
                : 1.0
            let tailIndex = frameCount - 1 - index
            let releaseEnv: Double = tailIndex < releaseFrames
                ? 0.5 * (1.0 - cos(Double.pi * Double(tailIndex) / Double(releaseFrames)))
                : 1.0
            let decayEnv = exp(-decayRate * progress)

            let tone = sin(phase) + harmonicMix * sin(phase * 2.0)
            samples[index] = Float(gain * attackEnv * releaseEnv * decayEnv * tone)
        }
        return samples
    }

    static func makeBuffer(
        for cue: TactileSoundCue,
        sampleRate: Double = TactileSoundCuePlayer.sampleRate
    ) -> AVAudioPCMBuffer? {
        let samples = synthesizeSamples(for: cue, sampleRate: sampleRate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(
                  pcmFormat: format,
                  frameCapacity: AVAudioFrameCount(samples.count)
              ) else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        if let channel = buffer.floatChannelData?[0] {
            for index in 0..<samples.count {
                channel[index] = samples[index]
            }
        }
        return buffer
    }

    // MARK: - Private Engine Lifecycle

    private func playOnQueue(_ cue: TactileSoundCue) {
        idleShutdownWorkItem?.cancel()
        idleShutdownWorkItem = nil

        let buffer: AVAudioPCMBuffer
        if let cached = buffers[cue] {
            buffer = cached
        } else if let created = Self.makeBuffer(for: cue) {
            buffers[cue] = created
            buffer = created
        } else {
            return
        }

        if engine == nil {
            let newEngine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            newEngine.attach(node)
            newEngine.connect(node, to: newEngine.mainMixerNode, format: buffer.format)
            engine = newEngine
            playerNode = node
        }

        guard let engine, let playerNode else { return }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                teardownEngineLocked()
                return
            }
        }

        playerNode.stop()
        playerNode.scheduleBuffer(buffer, at: nil, options: [])
        playerNode.play()

        scheduleIdleShutdownLocked()
    }

    private func scheduleIdleShutdownLocked() {
        idleShutdownWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.teardownEngineLocked()
        }
        idleShutdownWorkItem = work
        queue.asyncAfter(deadline: .now() + idleShutdownSeconds, execute: work)
    }

    private func teardownEngineLocked() {
        idleShutdownWorkItem?.cancel()
        idleShutdownWorkItem = nil
        playerNode?.stop()
        engine?.stop()
        engine?.reset()
        playerNode = nil
        engine = nil
    }
}
