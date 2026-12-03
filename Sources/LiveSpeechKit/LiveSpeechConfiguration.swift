import Foundation
import Speech

/// Configuration for a live on-device speech recognition session.
public struct LiveSpeechConfiguration: Sendable, Equatable {
    /// Controls how long the system retains the loaded speech model after a session ends.
    public enum ModelRetention: Sendable, Equatable {
        case whileInUse
        case lingering
        case processLifetime

        var analyzerRetention: SpeechAnalyzer.Options.ModelRetention {
            switch self {
            case .whileInUse: .whileInUse
            case .lingering: .lingering
            case .processLifetime: .processLifetime
            }
        }
    }

    /// Audio session category configured on iOS during capture.
    public enum AudioSessionCategory: Sendable, Equatable {
        case record
        case playAndRecord
    }

    /// Preferred recognition locale (resolved via `SpeechTranscriber.supportedLocale(equivalentTo:)`).
    public var locale: Locale
    /// Maximum recording duration before the session automatically finishes. Pass `nil` for no limit.
    public var maxDuration: Duration?
    /// Domain-specific vocabulary hints supplied to `AnalysisContext.contextualStrings[.general]`.
    public var contextualStrings: [String]
    /// Number of rolling normalized audio level samples kept in `LiveSpeechSession.audioLevels`.
    public var audioLevelHistoryCount: Int
    /// Polling interval for `elapsedSeconds` and `audioLevels` while recording.
    public var meterUpdateInterval: Duration
    /// System model retention hint passed to `SpeechAnalyzer.Options`.
    public var modelRetention: ModelRetention
    /// Audio session category used on iOS.
    public var audioSessionCategory: AudioSessionCategory
    /// Automatically finishes the session on iOS when an audio interruption begins or the active audio output route disconnects.
    public var stopsOnAudioInterruption: Bool
    /// Keeps the iOS `AVAudioSession` warm for this duration after capture stops (while immediately stopping
    /// `AVAudioEngine` so the system microphone indicator turns off right away). Subsequent turns within this
    /// window skip audio hardware cold-start latency. Automatically skipped if another app is playing audio,
    /// or deactivated immediately on app backgrounding / `cooldown()`. Pass `nil` to deactivate immediately.
    public var audioSessionWarmKeepAlive: Duration?

    public init(
        locale: Locale = .current,
        maxDuration: Duration? = .seconds(60),
        contextualStrings: [String] = [],
        audioLevelHistoryCount: Int = 24,
        meterUpdateInterval: Duration = .milliseconds(75),
        modelRetention: ModelRetention = .lingering,
        audioSessionCategory: AudioSessionCategory = .record,
        stopsOnAudioInterruption: Bool = true,
        audioSessionWarmKeepAlive: Duration? = .seconds(20)
    ) {
        self.locale = locale
        self.maxDuration = maxDuration
        self.contextualStrings = contextualStrings
        self.audioLevelHistoryCount = max(0, audioLevelHistoryCount)
        self.meterUpdateInterval = meterUpdateInterval
        self.modelRetention = modelRetention
        self.audioSessionCategory = audioSessionCategory
        self.stopsOnAudioInterruption = stopsOnAudioInterruption
        self.audioSessionWarmKeepAlive = audioSessionWarmKeepAlive
    }

    public init(
        language: LiveSpeechLanguage,
        maxDuration: Duration? = .seconds(60),
        contextualStrings: [String] = [],
        audioLevelHistoryCount: Int = 24,
        meterUpdateInterval: Duration = .milliseconds(75),
        modelRetention: ModelRetention = .lingering,
        audioSessionCategory: AudioSessionCategory = .record,
        stopsOnAudioInterruption: Bool = true,
        audioSessionWarmKeepAlive: Duration? = .seconds(20)
    ) {
        self.init(
            locale: language.locale,
            maxDuration: maxDuration,
            contextualStrings: contextualStrings,
            audioLevelHistoryCount: audioLevelHistoryCount,
            meterUpdateInterval: meterUpdateInterval,
            modelRetention: modelRetention,
            audioSessionCategory: audioSessionCategory,
            stopsOnAudioInterruption: stopsOnAudioInterruption,
            audioSessionWarmKeepAlive: audioSessionWarmKeepAlive
        )
    }
}

/// Lifecycle phase of a `LiveSpeechSession`.
public enum LiveSpeechPhase: Sendable, Equatable {
    case idle
    case preparing
    case downloading
    case recording
    case finishing
}

/// Typed errors emitted by `LiveSpeechSession` with no hardcoded UI copy.
public enum LiveSpeechError: Error, Sendable, Equatable {
    case microphonePermissionDenied
    case audioEngineUnavailable
    case speechUnavailable
    case unsupportedLocale(Locale)
    case modelDownloadFailed(String)
    case recognitionFailed(String)
}

/// Outcome returned when a recording session finishes.
public enum LiveSpeechResult: Sendable, Equatable {
    case transcript(String)
    case empty
    case cancelled
}
