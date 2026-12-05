import AVFoundation
import Foundation
import Testing
@testable import LiveSpeechKit

@Suite("LiveSpeechKit")
struct LiveSpeechKitTests {
    @Test("TranscriptAccumulator replaces volatile text and accumulates finalized segments")
    func transcriptAccumulatorMerging() {
        var acc = TranscriptAccumulator()
        #expect(acc.current == "")
        #expect(acc.trimmed == "")

        acc.append(segment: "你好", isFinal: false)
        #expect(acc.current == "你好")

        acc.append(segment: "你好世界", isFinal: false)
        #expect(acc.current == "你好世界")

        acc.append(segment: "你好世界，", isFinal: true)
        #expect(acc.finalized == "你好世界，")
        #expect(acc.volatile == "")
        #expect(acc.current == "你好世界，")

        acc.append(segment: "测试", isFinal: false)
        #expect(acc.current == "你好世界，测试")

        acc.append(segment: "测试完成。", isFinal: true)
        #expect(acc.current == "你好世界，测试完成。")
        #expect(acc.trimmed == "你好世界，测试完成。")

        acc.reset()
        #expect(acc.current == "")
    }

    @Test("TranscriptAccumulator trims surrounding whitespace on final delivery")
    func transcriptAccumulatorTrimsWhitespace() {
        var acc = TranscriptAccumulator()
        acc.append(segment: "  hello world \n ", isFinal: true)
        #expect(acc.trimmed == "hello world")
    }

    @Test("AudioMeter computes higher normalized level for loud signal than silence")
    func audioMeterLevels() throws {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let silent = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        silent.frameLength = 1024
        if let samples = silent.floatChannelData?[0] {
            for i in 0..<1024 { samples[i] = 0 }
        }

        let loud = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        loud.frameLength = 1024
        if let samples = loud.floatChannelData?[0] {
            for i in 0..<1024 {
                samples[i] = 0.5 * sin(Float(i) * 0.1)
            }
        }

        let silentLevel = AudioMeter.normalizedLevel(from: silent)
        let loudLevel = AudioMeter.normalizedLevel(from: loud)

        #expect(silentLevel == 0.12)
        #expect(loudLevel > 0.6)
        #expect(loudLevel <= 1.0)
    }

    @Test("AudioCaptureEngine.copyBuffer creates an independent PCM copy")
    func copyBufferCreatesIndependentCopy() throws {
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let source = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        source.frameLength = 256
        let srcPtr = try #require(source.floatChannelData?[0])
        for i in 0..<256 {
            srcPtr[i] = Float(i) / 256.0
        }

        let copy = try #require(AudioCaptureEngine.copyBuffer(source))
        #expect(copy.frameLength == 256)

        // Mutate source to verify CoreAudio buffer reuse cannot corrupt the copied buffer.
        for i in 0..<256 {
            srcPtr[i] = -1.0
        }

        let dstPtr = try #require(copy.floatChannelData?[0])
        #expect(dstPtr[0] == 0.0)
        #expect(abs(dstPtr[128] - 0.5) < 0.0001)
    }

    @Test("AudioCaptureEngine.convert resamples 48kHz PCM to 16kHz PCM")
    func convertResamplesAudioBuffer() throws {
        let inputFormat = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let targetFormat = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let converter = try #require(AVAudioConverter(from: inputFormat, to: targetFormat))

        let input = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 2048))
        input.frameLength = 2048
        let samples = try #require(input.floatChannelData?[0])
        for i in 0..<2048 {
            samples[i] = 0.25 * sin(Float(i) * 0.05)
        }

        let converted = try #require(AudioCaptureEngine.convert(input, using: converter, to: targetFormat))
        #expect(converted.format.sampleRate == 16_000)
        #expect(converted.frameLength > 600)
        #expect(converted.frameLength < 750)
    }

    @Test("LiveSpeechSession starts idle and handles idle finish/cancel safely")
    @MainActor
    func sessionIdleSafety() async {
        let session = LiveSpeechSession(audioLevelHistoryCount: 12)
        #expect(session.phase == .idle)
        #expect(!session.isBusy)
        #expect(session.audioLevels.count == 12)

        let result = await session.finish()
        #expect(result == .empty)

        session.cancel()
        #expect(session.phase == .idle)
        #expect(session.transcript == "")
    }

    @Test("LiveSpeechLanguage.resolve prioritizes manual choice, preferred languages, then region")
    func languageResolution() {
        #expect(
            LiveSpeechLanguage.resolve(manual: "ja", preferredLanguages: ["en-US"], regionCode: "CN") == .japanese
        )
        #expect(
            LiveSpeechLanguage.resolve(manual: nil, preferredLanguages: ["zh-Hans-CN", "en-US"], regionCode: "US") == .chinese
        )
        #expect(
            LiveSpeechLanguage.resolve(manual: nil, preferredLanguages: ["th-TH"], regionCode: "JP") == .japanese
        )
        #expect(
            LiveSpeechLanguage.resolve(manual: nil, preferredLanguages: ["th-TH"], regionCode: "AU") == .english
        )
        #expect(
            LiveSpeechLanguage.resolve(manual: nil, preferredLanguages: ["nl-NL", "en-NL"], regionCode: "NL") == .dutch
        )
        #expect(
            LiveSpeechLanguage.resolve(
                manual: nil,
                preferredLanguages: ["nl-NL", "en-NL"],
                regionCode: "NL",
                isSupported: { $0 != .dutch }
            ) == .english
        )
    }

    @Test("LiveSpeechLanguage.match splits Chinese by script")
    func chineseScriptMatching() {
        #expect(LiveSpeechLanguage.match(languageIdentifier: "zh-Hans-CN") == .chinese)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "zh") == .chinese)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "zh-SG") == .chinese)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "zh-Hant-TW") == .chineseTraditional)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "zh-TW") == .chineseTraditional)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "zh-HK") == .chineseTraditional)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "zh-Hant-HK") == .chineseTraditional)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "yue-Hant-HK") == nil)
        #expect(LiveSpeechLanguage.match(languageIdentifier: "pt-PT") == .portuguese)
    }

    /// Mirrors `SpeechTranscriber.supportedLocales` observed on macOS 26/27 (no nl/sv/ru/ar).
    private static let fakeSupported: @Sendable (Locale) async -> Locale? = { locale in
        let table: [String: String] = [
            "zh-Hans-CN": "zh_CN", "zh-Hant-TW": "zh_TW",
            "en-US": "en_US", "en-GB": "en_GB", "en-NL": "en_US", "en-SE": "en_US", "en-RU": "en_US",
            "pt-BR": "pt_BR", "pt-PT": "pt_PT",
            "es-ES": "es_ES", "es-MX": "es_MX", "es-US": "es_US",
            "ja-JP": "ja_JP", "fr-FR": "fr_FR", "de-DE": "de_DE",
        ]
        return table[locale.identifier(.bcp47)].map(Locale.init(identifier:))
    }

    @Test("resolveSupported skips unsupported languages and reports why")
    func supportedResolutionFallback() async {
        let dutch = await LiveSpeechLanguage.resolveSupported(
            manual: nil, preferredLanguages: ["nl-NL", "en-NL"], regionCode: "NL", supportedLocale: Self.fakeSupported
        )
        #expect(dutch.language == .english)
        #expect(dutch.isSupported)
        #expect(dutch.unavailablePreferredLanguage == "nl-NL")

        let russianOnly = await LiveSpeechLanguage.resolveSupported(
            manual: nil, preferredLanguages: ["ru-RU"], regionCode: "RU", supportedLocale: Self.fakeSupported
        )
        #expect(russianOnly.language == .english)
        #expect(russianOnly.source == .fallback)
        #expect(russianOnly.unavailablePreferredLanguage == "ru-RU")

        let manualRussian = await LiveSpeechLanguage.resolveSupported(
            manual: "ru", preferredLanguages: ["ja-JP"], regionCode: "JP", supportedLocale: Self.fakeSupported
        )
        #expect(manualRussian.language == .japanese)
        #expect(manualRussian.unavailableManualLanguage == .russian)
        #expect(manualRussian.unavailablePreferredLanguage == nil)

        let english = await LiveSpeechLanguage.resolveSupported(
            manual: nil, preferredLanguages: ["en-US"], regionCode: "US", supportedLocale: Self.fakeSupported
        )
        #expect(english.isFallback == false)
        #expect(english.source == .preferredLanguage)
    }

    @Test("resolveSupported keeps regional variants and explicit Chinese scripts")
    func supportedResolutionVariants() async {
        let pt = await LiveSpeechLanguage.resolveSupported(
            manual: nil, preferredLanguages: ["pt-PT"], regionCode: "PT", supportedLocale: Self.fakeSupported
        )
        #expect(pt.locale.identifier == "pt_PT")

        let es = await LiveSpeechLanguage.resolveSupported(
            manual: nil, preferredLanguages: ["es"], regionCode: "MX", supportedLocale: Self.fakeSupported
        )
        #expect(es.locale.identifier == "es_MX")

        let manualEs = await LiveSpeechLanguage.resolveSupported(
            manual: "es", preferredLanguages: ["en-US"], regionCode: "US", supportedLocale: Self.fakeSupported
        )
        #expect(manualEs.locale.identifier == "es_US")

        let hk = await LiveSpeechLanguage.resolveSupported(
            manual: nil, preferredLanguages: ["zh-Hant-HK"], regionCode: "HK", supportedLocale: Self.fakeSupported
        )
        #expect(hk.language == .chineseTraditional)
        #expect(hk.locale.identifier == "zh_TW")

        let gb = await LiveSpeechLanguage.resolveSupported(
            manual: nil, preferredLanguages: ["en-GB"], regionCode: "GB", supportedLocale: Self.fakeSupported
        )
        #expect(gb.locale.identifier == "en_GB")
    }
}
