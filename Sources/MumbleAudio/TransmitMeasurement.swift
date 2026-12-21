// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Records a fixed length of the microphone signal twice: as it arrives
/// (before equalizer and gain) and as the encoder gets it (after
/// equalizer, transmit gain and soft clipper), for an offline analysis of
/// the transmit chain.
///
/// `append(_:)` is called from the serial queue of the recording; all
/// other members may be read from any thread. Memory for the whole length
/// is reserved up front.
public final class TransmitMeasurement: @unchecked Sendable {
    public let sampleRate = MumbleAudioFormat.sampleRate
    /// Length in samples.
    public let capacity: Int
    public let equalizer: TransmitEQ
    public let inputGain: Float

    private let lock = NSLock()
    private var raw: [Float]
    private var processed: [Float]
    private var scratch: [Float]
    private var processor: TransmitEQProcessor

    public init(duration: Double, equalizer: TransmitEQ, inputGain: Float) {
        capacity = max(1, Int(duration * Double(MumbleAudioFormat.sampleRate)))
        self.equalizer = equalizer.normalized
        self.inputGain = inputGain
        raw = []
        raw.reserveCapacity(capacity)
        processed = []
        processed.reserveCapacity(capacity)
        scratch = []
        scratch.reserveCapacity(4_800)
        processor = TransmitEQProcessor(equalizer: equalizer)
    }

    /// Takes 48 kHz mono samples until the length is reached.
    public func append(_ samples: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        var start = 0
        while start < samples.count, raw.count < capacity {
            let n = min(samples.count - start, capacity - raw.count, 4_800)
            scratch.removeAll(keepingCapacity: true)
            scratch.append(contentsOf: samples[start..<start + n])
            raw.append(contentsOf: scratch)
            processor.process(&scratch)
            TransmitVolume.apply(gain: inputGain, to: &scratch)
            processed.append(contentsOf: scratch)
            start += n
        }
    }

    /// Samples recorded so far.
    public var recordedSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return raw.count
    }

    public var isComplete: Bool { recordedSamples >= capacity }

    /// Copies of both recordings (equally long).
    public func recordings() -> (raw: [Float], processed: [Float]) {
        lock.lock()
        defer { lock.unlock() }
        return (raw, processed)
    }

    /// RMS and peak in dBFS (floor −120 dB).
    public static func levels(of samples: [Float]) -> (rms: Double, peak: Double) {
        guard !samples.isEmpty else { return (-120, -120) }
        var sum = 0.0
        var peak: Float = 0
        for sample in samples {
            sum += Double(sample) * Double(sample)
            peak = max(peak, abs(sample))
        }
        func decibels(_ value: Double) -> Double { value > 0 ? max(-120, 20 * log10(value)) : -120 }
        return (decibels((sum / Double(samples.count)).squareRoot()), decibels(Double(peak)))
    }
}

/// Minimal WAV writer: 16-bit PCM, mono.
public enum WAVFile {
    public static func pcm16(_ samples: [Float], sampleRate: Int) -> Data {
        let dataBytes = samples.count * 2
        var data = Data(capacity: 44 + dataBytes)
        func append32(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func append16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)
        append16(1)                       // PCM
        append16(1)                       // mono
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))  // bytes per second
        append16(2)                       // block align
        append16(16)                      // bits per sample
        data.append(contentsOf: Array("data".utf8))
        append32(UInt32(dataBytes))
        var pcm = [Int16](repeating: 0, count: samples.count)
        for (i, sample) in samples.enumerated() {
            let clamped = sample.isFinite ? min(1, max(-1, sample)) : 0
            pcm[i] = Int16((clamped * 32_767).rounded()).littleEndian
        }
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
