# BobrWhisper

Local-first voice-to-text. Alternative to SuperWhisper/Wispr Flow.

## Commands

```bash
zig build                  # Build library + CLI
zig build run              # Build and run macOS app
zig build run-cli          # Run CLI
zig build test             # Run all Zig + C ABI smoke tests
zig build test-core        # Pure-Zig core policy/state-machine tests
zig build test-audio       # Standalone audio library tests
zig build test-capture     # Standalone capture library tests
zig build test-libwhisper  # Standalone libwhisper + C smoke tests
zig build libaudio         # Build/install standalone libbobrwhisper-audio
zig build libcapture       # Build/install standalone libbobrwhisper-capture
zig build libwhisper       # Build/install standalone libwhisper (libbobrwhisper)
zig build bench-simd       # Scalar vs. vector timings for the audio helpers
zig build xcframework      # Build XCFramework for macOS
zig build xcframework-ios  # Build XCFramework for iOS (device + simulator)
zig build macos            # Build macOS app via Xcode
zig build ios              # Build iOS app via Xcode

./zig-out/bin/bobrwhisper-cli help
./zig-out/bin/bobrwhisper-cli live  # Live transcription mode
```

## Architecture

- **Zig core** (`src/`, `pkg/asr/`) - C ABI library consumed by Swift and standalone C/Zig libraries
- **Swift macOS app** (`macos/`) - Native macOS menubar app + tests (`BobrWhisperTests`)
- **Swift iOS app** (`ios/`) - Native iOS app + keyboard extension (`BobrWhisperKeyboard`)
- **C headers**:
  - `include/bobrwhisper.h` - App FFI bridge (session-based recording API)
  - `include/libwhisper.h` - Standalone transcription C ABI
  - `include/bobrwhisper/{audio,capture}.h` - Standalone audio & capture C ABIs
- **XCFrameworks**:
  - `macos/BobrWhisperKit.xcframework` - macOS arm64
  - `ios/BobrWhisperKit.xcframework` - iOS device (`ios-arm64`) + simulator (`ios-arm64-simulator`)
- **Build modules** (`src/build/`) - Zig build helpers for dependencies and Apple SDK resolution

## Key Files

- `src/main.zig` - C API exports for Swift apps
- `src/c_api.zig` - C ABI types matching `include/bobrwhisper.h`
- `src/App.zig` - Recording session orchestration
- `src/Recorder.zig` - Growable session recorder over `capture.Stream`
- `src/LlmFormatter.zig` - Canonical local GGUF catalog, mutex-guarded `LlamaClient`, and prompt builders
- `src/TextStitch.zig` - Overlap-aware transcript stitching
- `pkg/asr/` - Whisper.cpp runtime adapter (`WhisperCppAdapter.zig`), `ModelRegistry.zig`, `Recognition.zig`
- `src/audio/` - Signal processing (`simd.zig`, `vad.zig`, `level.zig`, `resample.zig`, `wav.zig`, `prepare.zig`)
- `src/capture/` - Cross-platform microphone capture (`Ring.zig`, `coreaudio.zig`, `alsa.zig`)
- `src/cli.zig` - CLI tool (`live`, `transcribe`, `snippet`, `tune`, `models`)
- `src/build/whisper.zig` - Builds whisper.cpp from source
- `src/build/llama.zig` - Builds llama.cpp from source
- `macos/BobrWhisper/AppState.swift` - macOS Swift↔Zig bridge
- `ios/BobrWhisper/AppState.swift` - iOS Swift↔Zig bridge
- `build.zig` - Build system with XCFramework & standalone C library support

## Dependencies

Dependencies are declared in `build.zig.zon` and built from source:

- **whisper.cpp** - Built from source via `src/build/whisper.zig`
  - Fetched from git, compiled with Zig's C/C++ toolchain
- **llama.cpp** - Built from source via `src/build/llama.zig`
  - Provides shared ggml with Metal and Accelerate backends
  - Whisper uses llama's ggml to avoid symbol conflicts

## Models

**Whisper models** are auto-downloaded on first use to `~/.bobrwhisper/models/`.

Manual download:
```bash
mkdir -p ~/.bobrwhisper/models
curl -fsSL -o ~/.bobrwhisper/models/ggml-tiny.bin \
  https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-tiny.bin
```

**Silero VAD model** (~868KB) is bundled in the app resources for automatic silence detection.
- Skips silent segments before transcription for faster processing
- Downloaded via `scripts/download-vad-model.sh` during development
- Bundled in both macOS and iOS app bundles

## Status

- ✅ Zig build system with XCFramework (macOS & iOS device + simulator)
- ✅ whisper.cpp built from source (no pre-built binaries)
- ✅ llama.cpp built from source (no pre-built binaries)
- ✅ Silero VAD for silence detection (bundled in app)
- ✅ Standalone C/Zig libraries (`libbobrwhisper-audio`, `libbobrwhisper-capture`, `libwhisper`)
- ✅ Session-based C ABI header (`include/bobrwhisper.h`)
- ✅ CLI tool with live transcription, corpus recording, and VAD tuning
- ✅ Unified capture stack (`src/capture/` + `src/Recorder.zig`)
- ✅ Swift macOS app builds, launches, and passes unit tests
- ✅ Swift iOS app + keyboard extension build and validate via Xcode

## Feature Parity (iOS ↔ macOS)

| Feature | macOS | iOS |
|---------|-------|-----|
| Recording | ✅ | ✅ |
| Transcription | ✅ | ✅ |
| Model Download | ✅ | ✅ |
| Model Selection | ✅ | ✅ |
| Tone Settings | ✅ | ✅ |
| Filler Word Removal | ✅ | ✅ |
| Auto-Punctuation | ✅ | ✅ |
| Copy to Clipboard | ✅ | ✅ |
| Share | ❌ | ✅ |
| Auto-Paste | ✅ | ❌ |
| llama.cpp Formatting | ✅ | ❌ |
| Menubar Integration | ✅ | ❌ |
| Hotkey Recording | ✅ | ❌ |
| Keyboard Extension | ❌ | ✅ |
