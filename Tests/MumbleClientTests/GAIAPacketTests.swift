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

    @Test func registrationAnswers() {
        let ok = packet("00 0A C0 01 00 0B").registrationAcknowledgement
        #expect(ok?.status == 0x00)
        #expect(ok?.event == GAIAPacket.Event.userAction)
        let failed = packet("00 0A C0 01 05").registrationAcknowledgement
        #expect(failed?.status == 0x05)
        #expect(failed?.event == nil)
        #expect(packet("00 0A C0 03 00").registrationAcknowledgement == nil)
        #expect(packet("00 0A 40 01 0B").registrationAcknowledgement == nil)
        #expect(GAIAPacket.eventName(0x06) == "PIO")
        #expect(GAIAPacket.statusName(0x05) == "INVALID_PARAMETER")
        #expect(GAIAPacket.probe.map(\.bytes) == [[0x00, 0x0A, 0x03, 0x00], [0x00, 0x0A, 0x03, 0x04]])
    }

    /// Reads as observed on the test screen: each read returns the next
    /// queued packet, then the last one again.
    @Test func readerPassesNewPacketsOnly() {
        var reader = GAIAResponseReader()
        func read(_ hex: String) -> GAIAPacket? { reader.accept(GAIAPacket.parseHex(hex)!) }
        #expect(reader.accept([UInt8]()) == nil)
        reader.expectAnswer()
        #expect(read("00 0A C0 01 00 0B")?.registrationAcknowledgement?.event == 0x0B)
        #expect(read("00 0A C0 01 00 0B") == nil)
        #expect(read("00 0A 40 03 06 E0 00 04 00 00 13 01 10")?.event?.id == 0x06)
        #expect(read("00 0A 40 03 06 E0 00 04 00 00 13 01 10") == nil)
        #expect(read("00 0A 40 03 0B 40 70")?.event?.id == 0x0B)
        #expect(read("00 0A 40 03 06 E0 00 00 00 00 13 01 11") != nil)
    }

    @Test func readerAcceptsRepeatedAnswerAfterCommandOnly() {
        var reader = GAIAResponseReader()
        let ack: [UInt8] = [0x00, 0x0A, 0xC0, 0x01, 0x00]
        #expect(reader.accept(ack) != nil)
        #expect(reader.accept(ack) == nil)
        reader.expectAnswer()
        #expect(reader.accept(ack) != nil)
        #expect(reader.accept(ack) == nil)
        // A repeated event stays a repeat even after a command.
        let event: [UInt8] = [0x00, 0x0A, 0x40, 0x03, 0x0B, 0x40, 0x70]
        #expect(reader.accept(event) != nil)
        reader.expectAnswer()
        #expect(reader.accept(event) == nil)
    }
}
