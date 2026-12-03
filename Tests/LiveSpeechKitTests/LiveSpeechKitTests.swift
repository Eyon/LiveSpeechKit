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

    @Test("LiveSpeechSession prewarm and cooldown are safe while idle and default warm keep-alive is configured")
    @MainActor
    func prewarmAndCooldownSafety() async {
        let defaultConfig = LiveSpeechConfiguration()
        #expect(defaultConfig.audioSessionWarmKeepAlive == .seconds(20))

        let customConfig = LiveSpeechConfiguration(
            language: .chinese,
            audioSessionWarmKeepAlive: nil
        )
        #expect(customConfig.audioSessionWarmKeepAlive == nil)

        let session = LiveSpeechSession(audioLevelHistoryCount: 8)
        session.prewarm(defaultConfig)
        session.cooldown()
        #expect(session.phase == .idle)
        #expect(!session.isBusy)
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
    }
}
