import AVFoundation
import Foundation
import Observation
import Speech

/// Headless, zero-dependency live on-device speech recognition session powered by
/// Apple's `SpeechAnalyzer` and `SpeechTranscriber` (iOS 26+ / macOS 26+).
///
/// Design highlights:
/// - Starts audio capture immediately without blocking on `prepareToAnalyze`, buffering
///   opening PCM frames in an unbounded `AsyncStream` while the on-device model spins up.
/// - Runs all `AVAudioSession` and `AVAudioEngine` lifecycle work on a dedicated serial queue.
/// - Deterministically finalizes and drains all pending transcription results on stop.
@Observable
@MainActor
public final class LiveSpeechSession {
    public private(set) var phase: LiveSpeechPhase = .idle
    public private(set) var transcript: String = ""
    public private(set) var elapsedSeconds: TimeInterval = 0
    public private(set) var audioLevels: [Double]
    public private(set) var resolvedLocale: Locale?
    public var error: LiveSpeechError?

    public var isBusy: Bool { phase != .idle }

    /// Invoked if the session automatically finishes (due to `maxDuration` or an iOS audio interruption/route change).
    public var onAutoFinish: ((LiveSpeechResult) -> Void)?
    /// Invoked when `stop()` finishes draining results (not invoked when calling `await finish()` directly).
    public var onFinish: ((LiveSpeechResult) -> Void)?
    /// Invoked whenever a session fails with a typed `LiveSpeechError`.
    public var onError: ((LiveSpeechError) -> Void)?

    private var runID: UUID?
    private var accumulator = TranscriptAccumulator()
    private var capture: AudioCaptureEngine?
    private var analyzer: SpeechAnalyzer?
    private var startupTask: Task<Void, Never>?
    private var analyzerStartTask: Task<Bool, Never>?
    private var resultTask: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    private var interruptionTask: Task<Void, Never>?
    private var routeChangeTask: Task<Void, Never>?
    private var finishTask: Task<LiveSpeechResult, Never>?

    public init(audioLevelHistoryCount: Int = 24) {
        self.audioLevels = Array(
            repeating: AudioMeter.baselineLevel,
            count: max(0, audioLevelHistoryCount)
        )
    }

    // MARK: - Availability

    public static var isAvailable: Bool {
        SpeechTranscriber.isAvailable
    }

    public static func supportedLocales() async -> [Locale] {
        await SpeechTranscriber.supportedLocales
    }

    public static func installedLocales() async -> [Locale] {
        await SpeechTranscriber.installedLocales
    }

    public static func supportedLocale(equivalentTo locale: Locale) async -> Locale? {
        await SpeechTranscriber.supportedLocale(equivalentTo: locale)
    }

    /// Asks Apple's `SpeechAnalyzer` to load the installed on-device speech model for `locale`
    /// into process-lifetime memory using `prepareToAnalyze(in: nil)`. Never accesses the
    /// microphone, `AVAudioSession`, or triggers model downloads.
    public static func prewarmModel(for locale: Locale) async {
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return
        }
        let transcriber = makeTranscriber(locale: resolved)
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
            return
        }
        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(
                priority: .utility,
                modelRetention: .processLifetime
            )
        )
        try? await analyzer.prepareToAnalyze(in: nil)
        await analyzer.cancelAndFinishNow()
    }

    // MARK: - Lifecycle

    /// Begins a live dictation session immediately, transitioning `phase` to `.preparing`.
    public func start(_ configuration: LiveSpeechConfiguration = .init()) {
        guard !isBusy else { return }

        let id = UUID()
        runID = id
        accumulator.reset()
        transcript = ""
        elapsedSeconds = 0
        resolvedLocale = nil
        error = nil
        audioLevels = Array(
            repeating: AudioMeter.baselineLevel,
            count: configuration.audioLevelHistoryCount
        )
        phase = .preparing

        if configuration.stopsOnAudioInterruption {
            startAudioSessionObservers(id: id)
        }

        startupTask = Task {
            await runStartup(id: id, configuration: configuration)
        }
    }

    /// Stops recording and deterministically waits for `SpeechAnalyzer` to finalize and emit all buffered audio.
    public func finish() async -> LiveSpeechResult {
        if phase == .finishing, let activeFinish = finishTask {
            return await activeFinish.value
        }
        if phase == .preparing || phase == .downloading {
            cancel()
            return .cancelled
        }
        guard phase == .recording, let id = runID else {
            return .empty
        }

        phase = .finishing
        meterTask?.cancel()
        meterTask = nil
        capture?.stop()
        capture = nil

        let activeAnalyzer = analyzer
        let activeAnalyzerStartTask = analyzerStartTask
        let activeResultTask = resultTask

        let task = Task<LiveSpeechResult, Never> {
            do {
                let analyzerStarted = await (activeAnalyzerStartTask?.value ?? true)
                guard runID == id else { return .cancelled }

                if analyzerStarted, let activeAnalyzer {
                    try await activeAnalyzer.finalizeAndFinishThroughEndOfInput()
                }
                if let activeResultTask {
                    await activeResultTask.value
                }
            } catch {
                if runID == id {
                    let typed = LiveSpeechError.recognitionFailed(error.localizedDescription)
                    self.error = typed
                    onError?(typed)
                }
            }

            guard runID == id else { return .cancelled }

            let finalText = accumulator.trimmed
            transcript = finalText
            cleanup(cancelAnalyzer: false)
            return finalText.isEmpty ? .empty : .transcript(finalText)
        }

        finishTask = task
        return await task.value
    }

    /// Non-async convenience trigger for UI callbacks that observe `phase` and `transcript` (or `onFinish`).
    public func stop() {
        Task {
            let result = await finish()
            onFinish?(result)
        }
    }

    /// Immediately aborts the active session and clears the current transcript.
    public func cancel() {
        accumulator.reset()
        transcript = ""
        cleanup(cancelAnalyzer: true)
    }

    // MARK: - Internal Pipeline

    private func runStartup(id: UUID, configuration: LiveSpeechConfiguration) async {
        let permitted = await Self.requestMicrophonePermission()
        guard runID == id else { return }
        guard permitted else {
            fail(.microphonePermissionDenied, id: id)
            return
        }

        guard SpeechTranscriber.isAvailable else {
            fail(.speechUnavailable, id: id)
            return
        }

        // Start audio session & engine setup in parallel with Speech locale/model checks.
        var capture = AudioCaptureEngine(category: configuration.audioSessionCategory)
        self.capture = capture
        var inputFormatTask = Self.prepareInputFormatTask(for: capture)

        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: configuration.locale) else {
            capture.stop()
            fail(.unsupportedLocale(configuration.locale), id: id)
            return
        }
        guard runID == id else {
            capture.stop()
            return
        }
        resolvedLocale = locale

        let transcriber = Self.makeTranscriber(locale: locale)

        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        guard runID == id else {
            capture.stop()
            return
        }

        switch assetStatus {
        case .unsupported:
            capture.stop()
            fail(.unsupportedLocale(locale), id: id)
            return
        case .supported, .downloading:
            phase = .downloading
            // Release the audio session for the (potentially long) download so other apps' audio
            // is not ducked the whole time; a fresh capture engine is prepared once the model is ready.
            capture.stop()
            do {
                // Runs in the process-wide installer, so cancelling this session (e.g. a released
                // hold-to-talk button) does not abort the download; the next session joins it.
                try await LiveSpeechModelInstaller.shared.install(locale)
            } catch {
                guard runID == id else { return }
                let message = (error as? LiveSpeechError).flatMap { error -> String? in
                    if case .modelDownloadFailed(let message) = error { return message }
                    return nil
                } ?? error.localizedDescription
                fail(.modelDownloadFailed(message), id: id)
                return
            }
            guard runID == id else { return }
            let freshCapture = AudioCaptureEngine(category: configuration.audioSessionCategory)
            capture = freshCapture
            self.capture = freshCapture
            inputFormatTask = Self.prepareInputFormatTask(for: freshCapture)
        case .installed:
            break
        @unknown default:
            break
        }
        guard runID == id else {
            capture.stop()
            return
        }

        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(
                priority: .userInitiated,
                modelRetention: configuration.modelRetention.analyzerRetention
            )
        )
        self.analyzer = analyzer

        if !configuration.contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = configuration.contextualStrings
            do {
                try await analyzer.setContext(context)
            } catch {
                // Contextual vocabulary is an optional accuracy hint; continue if unsupported for this locale.
            }
            guard runID == id else {
                capture.stop()
                await analyzer.cancelAndFinishNow()
                return
            }
        }

        do {
            let inputFormat = try await inputFormatTask.value
            guard runID == id else {
                capture.stop()
                await analyzer.cancelAndFinishNow()
                return
            }

            let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber],
                considering: inputFormat
            ) ?? inputFormat
            guard runID == id else {
                capture.stop()
                await analyzer.cancelAndFinishNow()
                return
            }

            let (inputStream, meterBox) = try await capture.startStreaming(targetFormat: targetFormat)
            guard runID == id else {
                capture.stop()
                await analyzer.cancelAndFinishNow()
                return
            }

            // Microphone tap is live and buffering into `inputStream`: enter `.recording` immediately
            // while `analyzer.start(...)` attaches concurrently; `finish()` awaits `analyzerStartTask`.
            phase = .recording
            startMeterLoop(id: id, configuration: configuration, meterBox: meterBox)

            resultTask = Task {
                await consumeResults(from: transcriber, id: id)
            }

            analyzerStartTask = Task<Bool, Never> {
                do {
                    try await analyzer.start(inputSequence: inputStream)
                    return true
                } catch is CancellationError {
                    return false
                } catch {
                    if runID == id {
                        fail(.recognitionFailed(error.localizedDescription), id: id)
                    }
                    return false
                }
            }
        } catch let speechError as LiveSpeechError {
            fail(speechError, id: id)
        } catch is CancellationError {
            if runID == id {
                cleanup(cancelAnalyzer: true)
            }
        } catch {
            fail(.audioEngineUnavailable, id: id)
        }
    }

    private func consumeResults(from transcriber: SpeechTranscriber, id: UUID) async {
        do {
            for try await result in transcriber.results {
                guard runID == id else { return }
                let segment = String(result.text.characters)
                transcript = accumulator.append(segment: segment, isFinal: result.isFinal)
            }
        } catch {
            guard runID == id else { return }
            fail(.recognitionFailed(error.localizedDescription), id: id)
        }
    }

    private func startMeterLoop(
        id: UUID,
        configuration: LiveSpeechConfiguration,
        meterBox: AudioMeterBox
    ) {
        let startInstant = ContinuousClock.now
        let maxSeconds = configuration.maxDuration.map(Self.seconds(from:))

        meterTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: configuration.meterUpdateInterval)
                } catch {
                    return
                }
                guard runID == id, phase == .recording else { return }

                let elapsed = Self.seconds(from: ContinuousClock.now - startInstant)
                if let maxSeconds {
                    elapsedSeconds = min(maxSeconds, elapsed)
                } else {
                    elapsedSeconds = elapsed
                }

                if configuration.audioLevelHistoryCount > 0 {
                    var updated = audioLevels
                    if updated.count >= configuration.audioLevelHistoryCount, !updated.isEmpty {
                        updated.removeFirst()
                    }
                    updated.append(meterBox.read())
                    audioLevels = updated
                }

                if let maxSeconds, elapsed >= maxSeconds {
                    let result = await finish()
                    onAutoFinish?(result)
                    return
                }
            }
        }
    }

    private func startAudioSessionObservers(id: UUID) {
        #if os(iOS)
        interruptionTask = Task {
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.interruptionNotification
            ) {
                guard runID == id, isBusy else { return }
                guard let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: rawType) == .began else {
                    continue
                }
                let result = await finish()
                if result != .cancelled {
                    onAutoFinish?(result)
                }
                return
            }
        }

        routeChangeTask = Task {
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.routeChangeNotification
            ) {
                guard runID == id, isBusy else { return }
                guard let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      AVAudioSession.RouteChangeReason(rawValue: rawReason) == .oldDeviceUnavailable else {
                    continue
                }
                let result = await finish()
                if result != .cancelled {
                    onAutoFinish?(result)
                }
                return
            }
        }
        #endif
    }

    private func fail(_ speechError: LiveSpeechError, id: UUID) {
        guard runID == id else { return }
        error = speechError
        cleanup(cancelAnalyzer: true)
        onError?(speechError)
    }

    private func cleanup(cancelAnalyzer: Bool) {
        runID = nil
        capture?.stop()
        capture = nil
        startupTask?.cancel()
        startupTask = nil
        analyzerStartTask?.cancel()
        analyzerStartTask = nil
        resultTask?.cancel()
        resultTask = nil
        meterTask?.cancel()
        meterTask = nil
        interruptionTask?.cancel()
        interruptionTask = nil
        routeChangeTask?.cancel()
        routeChangeTask = nil
        finishTask = nil

        let activeAnalyzer = analyzer
        analyzer = nil
        if cancelAnalyzer, let activeAnalyzer {
            Task {
                await activeAnalyzer.cancelAndFinishNow()
            }
        }

        elapsedSeconds = 0
        if !audioLevels.isEmpty {
            audioLevels = Array(repeating: AudioMeter.baselineLevel, count: audioLevels.count)
        }
        phase = .idle
    }

    /// Single source of truth for transcriber options, so asset status checks, downloads, prewarming,
    /// and live sessions all refer to the exact same model assets.
    nonisolated static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )
    }

    private static func prepareInputFormatTask(for capture: AudioCaptureEngine) -> Task<AVAudioFormat, Error> {
        Task { try await capture.prepareInputFormat() }
    }

    private static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }

    private static func seconds(from duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
