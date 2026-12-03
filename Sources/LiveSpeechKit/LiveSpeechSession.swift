import AVFoundation
import Foundation
import Observation
import Speech

/// Headless, zero-dependency live on-device speech recognition session powered by
/// Apple's `SpeechAnalyzer` and `SpeechTranscriber` (iOS 26+ / macOS 26+).
///
/// Design highlights:
/// - Caches locale resolution, asset installation status, audio formats, and a standby prewarmed
///   `SpeechAnalyzer` pipeline (`prewarm(_:)`) so repeated turns start in milliseconds.
/// - Starts audio capture immediately and transitions to `.recording` without blocking on
///   `analyzer.start(...)`, buffering opening PCM frames in an unbounded `AsyncStream`.
/// - Runs all `AVAudioSession` and `AVAudioEngine` lifecycle work on a dedicated serial queue
///   with optional short-lived `AVAudioSession` warm keep-alive (while immediately stopping
///   `AVAudioEngine` so the system mic indicator turns off right away).
/// - Deterministically finalizes and drains all pending transcription results on stop.
@Observable
@MainActor
public final class LiveSpeechSession {
    private struct FormatCacheKey: Hashable {
        let localeIdentifier: String
        let sampleRate: Double
        let channelCount: UInt32
        let commonFormatRaw: UInt
        let isInterleaved: Bool

        init(locale: Locale, inputFormat: AVAudioFormat) {
            self.localeIdentifier = locale.identifier
            self.sampleRate = inputFormat.sampleRate
            self.channelCount = inputFormat.channelCount
            self.commonFormatRaw = inputFormat.commonFormat.rawValue
            self.isInterleaved = inputFormat.isInterleaved
        }
    }

    private struct PrewarmedPipeline {
        let locale: Locale
        let contextualStrings: [String]
        let modelRetention: LiveSpeechConfiguration.ModelRetention
        let transcriber: SpeechTranscriber
        let analyzer: SpeechAnalyzer

        func matches(
            locale: Locale,
            contextualStrings: [String],
            modelRetention: LiveSpeechConfiguration.ModelRetention
        ) -> Bool {
            self.locale.identifier == locale.identifier
                && self.contextualStrings == contextualStrings
                && self.modelRetention == modelRetention
        }
    }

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
    private var activeConfiguration: LiveSpeechConfiguration?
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

    // Low-latency warm caches
    private var cachedLocales: [String: Locale] = [:]
    private var installedLocaleIDs: Set<String> = []
    private var cachedTargetFormats: [FormatCacheKey: AVAudioFormat] = [:]
    private var prewarmedPipeline: PrewarmedPipeline?
    private var prewarmTask: Task<Void, Never>?
    private var lastAutoPrewarmConfiguration: LiveSpeechConfiguration?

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

    // MARK: - Prewarming & Cooldown

    /// Silently prewarms locale resolution, asset status, and a standby `SpeechAnalyzer` with
    /// contextual vocabulary in the background. Never accesses the microphone or `AVAudioSession`
    /// and never triggers a permission prompt or microphone indicator.
    public func prewarm(_ configuration: LiveSpeechConfiguration = .init()) {
        guard SpeechTranscriber.isAvailable else { return }
        lastAutoPrewarmConfiguration = configuration

        if let existing = prewarmedPipeline,
           let cachedLocale = cachedLocales[configuration.locale.identifier],
           existing.matches(
               locale: cachedLocale,
               contextualStrings: configuration.contextualStrings,
               modelRetention: configuration.modelRetention
           ) {
            return
        }

        prewarmTask?.cancel()
        prewarmTask = Task { [weak self] in
            await self?.runPrewarm(configuration: configuration)
        }
    }

    /// Releases any standby prewarmed pipeline and immediately deactivates any warm kept-alive
    /// `AVAudioSession` when idle (e.g., when leaving a voice screen or entering background).
    public func cooldown() {
        prewarmTask?.cancel()
        prewarmTask = nil
        if let stale = prewarmedPipeline {
            prewarmedPipeline = nil
            Task {
                await stale.analyzer.cancelAndFinishNow()
            }
        }
        AudioCaptureEngine.deactivateAudioSessionIfIdle()
    }

    // MARK: - Lifecycle

    /// Begins a live dictation session immediately, transitioning `phase` to `.preparing`.
    public func start(_ configuration: LiveSpeechConfiguration = .init()) {
        guard !isBusy else { return }

        let id = UUID()
        runID = id
        activeConfiguration = configuration
        lastAutoPrewarmConfiguration = configuration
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

        let keepAliveSeconds = activeConfiguration?.audioSessionWarmKeepAlive.map(Self.seconds(from:))
        capture?.stop(keepAliveSeconds: keepAliveSeconds)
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
            let nextConfig = lastAutoPrewarmConfiguration
            cleanup(cancelAnalyzer: false, keepAliveSeconds: keepAliveSeconds)
            if let nextConfig {
                prewarm(nextConfig)
            }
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
        let keepAliveSeconds = activeConfiguration?.audioSessionWarmKeepAlive.map(Self.seconds(from:))
        accumulator.reset()
        transcript = ""
        cleanup(cancelAnalyzer: true, keepAliveSeconds: keepAliveSeconds)
    }

    // MARK: - Internal Pipeline

    private func runPrewarm(configuration: LiveSpeechConfiguration) async {
        guard !Task.isCancelled else { return }

        guard let locale = await resolveLocale(for: configuration.locale) else { return }
        guard !Task.isCancelled else { return }

        let transcriber = Self.makeTranscriber(locale: locale)

        if !installedLocaleIDs.contains(locale.identifier) {
            let status = await AssetInventory.status(forModules: [transcriber])
            guard !Task.isCancelled else { return }
            guard status == .installed else { return }
            installedLocaleIDs.insert(locale.identifier)
        }

        let analyzer = SpeechAnalyzer(
            modules: [transcriber],
            options: SpeechAnalyzer.Options(
                priority: .userInitiated,
                modelRetention: configuration.modelRetention.analyzerRetention
            )
        )

        if !configuration.contextualStrings.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = configuration.contextualStrings
            try? await analyzer.setContext(context)
        }

        guard !Task.isCancelled else {
            await analyzer.cancelAndFinishNow()
            return
        }

        if let old = prewarmedPipeline {
            prewarmedPipeline = nil
            Task {
                await old.analyzer.cancelAndFinishNow()
            }
        }

        prewarmedPipeline = PrewarmedPipeline(
            locale: locale,
            contextualStrings: configuration.contextualStrings,
            modelRetention: configuration.modelRetention,
            transcriber: transcriber,
            analyzer: analyzer
        )
    }

    private func resolveLocale(for requested: Locale) async -> Locale? {
        if let cached = cachedLocales[requested.identifier] {
            return cached
        }
        guard let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: requested) else {
            return nil
        }
        cachedLocales[requested.identifier] = resolved
        return resolved
    }

    private func consumePrewarmedPipeline(
        locale: Locale,
        configuration: LiveSpeechConfiguration
    ) -> PrewarmedPipeline? {
        guard let standby = prewarmedPipeline,
              standby.matches(
                  locale: locale,
                  contextualStrings: configuration.contextualStrings,
                  modelRetention: configuration.modelRetention
              ) else {
            return nil
        }
        prewarmedPipeline = nil
        return standby
    }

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

        let keepAliveSeconds = configuration.audioSessionWarmKeepAlive.map(Self.seconds(from:))

        // Begin activating AVAudioSession + AVAudioEngine immediately in parallel with Speech setup.
        let capture = AudioCaptureEngine(category: configuration.audioSessionCategory)
        self.capture = capture
        async let inputFormatTask: AVAudioFormat = capture.prepareInputFormat()

        guard let locale = await resolveLocale(for: configuration.locale) else {
            capture.stop(keepAliveSeconds: nil)
            fail(.unsupportedLocale(configuration.locale), id: id)
            return
        }
        guard runID == id else {
            capture.stop(keepAliveSeconds: keepAliveSeconds)
            return
        }
        resolvedLocale = locale

        let transcriber: SpeechTranscriber
        let analyzer: SpeechAnalyzer

        if let standby = consumePrewarmedPipeline(locale: locale, configuration: configuration) {
            transcriber = standby.transcriber
            analyzer = standby.analyzer
            self.analyzer = analyzer
        } else {
            let freshTranscriber = Self.makeTranscriber(locale: locale)

            if !installedLocaleIDs.contains(locale.identifier) {
                let assetStatus = await AssetInventory.status(forModules: [freshTranscriber])
                guard runID == id else {
                    capture.stop(keepAliveSeconds: keepAliveSeconds)
                    return
                }

                switch assetStatus {
                case .unsupported:
                    capture.stop(keepAliveSeconds: nil)
                    fail(.unsupportedLocale(locale), id: id)
                    return
                case .supported, .downloading:
                    phase = .downloading
                    do {
                        if let installRequest = try await AssetInventory.assetInstallationRequest(
                            supporting: [freshTranscriber]
                        ) {
                            try await installRequest.downloadAndInstall()
                        }
                        installedLocaleIDs.insert(locale.identifier)
                    } catch {
                        capture.stop(keepAliveSeconds: nil)
                        fail(.modelDownloadFailed(error.localizedDescription), id: id)
                        return
                    }
                case .installed:
                    installedLocaleIDs.insert(locale.identifier)
                @unknown default:
                    break
                }
                guard runID == id else {
                    capture.stop(keepAliveSeconds: keepAliveSeconds)
                    return
                }
            }

            let freshAnalyzer = SpeechAnalyzer(
                modules: [freshTranscriber],
                options: SpeechAnalyzer.Options(
                    priority: .userInitiated,
                    modelRetention: configuration.modelRetention.analyzerRetention
                )
            )
            self.analyzer = freshAnalyzer

            if !configuration.contextualStrings.isEmpty {
                let context = AnalysisContext()
                context.contextualStrings[.general] = configuration.contextualStrings
                do {
                    try await freshAnalyzer.setContext(context)
                } catch {
                    // Contextual vocabulary is an optional accuracy hint; continue if unsupported for this locale.
                }
                guard runID == id else {
                    capture.stop(keepAliveSeconds: keepAliveSeconds)
                    await freshAnalyzer.cancelAndFinishNow()
                    return
                }
            }

            transcriber = freshTranscriber
            analyzer = freshAnalyzer
        }

        do {
            let inputFormat = try await inputFormatTask
            guard runID == id else {
                capture.stop(keepAliveSeconds: keepAliveSeconds)
                await analyzer.cancelAndFinishNow()
                return
            }

            let formatKey = FormatCacheKey(locale: locale, inputFormat: inputFormat)
            let targetFormat: AVAudioFormat
            if let cached = cachedTargetFormats[formatKey] {
                targetFormat = cached
            } else {
                let negotiated = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: [transcriber],
                    considering: inputFormat
                ) ?? inputFormat
                cachedTargetFormats[formatKey] = negotiated
                targetFormat = negotiated
            }
            guard runID == id else {
                capture.stop(keepAliveSeconds: keepAliveSeconds)
                await analyzer.cancelAndFinishNow()
                return
            }

            let (inputStream, meterBox) = try await capture.startStreaming(targetFormat: targetFormat)
            guard runID == id else {
                capture.stop(keepAliveSeconds: keepAliveSeconds)
                await analyzer.cancelAndFinishNow()
                return
            }

            // Transition to `.recording` immediately once the microphone tap is live!
            // `inputStream` is unbounded and buffers opening PCM frames while `analyzer.start(...)`
            // attaches asynchronously; `finish()` awaits `analyzerStartTask` before finalizing.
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
                cleanup(cancelAnalyzer: true, keepAliveSeconds: keepAliveSeconds)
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
        cleanup(cancelAnalyzer: true, keepAliveSeconds: nil)
        onError?(speechError)
    }

    private func cleanup(cancelAnalyzer: Bool, keepAliveSeconds: TimeInterval?) {
        runID = nil
        activeConfiguration = nil
        capture?.stop(keepAliveSeconds: keepAliveSeconds)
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

    private static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: []
        )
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
