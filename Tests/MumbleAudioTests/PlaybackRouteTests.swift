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
        #expect(levels.gain(for: .speaker) == PlaybackGain(boostDecibels: 30, attenuation: 1))
        #expect(levels.gain(for: .receiver) == PlaybackGain(boostDecibels: 18, attenuation: 1))
        #expect(levels.gain(for: .bluetooth).boostDecibels == 0)
        #expect(abs(levels.gain(for: .bluetooth).attenuation - PlaybackVolume.gain(forLevel: 0.5)) < 1e-12)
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
        #expect(levels.gain(for: .receiver) == .silence)
        #expect(PlaybackLevels([.speaker: 7])[.speaker] == 1)
    }

    @Test func topOfTheSliderPerRoute() {
        #expect(PlaybackRoute.speaker.topDecibels == 30)
        #expect(PlaybackRoute.receiver.topDecibels == 18)
        #expect(PlaybackRoute.wired.topDecibels == 6)
        #expect(PlaybackRoute.bluetooth.topDecibels == 0)
    }

    @Test func decibelsKeepTheSpan() {
        for route in PlaybackRoute.allCases {
            let top = route.topDecibels
            #expect(PlaybackVolume.decibels(forLevel: 1, route: route) == top)
            #expect(abs(PlaybackVolume.decibels(forLevel: 0.5, route: route)! - (top - 26)) < 1e-9)
            #expect(PlaybackVolume.decibels(forLevel: 0, route: route) == nil)
            #expect(PlaybackVolume.decibels(forLevel: 1.5, route: route) == top)
        }
        #expect(abs(PlaybackVolume.decibels(forLevel: 0.5, route: .speaker)! - 4) < 1e-9)
        #expect(abs(PlaybackVolume.decibels(forLevel: 0.5, route: .receiver)! - -8) < 1e-9)
    }

    @Test func splitIntoBoostAndAttenuation() {
        let full = PlaybackVolume.gain(forLevel: 1, route: .speaker)
        #expect(full == PlaybackGain(boostDecibels: 30, attenuation: 1))
        #expect(PlaybackVolume.gain(forLevel: 1, route: .receiver) == PlaybackGain(boostDecibels: 18, attenuation: 1))

        // 50 % on the speaker: +4 dB, all of it boost.
        let boosted = PlaybackVolume.gain(forLevel: 0.5, route: .speaker)
        #expect(abs(boosted.boostDecibels - 4) < 1e-9)
        #expect(boosted.attenuation == 1)

        // 25 % on the speaker: −9 dB, all of it attenuation.
        let attenuated = PlaybackVolume.gain(forLevel: 0.25, route: .speaker)
        #expect(attenuated.boostDecibels == 0)
        #expect(abs(attenuated.decibels - -9) < 1e-9)

        // 50 % on the receiver: −8 dB, all of it attenuation.
        let receiver = PlaybackVolume.gain(forLevel: 0.5, route: .receiver)
        #expect(receiver.boostDecibels == 0)
        #expect(abs(receiver.decibels - -8) < 1e-9)

        // Bluetooth never gets boost.
        for step in 1...100 {
            let gain = PlaybackVolume.gain(forLevel: Double(step) / 100, route: .bluetooth)
            #expect(gain.boostDecibels == 0)
            #expect(gain.attenuation <= 1)
            #expect(abs(gain.attenuation - PlaybackVolume.gain(forLevel: Double(step) / 100)) < 1e-12)
        }

        // Wired at 100 %: +6 dB boost.
        #expect(PlaybackVolume.gain(forLevel: 1, route: .wired) == PlaybackGain(boostDecibels: 6, attenuation: 1))

        #expect(PlaybackVolume.gain(forLevel: 0, route: .speaker) == .silence)
        #expect(PlaybackGain.silence.decibels == -.infinity)
    }

    @Test func splitIsContinuousAndMonotonic() {
        for route in PlaybackRoute.allCases {
            var previous = -Double.infinity
            for step in 1...100 {
                let level = Double(step) / 100
                let gain = PlaybackVolume.gain(forLevel: level, route: route)
                #expect(gain.boostDecibels >= 0)
                #expect(gain.attenuation > 0 && gain.attenuation <= 1)
                // Boost only once attenuation is gone.
                #expect(gain.boostDecibels == 0 || gain.attenuation == 1)
                #expect(abs(gain.decibels - PlaybackVolume.decibels(forLevel: level, route: route)!) < 1e-9)
                #expect(gain.decibels > previous)
                previous = gain.decibels
            }
        }
    }
}
