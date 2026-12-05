import Foundation
import os
import Speech

/// Curated set of major languages for Apple's on-device `SpeechTranscriber`, with native endonym titles
/// and automatic preference resolution.
///
/// Not every case is transcribable on every device/OS: always filter with `supportedOnDevice()` for pickers
/// and resolve with `resolvedSupportedPreference(...)` before starting a session. Cases that are currently
/// unsupported light up automatically once the system adds them to `SpeechTranscriber.supportedLocales`.
public enum LiveSpeechLanguage: String, CaseIterable, Identifiable, Sendable, Hashable {
    public static let defaultPreferenceKey = "liveSpeechLanguage"

    /// Mandarin, Simplified Chinese output.
    case chinese = "zh"
    /// Mandarin, Traditional Chinese output (`zh-TW`). Deliberately not `zh-HK`, which is a Cantonese model.
    case chineseTraditional = "zh-Hant"
    case english = "en"
    case french = "fr"
    case german = "de"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case portuguese = "pt"
    case russian = "ru"
    case spanish = "es"
    case dutch = "nl"
    case swedish = "sv"
    case arabic = "ar"

    public var id: String { rawValue }

    /// Default locale for this language when no regional variant from the user's settings applies.
    public var locale: Locale {
        switch self {
        case .chinese: Locale(identifier: "zh-Hans-CN")
        case .chineseTraditional: Locale(identifier: "zh-Hant-TW")
        case .english: Locale(identifier: "en-US")
        case .french: Locale(identifier: "fr-FR")
        case .german: Locale(identifier: "de-DE")
        case .italian: Locale(identifier: "it-IT")
        case .japanese: Locale(identifier: "ja-JP")
        case .korean: Locale(identifier: "ko-KR")
        case .portuguese: Locale(identifier: "pt-BR")
        case .russian: Locale(identifier: "ru-RU")
        case .spanish: Locale(identifier: "es-ES")
        case .dutch: Locale(identifier: "nl-NL")
        case .swedish: Locale(identifier: "sv-SE")
        case .arabic: Locale(identifier: "ar-SA")
        }
    }

    /// Native endonym for language pickers (requires no localization).
    public var nativeTitle: String {
        switch self {
        case .chinese: "简体中文"
        case .chineseTraditional: "繁體中文"
        case .english: "English"
        case .french: "Français"
        case .german: "Deutsch"
        case .italian: "Italiano"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .portuguese: "Português"
        case .russian: "Русский"
        case .spanish: "Español"
        case .dutch: "Nederlands"
        case .swedish: "Svenska"
        case .arabic: "العربية"
        }
    }

    /// Maps a BCP-47 identifier (e.g. an entry of `Locale.preferredLanguages`) to a language case.
    /// Chinese is split by script using likely-subtags, so `zh-TW`/`zh-HK`/`zh-Hant-*` map to
    /// `.chineseTraditional` and `zh`/`zh-CN`/`zh-SG`/`zh-Hans-*` map to `.chinese`.
    public static func match(languageIdentifier identifier: String) -> LiveSpeechLanguage? {
        let language = Locale.Language(identifier: identifier)
        guard let code = language.languageCode?.identifier else { return nil }
        if code == "zh" {
            let script = language.script ?? Locale.Language(identifier: language.maximalIdentifier).script
            return script?.identifier == "Hant" ? .chineseTraditional : .chinese
        }
        return Self(rawValue: code)
    }

    /// Queries the subset of `LiveSpeechLanguage.allCases` supported on this device in parallel.
    public static func supportedOnDevice() async -> [LiveSpeechLanguage] {
        await withTaskGroup(of: (Int, LiveSpeechLanguage?).self) { group in
            for (index, language) in Self.allCases.enumerated() {
                group.addTask {
                    let supported = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) != nil
                    LiveSpeechLanguage.recordSupport(supported, for: language)
                    return (index, supported ? language : nil)
                }
            }
            var indexed: [(Int, LiveSpeechLanguage)] = []
            for await (index, language) in group {
                if let language {
                    indexed.append((index, language))
                }
            }
            return indexed.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    // MARK: - Device-aware resolution (recommended)

    /// Resolves the language **and concrete locale** to transcribe with, skipping anything this device cannot
    /// transcribe. Order: manual choice → preferred languages (app override first) → region → English.
    ///
    /// Unlike `resolvedPreference(...)`, the result is guaranteed to pass
    /// `SpeechTranscriber.supportedLocale(equivalentTo:)` whenever `isSupported` is `true`, and it keeps
    /// regional variants such as `pt-PT`, `es-MX` or `en-GB` when the user's settings ask for them.
    public static func resolvedSupportedPreference(
        preferenceKey: String = defaultPreferenceKey,
        appLanguageCode: String? = nil,
        defaults: UserDefaults = .standard
    ) async -> LiveSpeechResolution {
        let inputs = preferenceInputs(preferenceKey: preferenceKey, appLanguageCode: appLanguageCode, defaults: defaults)
        return await resolveSupported(
            manual: inputs.manual,
            preferredLanguages: inputs.preferred,
            regionCode: inputs.region,
            recordsSupport: true
        )
    }

    /// Pure device-aware resolver. `supportedLocale` is injectable for tests and defaults to
    /// `SpeechTranscriber.supportedLocale(equivalentTo:)`.
    public static func resolveSupported(
        manual: String?,
        preferredLanguages: [String],
        regionCode: String?,
        supportedLocale: @escaping @Sendable (Locale) async -> Locale? = { await SpeechTranscriber.supportedLocale(equivalentTo: $0) }
    ) async -> LiveSpeechResolution {
        await resolveSupported(
            manual: manual,
            preferredLanguages: preferredLanguages,
            regionCode: regionCode,
            supportedLocale: supportedLocale,
            recordsSupport: false
        )
    }

    static func resolveSupported(
        manual: String?,
        preferredLanguages: [String],
        regionCode: String?,
        supportedLocale: @escaping @Sendable (Locale) async -> Locale? = { await SpeechTranscriber.supportedLocale(equivalentTo: $0) },
        recordsSupport: Bool
    ) async -> LiveSpeechResolution {
        var cache: [String: Locale?] = [:]
        func firstSupported(_ language: LiveSpeechLanguage) async -> Locale? {
            for candidate in language.candidateLocales(preferredLanguages: preferredLanguages, regionCode: regionCode) {
                let key = candidate.identifier
                let resolved: Locale?
                if let cached = cache[key] {
                    resolved = cached
                } else {
                    resolved = await supportedLocale(candidate)
                    cache[key] = resolved
                }
                // Guard against cross-language "equivalents" (e.g. `yue` → `zh_HK`).
                if let resolved,
                   resolved.language.languageCode == language.locale.language.languageCode {
                    return resolved
                }
            }
            return nil
        }

        func firstSupportedRecording(_ language: LiveSpeechLanguage) async -> Locale? {
            let locale = await firstSupported(language)
            if recordsSupport { recordSupport(locale != nil, for: language) }
            return locale
        }

        let top = preferredLanguages.first
        let topLanguage = top.flatMap { match(languageIdentifier: $0) }
        func unavailableTop(resolvedTo language: LiveSpeechLanguage) -> String? {
            guard let top, topLanguage != language else { return nil }
            return top
        }

        var unavailableManual: LiveSpeechLanguage?
        if let manual, let chosen = Self(rawValue: manual) {
            if let locale = await firstSupportedRecording(chosen) {
                return LiveSpeechResolution(language: chosen, locale: locale, source: .manual, isSupported: true)
            }
            unavailableManual = chosen
        }

        for identifier in preferredLanguages {
            guard let language = match(languageIdentifier: identifier) else { continue }
            if let locale = await firstSupportedRecording(language) {
                return LiveSpeechResolution(
                    language: language,
                    locale: locale,
                    source: .preferredLanguage,
                    isSupported: true,
                    unavailableManualLanguage: unavailableManual,
                    unavailablePreferredLanguage: unavailableTop(resolvedTo: language)
                )
            }
        }

        if let language = regionalDefault(for: regionCode), let locale = await firstSupportedRecording(language) {
            return LiveSpeechResolution(
                language: language,
                locale: locale,
                source: .region,
                isSupported: true,
                unavailableManualLanguage: unavailableManual,
                unavailablePreferredLanguage: unavailableTop(resolvedTo: language)
            )
        }

        let englishLocale = await firstSupportedRecording(.english)
        return LiveSpeechResolution(
            language: .english,
            locale: englishLocale ?? LiveSpeechLanguage.english.locale,
            source: .fallback,
            isSupported: englishLocale != nil,
            unavailableManualLanguage: unavailableManual,
            unavailablePreferredLanguage: unavailableTop(resolvedTo: .english)
        )
    }

    /// Candidate locales to probe for this language, most specific first.
    /// Regional variants come from the user's matching preferred language (or the device region);
    /// Chinese always uses its explicit default because `zh-HK` maps to a Cantonese model.
    func candidateLocales(preferredLanguages: [String], regionCode: String?) -> [Locale] {
        switch self {
        case .chinese, .chineseTraditional:
            return [locale]
        default:
            break
        }
        var candidates: [Locale] = []
        let region = regionCode?.uppercased()
        if let identifier = preferredLanguages.first(where: { Self.match(languageIdentifier: $0) == self }) {
            if Locale.Language(identifier: identifier).region == nil, let region {
                candidates.append(Locale(identifier: "\(identifier)-\(region)"))
            } else {
                candidates.append(Locale(identifier: identifier))
            }
        } else if let region {
            candidates.append(Locale(identifier: "\(rawValue)-\(region)"))
        }
        candidates.append(locale)
        return candidates
    }

    // MARK: - Language-only resolution (no device check)

    /// Resolves the preferred language from `UserDefaults`, an optional app-level language override,
    /// `Locale.preferredLanguages`, and the current region.
    ///
    /// - Important: Cannot query the device synchronously. Automatic matches skip languages that an earlier
    ///   `supportedOnDevice()` / `resolvedSupportedPreference(...)` call in this process found unsupported;
    ///   before any such call, every case is assumed supported. Always uses the case's default locale.
    ///   Prefer `resolvedSupportedPreference(...)` before starting a session.
    public static func resolvedPreference(
        preferenceKey: String = defaultPreferenceKey,
        appLanguageCode: String? = nil,
        defaults: UserDefaults = .standard
    ) -> LiveSpeechLanguage {
        let inputs = preferenceInputs(preferenceKey: preferenceKey, appLanguageCode: appLanguageCode, defaults: defaults)
        let known = knownSupport.withLock { $0 }
        return resolve(
            manual: inputs.manual,
            preferredLanguages: inputs.preferred,
            regionCode: inputs.region,
            isSupported: { known[$0] ?? true }
        )
    }

    /// Pure, deterministic language resolver (no device query). The manual choice is honored as-is;
    /// automatic matches for which `isSupported` returns `false` are skipped.
    public static func resolve(
        manual: String?,
        preferredLanguages: [String],
        regionCode: String?,
        isSupported: (LiveSpeechLanguage) -> Bool = { _ in true }
    ) -> LiveSpeechLanguage {
        if let manual, let chosen = Self(rawValue: manual) {
            return chosen
        }
        for identifier in preferredLanguages {
            if let language = match(languageIdentifier: identifier), isSupported(language) {
                return language
            }
        }
        if let language = regionalDefault(for: regionCode), isSupported(language) {
            return language
        }
        return .english
    }

    /// Device support learned from earlier async queries in this process (`nil` entry = never queried).
    private static let knownSupport = OSAllocatedUnfairLock<[LiveSpeechLanguage: Bool]>(initialState: [:])

    static func recordSupport(_ supported: Bool, for language: LiveSpeechLanguage) {
        knownSupport.withLock { $0[language] = supported }
    }

    static func regionalDefault(for regionCode: String?) -> LiveSpeechLanguage? {
        switch regionCode?.uppercased() {
        case "CN", "SG": return .chinese
        case "TW", "HK", "MO": return .chineseTraditional
        case "JP": return .japanese
        case "KR": return .korean
        case "FR", "MC": return .french
        case "DE", "AT", "LI": return .german
        case "IT", "SM", "VA": return .italian
        case "PT", "BR", "AO", "MZ": return .portuguese
        case "RU": return .russian
        case "NL", "SR": return .dutch
        case "SE": return .swedish
        case "ES", "MX", "AR", "CL", "CO", "PE", "VE", "EC", "BO", "PY", "UY", "CR", "PA", "GT", "HN", "SV", "NI", "CU", "DO": return .spanish
        case "SA", "AE", "EG", "JO", "IQ", "KW", "QA", "BH", "OM", "YE", "SY", "LB", "MA", "DZ", "TN", "LY", "SD": return .arabic
        default: return nil
        }
    }

    private static func preferenceInputs(
        preferenceKey: String,
        appLanguageCode: String?,
        defaults: UserDefaults
    ) -> (manual: String?, preferred: [String], region: String?) {
        let manual = defaults.string(forKey: preferenceKey)
        let preferred: [String]
        if let appLanguageCode, !appLanguageCode.isEmpty {
            preferred = [appLanguageCode] + Locale.preferredLanguages
        } else {
            preferred = Locale.preferredLanguages
        }
        return ((manual?.isEmpty == false) ? manual : nil, preferred, Locale.current.region?.identifier)
    }
}

/// Outcome of `LiveSpeechLanguage.resolvedSupportedPreference(...)`.
public struct LiveSpeechResolution: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        /// The user's explicit choice.
        case manual
        /// Matched an entry of the preferred languages list.
        case preferredLanguage
        /// Inferred from the device region.
        case region
        /// Nothing matched; English.
        case fallback
    }

    public let language: LiveSpeechLanguage
    /// Locale to pass to `LiveSpeechConfiguration(locale:)`. When `isSupported` is `true`, this is exactly the
    /// locale returned by `SpeechTranscriber.supportedLocale(equivalentTo:)` (e.g. `zh_TW`, `pt_PT`).
    public let locale: Locale
    public let source: Source
    /// `false` only when not even English can be transcribed (e.g. `SpeechTranscriber` unavailable).
    public let isSupported: Bool
    /// The manual choice that was skipped because this device cannot transcribe it.
    public let unavailableManualLanguage: LiveSpeechLanguage?
    /// The user's top preferred language identifier (e.g. `"nl-NL"`) when transcription had to use another
    /// language. Use it to tell the user why speech is recognized in `language` instead.
    public let unavailablePreferredLanguage: String?

    public init(
        language: LiveSpeechLanguage,
        locale: Locale,
        source: Source,
        isSupported: Bool,
        unavailableManualLanguage: LiveSpeechLanguage? = nil,
        unavailablePreferredLanguage: String? = nil
    ) {
        self.language = language
        self.locale = locale
        self.source = source
        self.isSupported = isSupported
        self.unavailableManualLanguage = unavailableManualLanguage
        self.unavailablePreferredLanguage = unavailablePreferredLanguage
    }

    /// `true` when the result differs from what the user's settings asked for.
    public var isFallback: Bool {
        unavailableManualLanguage != nil || unavailablePreferredLanguage != nil
    }
}
