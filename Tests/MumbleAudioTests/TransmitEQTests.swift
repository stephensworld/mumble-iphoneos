// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import MumbleAudio

@Suite("Transmit equalizer")
struct TransmitEQTests {
    private static let sampleRate = Double(MumbleAudioFormat.sampleRate)

    private func sine(frequency: Double, amplitude: Float = 0.25, count: Int) -> [Float] {
        (0..<count).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / Self.sampleRate)) }
    }

    private func rms(_ samples: ArraySlice<Float>) -> Double {
        (samples.reduce(0) { $0 + Double($1) * Double($1) } / Double(samples.count)).squareRoot()
    }

    /// Gain in dB of `eq` for a sine at `frequency`, after the transient.
    private func measuredGain(_ eq: TransmitEQ, at frequency: Double) -> Double {
        var processor = TransmitEQProcessor(equalizer: eq)
        let input = sine(frequency: frequency, count: 48_000)
        var output = input
        processor.process(&output)
        return 20 * log10(rms(output[24_000...]) / rms(input[24_000...]))
    }

    @Test func flatIsTransparent() {
        var processor = TransmitEQProcessor(equalizer: .flat)
        #expect(processor.isBypassed)
        let input = (0..<4_800).map { _ in Float.random(in: -1...1) }
        var output = input
        processor.process(&output)
        for (a, b) in zip(input, output) { #expect(abs(a - b) <= 1e-6) }
        #expect(TransmitEQ.flat.isFlat)
        #expect(TransmitEQ.bluetoothHandMicDefault.normalized.peaks.count == TransmitEQ.peakCount)
    }

    @Test func peakingBandHasItsGainAtTheCentre() {
        for gain in [-12.0, -6, 6, 12] {
            var eq = TransmitEQ.flat
            eq.peaks[1] = .init(frequency: 1_000, gain: gain, q: 1.4)
            #expect(abs(measuredGain(eq, at: 1_000) - gain) < 0.1)
            #expect(abs(eq.response(atFrequency: 1_000) - gain) < 1e-6)
            // Far away the band does nothing.
            #expect(abs(measuredGain(eq, at: 100)) < 0.3)
        }
    }

    @Test func shelvesAndHighPass() {
        var eq = TransmitEQ.flat
        eq.highShelf = .init(frequency: 3_000, gain: 6)
        #expect(abs(measuredGain(eq, at: 12_000) - 6) < 0.3)
        #expect(abs(measuredGain(eq, at: 200)) < 0.2)

        eq = .flat
        eq.lowShelf = .init(frequency: 300, gain: -6)
        #expect(abs(measuredGain(eq, at: 50) - -6) < 0.3)
        #expect(abs(measuredGain(eq, at: 4_000)) < 0.2)

        eq = .flat
        eq.highPassEnabled = true
        eq.highPassFrequency = 200
        #expect(abs(measuredGain(eq, at: 200) - -3.01) < 0.1)
        #expect(measuredGain(eq, at: 50) < -20)
        #expect(abs(measuredGain(eq, at: 2_000)) < 0.1)
    }

    @Test func stableForAllAllowedValues() {
        func grid(_ range: ClosedRange<Double>, steps: Int = 12, logarithmic: Bool = true) -> [Double] {
            (0...steps).map { i in
                let t = Double(i) / Double(steps)
                return logarithmic ? range.lowerBound * pow(range.upperBound / range.lowerBound, t)
                    : range.lowerBound + (range.upperBound - range.lowerBound) * t
            }
        }
        let gains = grid(TransmitEQ.gainRange, logarithmic: false)
        let qs = grid(TransmitEQ.qRange)
        let rate = Self.sampleRate
        for f in grid(TransmitEQ.highPassFrequencyRange) {
            #expect(BiquadCoefficients.highPass(frequency: f, q: TransmitEQ.butterworthQ, sampleRate: rate).isStable)
        }
        for f in grid(TransmitEQ.lowShelfFrequencyRange) {
            for g in gains { #expect(BiquadCoefficients.lowShelf(frequency: f, gain: g, sampleRate: rate).isStable) }
        }
        for f in grid(TransmitEQ.highShelfFrequencyRange) {
            for g in gains { #expect(BiquadCoefficients.highShelf(frequency: f, gain: g, sampleRate: rate).isStable) }
        }
        for f in grid(TransmitEQ.peakFrequencyRange) {
            for g in gains {
                for q in qs {
                    #expect(BiquadCoefficients.peaking(frequency: f, gain: g, q: q, sampleRate: rate).isStable)
                }
            }
        }

        // All bands at the extremes at once: output stays finite and bounded.
        for gain in [TransmitEQ.gainRange.lowerBound, TransmitEQ.gainRange.upperBound] {
            let eq = TransmitEQ(highPassEnabled: true, highPassFrequency: TransmitEQ.highPassFrequencyRange.upperBound,
                                lowShelf: .init(frequency: 600, gain: gain),
                                peaks: [.init(frequency: 100, gain: gain, q: 8), .init(frequency: 1_000, gain: gain, q: 0.3),
                                        .init(frequency: 10_000, gain: gain, q: 8)],
                                highShelf: .init(frequency: 14_000, gain: gain))
            var processor = TransmitEQProcessor(equalizer: eq)
            var noise = (0..<48_000).map { _ in Float.random(in: -0.5...0.5) }
            processor.process(&noise)
            #expect(noise.allSatisfy { $0.isFinite && abs($0) < 64 })
            var silence = [Float](repeating: 0, count: 48_000)
            processor.process(&silence)
            #expect(abs(silence.last!) < 1e-6)
        }
    }

    @Test func valuesAreClamped() {
        var eq = TransmitEQ(highPassFrequency: 5, peaks: [.init(frequency: 50_000, gain: 40, q: 0)])
        eq.lowShelf.gain = .nan
        let normalized = eq.normalized
        #expect(normalized.highPassFrequency == TransmitEQ.highPassFrequencyRange.lowerBound)
        #expect(normalized.peaks.count == TransmitEQ.peakCount)
        #expect(normalized.peaks[0].frequency == TransmitEQ.peakFrequencyRange.upperBound)
        #expect(normalized.peaks[0].gain == 12)
        #expect(normalized.peaks[0].q == TransmitEQ.qRange.lowerBound)
        #expect(normalized.lowShelf.gain == 0)
    }

    @Test func profilesFollowTheInput() throws {
        #expect(TransmitInputRoute(inputPortTypes: ["BluetoothHFP"]) == .bluetooth)
        #expect(TransmitInputRoute(inputPortTypes: ["BluetoothLE"]) == .bluetooth)
        #expect(TransmitInputRoute(inputPortTypes: ["MicrophoneBuiltIn"]) == .builtIn)
        #expect(TransmitInputRoute(inputPortTypes: []) == .builtIn)
        #expect(TransmitInputRoute(inputPortTypes: ["MicrophoneWired"]) == .wired)
        #expect(TransmitInputRoute(inputPortTypes: ["USBAudio"]) == .wired)

        var profiles = TransmitEQProfiles()
        #expect(profiles[.bluetooth] == TransmitEQ.bluetoothHandMicDefault)
        profiles[.wired].peaks[0].gain = 3
        let data = try JSONEncoder().encode(profiles)
        #expect(try JSONDecoder().decode(TransmitEQProfiles.self, from: data) == profiles)
        let partial = try JSONDecoder().decode(TransmitEQProfiles.self, from: Data("{}".utf8))
        #expect(partial == TransmitEQProfiles())
    }

    @Test func untouchedFlatBluetoothProfileGetsTheNewDefault() {
        #expect(!TransmitEQ.bluetoothHandMicDefault.isFlat)
        let bluetooth = TransmitEQ.bluetoothHandMicDefault.normalized
        #expect(bluetooth == TransmitEQ.bluetoothHandMicDefault)
        let bands = [bluetooth.lowShelf, bluetooth.highShelf] + bluetooth.peaks
        #expect(bands.allSatisfy { $0.gain <= 6 })
        for frequency in stride(from: 50.0, through: 7_500, by: 50) {
            #expect(bluetooth.response(atFrequency: frequency) <= 6)
        }

        var old = TransmitEQProfiles(bluetooth: .flat)
        old.wired.peaks[0].gain = 2
        let updated = old.updatingDefaults(fromVersion: 0)
        #expect(updated.bluetooth == TransmitEQ.bluetoothHandMicDefault)
        #expect(updated.wired == old.wired)
        #expect(updated.builtIn == old.builtIn)

        var edited = TransmitEQProfiles(bluetooth: .flat)
        edited.bluetooth.peaks[1].gain = -2
        #expect(edited.updatingDefaults(fromVersion: 0) == edited)
        #expect(old.updatingDefaults(fromVersion: TransmitEQProfiles.defaultsVersion) == old)
    }

    @Test func encoderAppliesTheEqualizer() throws {
        var eq = TransmitEQ.flat
        eq.peaks[1] = .init(frequency: 1_000, gain: 12, q: 1)
        let settings = TransmitSettings(mode: .continuous, equalizer: eq)
        let encoder = try VoiceEncoder(settings: settings)
        #expect(encoder.settings.equalizer == eq.normalized)
        let quiet = sine(frequency: 1_000, amplitude: 0.01, count: 4_800)
        _ = encoder.process(quiet)
        let boosted = encoder.level
        encoder.update(TransmitSettings(mode: .continuous))
        _ = encoder.process(quiet)
        #expect(boosted - encoder.level > 9)
    }

    @Test func measurementRecordsBeforeAndAfter() {
        var eq = TransmitEQ.flat
        eq.peaks[0] = .init(frequency: 1_000, gain: 6, q: 1)
        let measurement = TransmitMeasurement(duration: 0.5, equalizer: eq, inputGain: 2)
        let input = sine(frequency: 1_000, amplitude: 0.1, count: 30_000)
        for start in stride(from: 0, to: input.count, by: 240) {
            measurement.append(Array(input[start..<min(input.count, start + 240)]))
        }
        #expect(measurement.isComplete)
        let (raw, processed) = measurement.recordings()
        #expect(raw.count == 24_000 && processed.count == 24_000)
        #expect(Array(raw) == Array(input[0..<24_000]))
        let gain = 20 * log10(rms(processed[12_000...]) / rms(raw[12_000...]))
        #expect(abs(gain - (6 + 20 * log10(2))) < 0.2)

        let wav = WAVFile.pcm16(raw, sampleRate: 48_000)
        #expect(wav.count == 44 + 2 * raw.count)
        #expect(wav.prefix(4) == Data("RIFF".utf8))
    }
}
