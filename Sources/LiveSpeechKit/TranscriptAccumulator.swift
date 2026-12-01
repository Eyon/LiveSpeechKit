import Foundation

/// Pure value-type merger for progressive (volatile + finalized) speech transcription results.
public struct TranscriptAccumulator: Sendable, Equatable {
    public private(set) var finalized: String = ""
    public private(set) var volatile: String = ""

    public init() {}

    /// Combined transcript reflecting all finalized segments plus the latest volatile hypothesis.
    public var current: String {
        finalized + volatile
    }

    /// Trimmed transcript suitable for final delivery.
    public var trimmed: String {
        current.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    public mutating func append(segment: String, isFinal: Bool) -> String {
        if isFinal {
            finalized += segment
            volatile = ""
        } else {
            volatile = segment
        }
        return current
    }

    public mutating func reset() {
        finalized = ""
        volatile = ""
    }
}
