import Foundation
import Observation
import Speech

/// Installation state of the on-device speech model for a locale.
public enum LiveSpeechModelStatus: Sendable, Equatable {
    /// The device cannot transcribe this locale at all.
    case unsupported
    /// Supported, but the model must be downloaded before first use.
    case notInstalled
    /// A download is currently in progress (started by this process or by the system).
    case downloading
    /// Ready to transcribe without any network access.
    case installed
}

/// Process-wide coordinator for on-device speech model downloads.
///
/// Downloads are deduplicated per locale and are intentionally **not** tied to any `LiveSpeechSession`:
/// cancelling a session (for example when the user releases a hold-to-talk button while the model is still
/// downloading) leaves the download running, and the next session for the same locale simply joins it.
/// Observe `progress` to render download progress in the UI.
@MainActor
@Observable
public final class LiveSpeechModelInstaller {
    public static let shared = LiveSpeechModelInstaller()

    /// Fraction completed (`0...1`) of in-flight downloads, keyed by the supported locale identifier
    /// (as returned by `SpeechTranscriber.supportedLocale(equivalentTo:)`).
    public private(set) var progress: [String: Double] = [:]

    /// When `true` (default) and the app has already reserved `AssetInventory.maximumReservedLocales` locales,
    /// one previously reserved locale is released before installing a new one instead of failing.
    @ObservationIgnored public var releasesReservationsWhenFull = true

    @ObservationIgnored private var tasks: [String: Task<Void, Error>] = [:]

    public init() {}

    /// Current model status for `locale` (resolved through `SpeechTranscriber.supportedLocale(equivalentTo:)`).
    public nonisolated static func status(for locale: Locale) async -> LiveSpeechModelStatus {
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            return .unsupported
        }
        let transcriber = LiveSpeechSession.makeTranscriber(locale: resolved)
        switch await AssetInventory.status(forModules: [transcriber]) {
        case .unsupported: return .unsupported
        case .supported: return .notInstalled
        case .downloading: return .downloading
        case .installed: return .installed
        @unknown default: return .notInstalled
        }
    }

    /// Whether this process is currently downloading the model for `locale`.
    public func isDownloading(_ locale: Locale) -> Bool {
        tasks[locale.identifier] != nil
    }

    /// Download progress (`0...1`) for `locale`, or `nil` when no download is in flight in this process.
    public func progress(for locale: Locale) -> Double? {
        progress[locale.identifier]
    }

    /// Ensures the model for `locale` is installed, downloading it if needed, and returns once it is ready.
    ///
    /// Concurrent calls for the same locale share a single download. Cancelling the calling task does not
    /// cancel the download. Throws `LiveSpeechError.unsupportedLocale` or `.modelDownloadFailed`.
    public func install(_ locale: Locale) async throws {
        guard SpeechTranscriber.isAvailable,
              let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
            throw LiveSpeechError.unsupportedLocale(locale)
        }
        let key = resolved.identifier
        if let existing = tasks[key] {
            try await existing.value
            return
        }
        let task = Task<Void, Error> { [weak self] in
            defer {
                self?.tasks[key] = nil
                self?.progress[key] = nil
            }
            try await self?.performInstall(resolved, key: key)
        }
        tasks[key] = task
        try await task.value
    }

    /// Starts installing `locale` in the background without waiting (e.g. right after the user picks a language).
    public func prefetch(_ locale: Locale) {
        Task { try? await install(locale) }
    }

    private func performInstall(_ locale: Locale, key: String) async throws {
        let transcriber = LiveSpeechSession.makeTranscriber(locale: locale)
        var status = await AssetInventory.status(forModules: [transcriber])
        switch status {
        case .installed:
            return
        case .unsupported:
            throw LiveSpeechError.unsupportedLocale(locale)
        default:
            break
        }

        if releasesReservationsWhenFull {
            await Self.makeReservationRoom(for: locale)
        }

        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                progress[key] = request.progress.fractionCompleted
                let poller = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        self?.progress[key] = request.progress.fractionCompleted
                    }
                }
                defer { poller.cancel() }
                try await request.downloadAndInstall()
            }
        } catch {
            throw LiveSpeechError.modelDownloadFailed(error.localizedDescription)
        }

        // `assetInstallationRequest` may return `nil` while another request (e.g. a previous, abandoned one
        // or the system) is still downloading, so verify the final state instead of assuming success.
        status = await AssetInventory.status(forModules: [transcriber])
        let deadline = ContinuousClock.now + .seconds(600)
        while status == .downloading, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(500))
            status = await AssetInventory.status(forModules: [transcriber])
        }
        guard status == .installed else {
            throw LiveSpeechError.modelDownloadFailed("Speech model is not installed (status: \(status)).")
        }
    }

    /// Frees one reservation slot when the app is at `AssetInventory.maximumReservedLocales`, so switching
    /// languages repeatedly does not make further downloads fail.
    private static func makeReservationRoom(for locale: Locale) async {
        let reserved = await AssetInventory.reservedLocales
        let limit = AssetInventory.maximumReservedLocales
        guard reserved.count >= limit,
              !reserved.contains(where: { $0.identifier == locale.identifier }),
              let victim = reserved.first(where: { $0.identifier != locale.identifier }) else {
            return
        }
        _ = await AssetInventory.release(reservedLocale: victim)
    }
}
