import Foundation

/// Curated set of major languages supported by Apple's on-device `SpeechTranscriber`,
/// with native endonym titles and automatic preference resolution.
public enum LiveSpeechLanguage: String, CaseIterable, Identifiable, Sendable, Hashable {
    public static let defaultPreferenceKey = "liveSpeechLanguage"

    case chinese = "zh"
    case english = "en"
    case french = "fr"
    case german = "de"
    case italian = "it"
    case japanese = "ja"
    case korean = "ko"
    case portuguese = "pt"
    case russian = "ru"
    case spanish = "es"
    case arabic = "ar"

    public var id: String { rawValue }

    public var locale: Locale {
        switch self {
        case .chinese: Locale(identifier: "zh-Hans-CN")
        case .english: Locale(identifier: "en-US")
        case .french: Locale(identifier: "fr-FR")
        case .german: Locale(identifier: "de-DE")
        case .italian: Locale(identifier: "it-IT")
        case .japanese: Locale(identifier: "ja-JP")
        case .korean: Locale(identifier: "ko-KR")
        case .portuguese: Locale(identifier: "pt-BR")
        case .russian: Locale(identifier: "ru-RU")
        case .spanish: Locale(identifier: "es-ES")
        case .arabic: Locale(identifier: "ar-SA")
        }
    }

    /// Native endonym for language pickers (requires no localization).
    public var nativeTitle: String {
        switch self {
        case .chinese: "中文"
        case .english: "English"
        case .french: "Français"
        case .german: "Deutsch"
        case .italian: "Italiano"
        case .japanese: "日本語"
        case .korean: "한국어"
        case .portuguese: "Português"
        case .russian: "Русский"
        case .spanish: "Español"
        case .arabic: "العربية"
        }
    }

    /// Queries the subset of `LiveSpeechLanguage.allCases` supported on this device in parallel.
    public static func supportedOnDevice() async -> [LiveSpeechLanguage] {
        await withTaskGroup(of: (Int, LiveSpeechLanguage?).self) { group in
            for (index, language) in Self.allCases.enumerated() {
                group.addTask {
                    let supported = await LiveSpeechSession.supportedLocale(equivalentTo: language.locale) != nil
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

    /// Resolves the active speech language from `UserDefaults`, an optional app-level language override,
    /// `Locale.preferredLanguages`, and the current region.
    public static func resolvedPreference(
        preferenceKey: String = defaultPreferenceKey,
        appLanguageCode: String? = nil,
        defaults: UserDefaults = .standard
    ) -> LiveSpeechLanguage {
        let manual = defaults.string(forKey: preferenceKey)
        let preferred: [String]
        if let appLanguageCode, !appLanguageCode.isEmpty {
            preferred = [appLanguageCode] + Locale.preferredLanguages
        } else {
            preferred = Locale.preferredLanguages
        }
        return resolve(
            manual: (manual?.isEmpty == false) ? manual : nil,
            preferredLanguages: preferred,
            regionCode: Locale.current.region?.identifier
        )
    }

    /// Pure, deterministic language resolver.
    public static func resolve(
        manual: String?,
        preferredLanguages: [String],
        regionCode: String?
    ) -> LiveSpeechLanguage {
        if let manual, let chosen = Self(rawValue: manual) {
            return chosen
        }
        for identifier in preferredLanguages {
            if let code = Locale(identifier: identifier).language.languageCode?.identifier,
               let supported = Self(rawValue: code) {
                return supported
            }
        }
        switch regionCode?.uppercased() {
        case "CN", "TW", "HK": return .chinese
        case "JP": return .japanese
        case "KR": return .korean
        case "FR", "MC": return .french
        case "DE", "AT", "LI": return .german
        case "IT", "SM", "VA": return .italian
        case "PT", "BR": return .portuguese
        case "RU": return .russian
        case "ES", "MX", "AR", "CL", "CO", "PE", "VE", "EC", "BO", "PY", "UY", "CR", "PA", "GT", "HN", "SV", "NI", "CU", "DO": return .spanish
        case "SA", "AE", "EG", "JO", "IQ", "KW", "QA", "BH", "OM", "YE", "SY", "LB", "MA", "DZ", "TN", "LY", "SD": return .arabic
        default: return .english
        }
    }
}
