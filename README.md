# LiveSpeechKit

Zero-dependency, headless on-device live speech recognition for iOS 26+ and macOS 26+, built on Apple's `SpeechAnalyzer` and `SpeechTranscriber` with Swift 6 strict concurrency.

## Why LiveSpeechKit?

Apple's `SpeechAnalyzer` + `SpeechTranscriber` API is powerful, but getting hold-to-talk and live dictation right involves subtle CoreAudio, asset, and concurrency details:

- **Instant microphone capture**: intentionally skips blocking `prepareToAnalyze(in:)` and starts `AVAudioEngine` immediately, buffering opening PCM frames in an unbounded `AsyncStream<AnalyzerInput>` while the on-device model warms up—no clipped opening words and no manual prewarmer wasting memory.
- **Off-main-thread audio lifecycle**: runs all `AVAudioSession` and `AVAudioEngine` setup/teardown on a dedicated serial background queue, and automatically finishes on iOS audio interruptions and headset disconnects.
- **Safe PCM handling**: negotiates `bestAvailableAudioFormat(compatibleWith:considering:)`, resamples when needed, and copies CoreAudio tap buffers before yielding asynchronously.
- **Deterministic finalization**: awaits `finalizeAndFinishThroughEndOfInput()` and drains `transcriber.results` completely—no arbitrary sleep hacks.
- **Headless by design**: exposes `@Observable` state (`phase`, `transcript`, `elapsedSeconds`, `audioLevels`, `error`) with typed errors and zero UI or hardcoded localized copy.

## Requirements

- iOS 26.0+ / macOS 26.0+
- Swift 6.2+
- `NSMicrophoneUsageDescription` in your app's `Info.plist`

## Installation

Add `LiveSpeechKit` via Swift Package Manager:

```swift
dependencies: [
    .package(url: "https://github.com/Eyon/LiveSpeechKit.git", from: "0.2.0")
]
```

## Usage

```swift
import LiveSpeechKit

@State private var speech = LiveSpeechSession()

// Start listening immediately (auto-resolves language from system preferences or pass an explicit LiveSpeechLanguage)
speech.start(
    LiveSpeechConfiguration(
        language: .resolvedPreference(),
        maxDuration: .seconds(60),
        contextualStrings: ["Purintor", "Typst"]
    )
)

// Stop and await the finalized transcript
let result = await speech.finish()
switch result {
case .transcript(let text):
    print(text)
case .empty, .cancelled:
    break
}

// Or cancel at any phase
speech.cancel()
```

## License

MIT
