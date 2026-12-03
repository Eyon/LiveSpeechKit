@preconcurrency import AVFoundation
import Foundation
import os
import Speech

/// Normalized microphone loudness calculator (0.12...1.0 range for waveform UI).
public enum AudioMeter: Sendable {
    public static let baselineLevel: Double = 0.15

    public static func normalizedLevel(from buffer: AVAudioPCMBuffer) -> Double {
        guard let channelData = buffer.floatChannelData?[0] else { return baselineLevel }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return baselineLevel }

        var sum: Float = 0
        for index in 0..<frameCount {
            let sample = channelData[index]
            sum += sample * sample
        }
        let rms = sqrt(sum / Float(frameCount))
        let db = rms > 0 ? 20 * log10(rms) : -60
        let clamped = max(-52, min(0, db))
        return max(0.12, pow(Double(clamped + 52) / 52.0, 1.4))
    }
}

/// Thread-safe lock box carrying the latest RMS meter level from CoreAudio's tap thread to the main actor.
final class AudioMeterBox: Sendable {
    private let level = OSAllocatedUnfairLock(initialState: AudioMeter.baselineLevel)

    func update(from buffer: AVAudioPCMBuffer) {
        let computed = AudioMeter.normalizedLevel(from: buffer)
        level.withLock { $0 = computed }
    }

    func read() -> Double {
        level.withLock { $0 }
    }
}

/// Captures microphone audio on a dedicated serial background queue, safely copies or resamples
/// each PCM buffer into `SpeechAnalyzer`'s preferred format, and exposes an `AsyncStream<AnalyzerInput>`.
final class AudioCaptureEngine: @unchecked Sendable {
    private static let audioQueue = DispatchQueue(
        label: "com.livespeechkit.audio-capture",
        qos: .userInitiated
    )

    private let category: LiveSpeechConfiguration.AudioSessionCategory
    private let stoppedFlag = OSAllocatedUnfairLock(initialState: false)
    private let meterBox = AudioMeterBox()

    private var engine: AVAudioEngine?
    private var inputFormat: AVAudioFormat?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var sessionActivated = false

    init(category: LiveSpeechConfiguration.AudioSessionCategory) {
        self.category = category
    }

    /// Activates the audio session (on iOS), initializes `AVAudioEngine`, and returns the hardware input format
    /// so the caller can negotiate `SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith:considering:)`.
    func prepareInputFormat() async throws -> AVAudioFormat {
        try await withCheckedThrowingContinuation { continuation in
            Self.audioQueue.async {
                if self.stoppedFlag.withLock({ $0 }) {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    let format = try self.prepareOnQueue()
                    continuation.resume(returning: format)
                } catch {
                    self.teardownOnQueue()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Installs the audio tap, starts `AVAudioEngine`, and returns the unbounded `AnalyzerInput` stream
    /// together with the live meter box.
    func startStreaming(targetFormat: AVAudioFormat) async throws -> (AsyncStream<AnalyzerInput>, AudioMeterBox) {
        try await withCheckedThrowingContinuation { continuation in
            Self.audioQueue.async {
                if self.stoppedFlag.withLock({ $0 }) {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                do {
                    let stream = try self.startOnQueue(targetFormat: targetFormat)
                    continuation.resume(returning: (stream, self.meterBox))
                } catch {
                    self.teardownOnQueue()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop() {
        let alreadyStopped = stoppedFlag.withLock { flag -> Bool in
            if flag { return true }
            flag = true
            return false
        }
        guard !alreadyStopped else { return }

        Self.audioQueue.async {
            self.teardownOnQueue()
        }
    }

    private func prepareOnQueue() throws -> AVAudioFormat {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        switch category {
        case .record:
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        case .playAndRecord:
            try session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.defaultToSpeaker, .duckOthers]
            )
        }
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        sessionActivated = true
        #endif

        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw LiveSpeechError.audioEngineUnavailable
        }

        self.engine = engine
        self.inputFormat = format
        return format
    }

    private func startOnQueue(targetFormat: AVAudioFormat) throws -> AsyncStream<AnalyzerInput> {
        guard let engine, let inputFormat else {
            throw LiveSpeechError.audioEngineUnavailable
        }

        let converter: AVAudioConverter?
        if Self.formatsMatch(inputFormat, targetFormat) {
            converter = nil
        } else {
            guard let created = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw LiveSpeechError.audioEngineUnavailable
            }
            converter = created
        }

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation

        let meterBox = self.meterBox
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { buffer, _ in
            meterBox.update(from: buffer)
            let outputBuffer: AVAudioPCMBuffer?
            if let converter {
                outputBuffer = Self.convert(buffer, using: converter, to: targetFormat)
            } else {
                // CoreAudio reuses tap buffers across callbacks, so we must copy before yielding asynchronously.
                outputBuffer = Self.copyBuffer(buffer)
            }
            if let outputBuffer {
                continuation.yield(AnalyzerInput(buffer: outputBuffer))
            }
        }

        engine.prepare()
        try engine.start()
        return stream
    }

    private func teardownOnQueue() {
        let activeEngine = engine
        let activeContinuation = continuation
        engine = nil
        inputFormat = nil
        continuation = nil

        if let activeEngine {
            activeEngine.inputNode.removeTap(onBus: 0)
            activeEngine.stop()
        }
        activeContinuation?.finish()

        #if os(iOS)
        if sessionActivated {
            sessionActivated = false
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                // Audio session deactivation can fail if another route took ownership; safe to ignore during teardown.
            }
        }
        #endif
    }

    static func formatsMatch(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate
            && lhs.channelCount == rhs.channelCount
            && lhs.commonFormat == rhs.commonFormat
            && lhs.isInterleaved == rhs.isInterleaved
    }

    static func copyBuffer(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard source.frameLength > 0,
              let copy = AVAudioPCMBuffer(
                  pcmFormat: source.format,
                  frameCapacity: source.frameLength
              ) else {
            return nil
        }
        copy.frameLength = source.frameLength
        let srcList = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let dstList = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in 0..<min(srcList.count, dstList.count) {
            guard let srcData = srcList[index].mData, let dstData = dstList[index].mData else { continue }
            let byteCount = Int(min(srcList[index].mDataByteSize, dstList[index].mDataByteSize))
            memcpy(dstData, srcData, byteCount)
            dstList[index].mDataByteSize = UInt32(byteCount)
        }
        return copy
    }

    static func convert(
        _ source: AVAudioPCMBuffer,
        using converter: AVAudioConverter,
        to targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard source.frameLength > 0, source.format.sampleRate > 0 else { return nil }
        let ratio = targetFormat.sampleRate / source.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(source.frameLength) * ratio)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return nil
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return source
        }

        guard error == nil, status != .error, output.frameLength > 0 else {
            return nil
        }
        return output
    }
}
