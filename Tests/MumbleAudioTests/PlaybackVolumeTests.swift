// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import MumbleAudio

@Suite("Playback volume")
struct PlaybackVolumeTests {
    private func decibels(_ gain: Double) -> Double { 20 * log10(gain) }

    @Test func endpoints() {
        #expect(PlaybackVolume.gain(forLevel: 0) == 0)
        #expect(PlaybackVolume.gain(forLevel: 1) == 1)
    }

    @Test func decibelScale() {
        #expect(abs(decibels(PlaybackVolume.gain(forLevel: 0.5)) - -26) < 1e-9)
        #expect(abs(decibels(PlaybackVolume.gain(forLevel: 0.25)) - -39) < 1e-9)
        #expect(abs(decibels(PlaybackVolume.gain(forLevel: 0.01)) - -51.48) < 1e-9)
        // The middle corresponds to the former linear 5 %.
        #expect(abs(PlaybackVolume.gain(forLevel: 0.5) - 0.05) < 0.0002)
    }

    @Test func outOfRangeIsClamped() {
        #expect(PlaybackVolume.gain(forLevel: -0.5) == 0)
        #expect(PlaybackVolume.gain(forLevel: 1.5) == 1)
    }

    @Test func monotonic() {
        var previous = -1.0
        for step in 0...100 {
            let gain = PlaybackVolume.gain(forLevel: Double(step) / 100)
            #expect(gain > previous)
            previous = gain
        }
    }

    @Test func inverse() {
        for level in [0.01, 0.25, 0.5, 0.73, 1.0] {
            let roundTrip = PlaybackVolume.level(forGain: PlaybackVolume.gain(forLevel: level))
            #expect(abs(roundTrip - level) < 1e-9)
        }
    }

    @Test func migrationOfFormerDefault() {
        #expect(PlaybackVolume.migratedLevel(fromLinearGain: 1.0) == 0.5)
    }

    @Test func migrationKeepsGain() {
        #expect(abs(PlaybackVolume.migratedLevel(fromLinearGain: 0.05) - 0.5) < 0.001)
        #expect(PlaybackVolume.migratedLevel(fromLinearGain: 0) == 0)
        #expect(abs(PlaybackVolume.migratedLevel(fromLinearGain: 0.5) - (1 - 6.0206 / 52)) < 1e-4)
        // Below −52 dB the slider cannot go lower than 0.
        #expect(PlaybackVolume.migratedLevel(fromLinearGain: 0.001) == 0)
    }
}
