// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleClient

@Suite("GAIA packets and hand microphone button")
struct GAIAPacketTests {
    private func packet(_ hex: String) -> GAIAPacket {
        GAIAPacket(GAIAPacket.parseHex(hex)!)!
    }

    @Test func parsesAndBuilds() {
        let ack = packet("00 0A C0 03 07")
        #expect(ack.vendor == 0x000A)
        #expect(ack.command == 0x4003)
        #expect(ack.isAcknowledgement)
        #expect(ack.status == 0x07)
        #expect(ack.event == nil)
        #expect(ack.summary == "GAIA Qualcomm ACK EVENT_NOTIFICATION status IN_PROGRESS")
        #expect(GAIAPacket([0x00, 0x0A, 0x40]) == nil)
        #expect(GAIAPacket.buttonRegistrations.map(\.bytes) == [
            [0x00, 0x0A, 0x40, 0x01, 0x0B],
            [0x00, 0x0A, 0x40, 0x01, 0x06, 0xFF, 0xFF, 0xFF, 0xFF],
        ])
    }

    @Test func acknowledgesEventsOnly() {
        let event = packet("00 0A 40 03 06 E0 00 04 00 00 13 01 02")
        #expect(event.event?.id == 0x06)
        #expect(event.eventAcknowledgement?.bytes == [0x00, 0x0A, 0xC0, 0x03, 0x00])
        #expect(packet("00 0A 80 01 00").eventAcknowledgement == nil)
        #expect(packet("00 0A 40 01 0B").eventAcknowledgement == nil)
    }

    @Test func onePressGivesOneBeginAndOneEnd() {
        var button = HandMicrophoneButton()
        let sequence = [
            "00 0A 40 03 06 E0 00 04 00 00 13 01 10",  // PIO pressed
            "00 0A 40 03 06 E0 00 04 00 00 13 01 10",  // same packet read again
            "00 0A 40 03 0B 40 70",
            "00 0A 40 03 0B 40 3D",
            "00 0A 40 03 0B 40 05",
            "00 0A 40 03 0B 40 3D",
            "00 0A C0 03 07",
            "00 0A 40 03 06 E0 00 00 00 00 13 01 11",  // PIO released
            "00 0A 40 03 0B 40 71",
        ]
        let changes = sequence.compactMap { button.handle(packet($0)) }
        #expect(changes.map { $0.pressed } == [true, false])
        #expect(changes.map { $0.signal } == [.pio, .pio])
        #expect(!button.isPressed)
    }

    @Test func userActionAloneWorks() {
        var button = HandMicrophoneButton()
        #expect(button.handle(packet("00 0A 40 03 0B 40 70"))?.pressed == true)
        #expect(button.handle(packet("00 0A 40 03 0B 40 3D")) == nil)
        #expect(button.handle(packet("00 0A 40 03 0B 40 71"))?.signal == .userAction)
        #expect(!button.isPressed)
    }

    @Test func resetReleases() {
        var button = HandMicrophoneButton()
        button.handle(packet("00 0A 40 03 06 E0 00 04 00 00 13 01 10"))
        #expect(button.isPressed)
        button.reset()
        #expect(!button.isPressed)
        #expect(button.handle(packet("00 0A 40 03 0B 40 71")) == nil)
    }
}
