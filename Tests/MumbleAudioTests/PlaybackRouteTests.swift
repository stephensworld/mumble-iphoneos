// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
@testable import MumbleAudio
import Testing

struct PlaybackRouteTests {
    @Test func classifiesPortTypes() {
        #expect(PlaybackRoute(outputPortTypes: ["BluetoothHFP"]) == .bluetooth)
        #expect(PlaybackRoute(outputPortTypes: ["BluetoothA2DPOutput"]) == .bluetooth)
        #expect(PlaybackRoute(outputPortTypes: ["BluetoothLE"]) == .bluetooth)
        #expect(PlaybackRoute(outputPortTypes: ["Speaker"]) == .speaker)
        #expect(PlaybackRoute(outputPortTypes: ["Receiver"]) == .receiver)
        #expect(PlaybackRoute(outputPortTypes: ["Headphones"]) == .wired)
        #expect(PlaybackRoute(outputPortTypes: ["USBAudio"]) == .wired)
        #expect(PlaybackRoute(outputPortTypes: ["AirPlay"]) == .wired)
        #expect(PlaybackRoute(outputPortTypes: []) == nil)
    }

    @Test func priorityWithSeveralOutputs() {
        #expect(PlaybackRoute(outputPortTypes: ["Speaker", "BluetoothHFP"]) == .bluetooth)
        #expect(PlaybackRoute(outputPortTypes: ["HDMI", "BluetoothA2DPOutput"]) == .bluetooth)
        #expect(PlaybackRoute(outputPortTypes: ["Speaker", "Headphones"]) == .wired)
        #expect(PlaybackRoute(outputPortTypes: ["Receiver", "Speaker"]) == .speaker)
    }

    @Test func expectedWithoutSessionFollowsTheSetting() {
        #expect(PlaybackRoute.expected(outputPortTypes: ["Speaker"], preferSpeaker: false) == .receiver)
        #expect(PlaybackRoute.expected(outputPortTypes: ["Receiver"], preferSpeaker: true) == .speaker)
        #expect(PlaybackRoute.expected(outputPortTypes: [], preferSpeaker: true) == .speaker)
        #expect(PlaybackRoute.expected(outputPortTypes: ["BluetoothHFP"], preferSpeaker: false) == .bluetooth)
        #expect(PlaybackRoute.expected(outputPortTypes: ["Headphones"], preferSpeaker: true) == .wired)
    }

    @Test func defaults() {
        #expect(PlaybackRoute.bluetooth.defaultLevel == 0.5)
        #expect(PlaybackRoute.speaker.defaultLevel == 1)
        #expect(PlaybackRoute.receiver.defaultLevel == 1)
        #expect(PlaybackRoute.wired.defaultLevel == 0.75)
        let levels = PlaybackLevels()
        for route in PlaybackRoute.allCases { #expect(levels[route] == route.defaultLevel) }
        #expect(levels.gain(for: .speaker) == 1)
        #expect(abs(levels.gain(for: .bluetooth) - PlaybackVolume.gain(forLevel: 0.5)) < 1e-12)
    }

    @Test func levelsAreSeparateAndLimited() {
        var levels = PlaybackLevels([.bluetooth: 0.46])
        levels[.speaker] = 0.8
        levels[.wired] = 1.5
        levels[.receiver] = -1
        #expect(levels[.bluetooth] == 0.46)
        #expect(levels[.speaker] == 0.8)
        #expect(levels[.wired] == 1)
        #expect(levels[.receiver] == 0)
        #expect(levels.gain(for: .receiver) == 0)
        #expect(PlaybackLevels([.speaker: 7])[.speaker] == 1)
    }
}
