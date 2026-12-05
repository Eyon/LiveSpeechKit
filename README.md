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
    .package(url: "https://github.com/Eyon/LiveSpeechKit.git", from: "0.4.0")
]
```

## Usage

```swift
import LiveSpeechKit

@State private var speech = LiveSpeechSession()

// Resolve against what this device can actually transcribe (skips e.g. ru/ar/nl/sv when unavailable,
// keeps regional variants like pt-PT / es-MX / en-GB, maps zh-Hant to zh-TW)
let resolution = await LiveSpeechLanguage.resolvedSupportedPreference()
if resolution.isFallback {
    // Tell the user why speech is recognized in `resolution.language`
}

// Start listening immediately
speech.start(
    LiveSpeechConfiguration(
        locale: resolution.locale,
        maxDuration: .seconds(60),
        contextualStrings: ["Purintor", "Typst"]
    )
)

// Model downloads run in a shared installer that outlives sessions: cancelling a session
// mid-download does not abort it. Prefetch after a language change and observe progress:
LiveSpeechModelInstaller.shared.prefetch(resolution.locale)
let progress = LiveSpeechModelInstaller.shared.progress(for: resolution.locale)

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
