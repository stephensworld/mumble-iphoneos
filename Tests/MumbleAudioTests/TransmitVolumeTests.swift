// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import MumbleAudio

@Suite("Transmit volume")
struct TransmitVolumeTests {
    private func decibels(_ gain: Double) -> Double { 20 * log10(gain) }

    @Test func zeroIsSilenceAndMiddleIsUnity() {
        #expect(TransmitVolume.gain(forLevel: 0) == 0)
        #expect(TransmitVolume.gain(forLevel: 0.5) == 1)
    }

    @Test func decibelScale() {
        #expect(abs(decibels(TransmitVolume.gain(forLevel: 0.3)) - -9.6) < 1e-9)
        #expect(abs(decibels(TransmitVolume.gain(forLevel: 0.25)) - -12) < 1e-9)
        #expect(abs(decibels(TransmitVolume.gain(forLevel: 0.75)) - 12) < 1e-9)
        #expect(abs(decibels(TransmitVolume.gain(forLevel: 1)) - 24) < 1e-9)
        #expect(abs(decibels(TransmitVolume.gain(forLevel: 0.01)) - -23.52) < 1e-9)
    }

    @Test func outOfRangeIsClamped() {
        #expect(TransmitVolume.gain(forLevel: -1) == 0)
        #expect(TransmitVolume.gain(forLevel: 2) == TransmitVolume.gain(forLevel: 1))
    }

    @Test func monotonic() {
        var previous = -1.0
        for step in 0...100 {
            let gain = TransmitVolume.gain(forLevel: Double(step) / 100)
            #expect(gain > previous)
            previous = gain
        }
    }

    @Test func maximumGainFitsSettingsLimit() {
        #expect(Float(TransmitVolume.gain(forLevel: 1)) <= TransmitSettings.maxInputGain)
    }

    @Test func softClipIsLinearBelowKnee() {
        for x: Float in [0, 0.1, -0.5, 0.9, -0.9] {
            #expect(TransmitVolume.softClip(x) == x)
        }
    }

    @Test func softClipNeverExceedsFullScale() {
        for x: Float in [0.91, 1, 1.5, 4, 16, 1_000] {
            let y = TransmitVolume.softClip(x)
            #expect(y > 0.9 && y <= 1)
            #expect(TransmitVolume.softClip(-x) == -y)
        }
    }

    @Test func softClipIsMonotonicAndContinuous() {
        var previous = TransmitVolume.softClip(0)
        var x: Float = 0.001
        while x < 4 {
            let y = TransmitVolume.softClip(x)
            #expect(y >= previous)
            #expect(y - previous < 0.0011)
            previous = y
            x += 0.001
        }
    }

    @Test func applyScalesAndLimits() {
        var samples: [Float] = [0.01, -0.02, 0.5, -0.5]
        TransmitVolume.apply(gain: 4, to: &samples)
        #expect(abs(samples[0] - 0.04) < 1e-6)
        #expect(abs(samples[1] + 0.08) < 1e-6)
        #expect(samples[2] > 0.9 && samples[2] <= 1)
        #expect(samples[3] < -0.9 && samples[3] >= -1)

        var unchanged: [Float] = [0.95, -1.2]
        TransmitVolume.apply(gain: 1, to: &unchanged)
        #expect(unchanged == [0.95, -1.2])

        var muted: [Float] = [0.3, -0.7]
        TransmitVolume.apply(gain: 0, to: &muted)
        #expect(muted == [0, 0])
    }

    @Test func settingsClampGain() {
        #expect(TransmitSettings(inputGain: 100).normalized.inputGain == TransmitSettings.maxInputGain)
        #expect(TransmitSettings(inputGain: -1).normalized.inputGain == 0)
        #expect(TransmitSettings(inputGain: .nan).normalized.inputGain == 1)
    }

    @Test func gainFeedsVoiceActivation() throws {
        // A quiet signal below the threshold transmits once amplified.
        let config = VoiceActivityDetector.Configuration(threshold: -30, minimumSNR: 0, holdFrames: 0)
        let quiet = (0..<480).map { Float(0.01 * sin(2 * Double.pi * 300 * Double($0) / 48_000)) }
        let plain = try VoiceEncoder(settings: .init(mode: .voiceActivation, voiceActivation: config))
        _ = plain.process(quiet)
        #expect(!plain.voiceDetected)
        let louder = try VoiceEncoder(settings: .init(mode: .voiceActivation, voiceActivation: config, inputGain: 16))
        _ = louder.process(quiet)
        #expect(louder.voiceDetected)
    }
}
