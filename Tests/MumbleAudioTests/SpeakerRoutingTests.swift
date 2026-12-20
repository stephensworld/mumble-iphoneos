// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleAudio

@Suite("Speaker routing")
struct SpeakerRoutingTests {
    private func decide(prefer: Bool = true, _ outputs: [SpeakerRouting.Output], overridden: Bool = false,
                        canOverride: Bool = true, newDevice: Bool = false) -> SpeakerRouting {
        SpeakerRouting.decide(preferSpeaker: prefer, outputs: outputs, isOverridden: overridden,
                              canOverride: canOverride, newDeviceAvailable: newDevice)
    }

    @Test func portTypes() {
        #expect(SpeakerRouting.Output(portType: "Receiver") == .receiver)
        #expect(SpeakerRouting.Output(portType: "Speaker") == .speaker)
        #expect(SpeakerRouting.Output(portType: "BluetoothHFP") == .external)
        #expect(SpeakerRouting.Output(portType: "BluetoothA2DPOutput") == .external)
        #expect(SpeakerRouting.Output(portType: "Headphones") == .external)
        #expect(SpeakerRouting.Output(portType: "AirPlay") == .external)
    }

    @Test func receiverIsForcedToSpeaker() {
        #expect(decide([.receiver]) == .forceSpeaker)
        // Also when iOS dropped our override (route change back to receiver).
        #expect(decide([.receiver], overridden: true) == .forceSpeaker)
    }

    @Test func speakerAlreadyIsLeftAlone() {
        // E.g. the route change caused by the override itself: no loop.
        #expect(decide([.speaker]) == .keep)
        #expect(decide([.speaker], overridden: true) == .keep)
        // iPad: no receiver at all.
        #expect(decide([.speaker], overridden: false, newDevice: true) == .keep)
    }

    @Test func externalRoutesAreNeverOverridden() {
        #expect(decide([.external]) == .keep)
        #expect(decide([.external], overridden: true) == .clearOverride)
        #expect(decide([.receiver, .external]) == .keep)
    }

    @Test func newDeviceMayTakeOverFromOverride() {
        #expect(decide([.speaker], overridden: true, newDevice: true) == .clearOverride)
    }

    @Test func settingOffRemovesOnlyOurOverride() {
        #expect(decide(prefer: false, [.receiver]) == .keep)
        #expect(decide(prefer: false, [.speaker]) == .keep)
        #expect(decide(prefer: false, [.speaker], overridden: true) == .clearOverride)
    }

    @Test func noOverrideOutsidePlayAndRecord() {
        #expect(decide([.receiver], canOverride: false) == .keep)
        #expect(decide(prefer: false, [.speaker], overridden: true, canOverride: false) == .keep)
        #expect(decide([]) == .keep)
    }
}
