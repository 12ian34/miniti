import Foundation
@preconcurrency import AVFoundation

/// One converter per input tap, confined to that tap's serial callback. Feed each
/// input buffer once, retain fractional output between callbacks, and timestamp
/// the converted sample stream rather than rounding each input buffer's duration.
nonisolated final class MicrophonePCMConverter: @unchecked Sendable {
    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var expectedInputStart: TimeInterval?
    private var nextOutputStart: TimeInterval?
    private(set) var maximumTimestampDeviation: TimeInterval = 0
    private(set) var discontinuityResets = 0
    // Timestamp noise below 2 ms slews the output clock, retaining converter history.
    // Larger capture gaps still establish a fresh epoch and remain visible downstream.
    static let discontinuityThreshold: TimeInterval = 0.002

    init(outputFormat: AVAudioFormat) { self.outputFormat = outputFormat }

    func convert(_ input: AVAudioPCMBuffer, captureStart: TimeInterval) -> (buffer: AVAudioPCMBuffer, captureStart: TimeInterval)? {
        guard input.frameLength > 0, captureStart.isFinite else { return nil }
        let deviation = expectedInputStart.map { abs(captureStart - $0) } ?? 0
        maximumTimestampDeviation = max(maximumTimestampDeviation, deviation)
        let discontinuity = deviation > Self.discontinuityThreshold
        if discontinuity { discontinuityResets += 1 }
        if converter?.inputFormat != input.format || discontinuity {
            converter = AVAudioConverter(from: input.format, to: outputFormat)
            converter?.primeMethod = .none
            nextOutputStart = captureStart
        } else if let expectedInputStart, let next = nextOutputStart {
            // Preserve real source-clock drift without losing the converter's fractional tail.
            nextOutputStart = next + captureStart - expectedInputStart
        }
        expectedInputStart = captureStart + Double(input.frameLength) / input.format.sampleRate
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * outputFormat.sampleRate / input.format.sampleRate)) + 2
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            guard !supplied else { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, error == nil else {
            self.converter = nil
            nextOutputStart = nil
            return nil // The next callback starts a fresh epoch; never compress missing input.
        }
        guard output.frameLength > 0 else { return nil }
        let start = nextOutputStart ?? captureStart
        nextOutputStart = start + Double(output.frameLength) / outputFormat.sampleRate
        return (output, start)
    }
}
