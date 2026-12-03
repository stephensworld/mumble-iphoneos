// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import Testing
@testable import MumbleProtocol

@Suite("Control-Nachrichten")
struct ControlMessageTests {
    @Test func allTypesHaveConsecutiveIDs() {
        #expect(MessageType.allCases.count == 27)
        for (index, type) in MessageType.allCases.enumerated() {
            #expect(Int(type.rawValue) == index)
        }
        #expect(MessageType.pluginDataTransmission.rawValue == 26)
        #expect(MessageType.acl.description == "ACL")
    }

    @Test(arguments: MessageType.allCases)
    func emptyMessageOfEveryTypeDecodes(type: MessageType) throws {
        // Leere Nutzlast ist für jeden Typ gültiges Protobuf (Pflichtfelder
        // werden beim Lesen nicht erzwungen).
        let message = try ControlMessage(frame: ControlFrame(type: type, payload: []))
        #expect(message.type == type)
    }

    @Test func userStateRoundTrip() throws {
        var state = MumbleProto_UserState()
        state.session = 42
        state.name = "DL4STE"
        state.channelID = 3
        state.selfMute = true
        let wire = try ControlMessage.userState(state).encoded()
        #expect(wire[0] == 0 && wire[1] == 9)

        var decoder = ControlFrameDecoder()
        let frames = try decoder.feed(wire)
        guard case .userState(let decoded) = try ControlMessage(frame: frames[0]) else {
            Issue.record("falscher Typ"); return
        }
        #expect(decoded == state)
    }

    @Test func udpTunnelCarriesRawBytes() throws {
        let packet: [UInt8] = [0x20, 0x01, 0x02, 0xFF]
        let frame = try ControlMessage.udpTunnel(packet).frame()
        #expect(frame == ControlFrame(type: .udpTunnel, payload: packet))
        guard case .udpTunnel(let back) = try ControlMessage(frame: frame) else {
            Issue.record("falscher Typ"); return
        }
        #expect(back == packet)
    }

    @Test func unknownTypeIsPreserved() throws {
        let frame = ControlFrame(rawType: 4711, payload: [1, 2, 3])
        let message = try ControlMessage(frame: frame)
        guard case .unknown(let raw, let payload) = message else {
            Issue.record("erwartet .unknown"); return
        }
        #expect(raw == 4711 && payload == [1, 2, 3])
        #expect(message.type == nil)
        #expect(try message.frame() == frame)
    }

    @Test func malformedPayloadThrows() {
        // Feld 1 als Varint angekündigt, aber Daten fehlen.
        let frame = ControlFrame(type: .userState, payload: [0x08])
        #expect(throws: ControlMessageError.self) { try ControlMessage(frame: frame) }
    }

    @Test func missingRequiredFieldFailsOnSend() {
        // ChannelRemove.channel_id ist Pflichtfeld (proto2).
        #expect(throws: ControlMessageError.self) {
            try ControlMessage.channelRemove(MumbleProto_ChannelRemove()).frame()
        }
    }
}
