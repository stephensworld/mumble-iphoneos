// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleAudio

@Suite("Session mode")
struct SessionModeTests {
    private func decide(voiceProcessing: Bool = false, preferSpeaker: Bool = true,
                        outputs: [String] = ["Speaker"], inputs: [String] = ["MicrophoneBuiltIn"]) -> SessionMode? {
        SessionMode.decide(voiceProcessing: voiceProcessing, preferSpeaker: preferSpeaker,
                           outputPortTypes: outputs, availableInputPortTypes: inputs)
    }

    @Test func builtInSpeakerWithoutEchoCancellationUsesDefault() {
        #expect(decide() == .default)
        // Receiver alone just before the speaker is forced.
        #expect(decide(outputs: ["Receiver"]) == .default)
    }

    @Test func echoCancellationKeepsVoiceChat() {
        #expect(decide(voiceProcessing: true) == .voiceChat)
        #expect(decide(voiceProcessing: true, outputs: []) == .voiceChat)
    }

    @Test func receiverSettingKeepsVoiceChat() {
        #expect(decide(preferSpeaker: false) == .voiceChat)
        #expect(decide(preferSpeaker: false, outputs: ["Receiver"]) == .voiceChat)
    }

    @Test func bluetoothKeepsVoiceChat() {
        // A connected HFP hand microphone, even while the speaker plays.
        #expect(decide(inputs: ["MicrophoneBuiltIn", "BluetoothHFP"]) == .voiceChat)
        #expect(decide(outputs: ["BluetoothHFP"], inputs: ["BluetoothHFP"]) == .voiceChat)
        #expect(decide(outputs: ["BluetoothA2DPOutput"]) == .voiceChat)
        #expect(decide(outputs: ["BluetoothLE"]) == .voiceChat)
        // Also during a route change without outputs.
        #expect(decide(outputs: [], inputs: ["BluetoothHFP"]) == .voiceChat)
    }

    @Test func otherOutputsKeepVoiceChat() {
        #expect(decide(outputs: ["Headphones"]) == .voiceChat)
        #expect(decide(outputs: ["USBAudio"]) == .voiceChat)
        #expect(decide(outputs: ["Speaker", "AirPlay"]) == .voiceChat)
    }

    @Test func withoutOutputsTheModeIsKept() {
        #expect(decide(outputs: []) == nil)
    }
}
