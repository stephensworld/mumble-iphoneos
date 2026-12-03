// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import Testing
@testable import MumbleProtocol

@Suite("Versionskodierung")
struct VersionTests {
    @Test func legacyEncoding() {
        #expect(MumbleVersion(1, 2, 4).v1 == 0x0001_0204)
        #expect(MumbleVersion(1, 4, 287).v1 == 0x0001_04FF, "Patch wird auf 255 begrenzt")
        #expect(MumbleVersion(v1: 0x0001_0204) == MumbleVersion(1, 2, 4))
    }

    @Test func v2Encoding() {
        // Werte wie in Mumble src/Version.h: major << 48 | minor << 32 | patch << 16
        #expect(MumbleVersion(1, 5, 0).v2 == 0x0001_0005_0000_0000)
        #expect(MumbleVersion(1, 5, 517).v2 == 0x0001_0005_0205_0000)
        #expect(MumbleVersion(v2: 0x0001_0005_0205_0000) == MumbleVersion(1, 5, 517))
    }

    @Test(arguments: [(1, 2, 4), (1, 3, 0), (1, 4, 287), (1, 5, 517), (2, 0, 65535)])
    func v2RoundTrip(major: Int, minor: Int, patch: Int) {
        let v = MumbleVersion(UInt16(major), UInt16(minor), UInt16(patch))
        #expect(MumbleVersion(v2: v.v2) == v)
    }

    @Test func ordering() {
        #expect(MumbleVersion(1, 4, 287) < MumbleVersion(1, 5, 0))
        #expect(MumbleVersion(1, 5, 0) < MumbleVersion(1, 5, 1))
        #expect(MumbleVersion(1, 10, 0) > MumbleVersion(1, 9, 99))
        #expect(MumbleVersion(1, 5, 517).description == "1.5.517")
    }

    @Test func serverMessagePrefersV2() {
        var msg = MumbleProto_Version()
        msg.versionV1 = MumbleVersion(1, 4, 255).v1
        msg.versionV2 = MumbleVersion(1, 5, 517).v2
        #expect(MumbleVersion(message: msg) == MumbleVersion(1, 5, 517))
    }

    @Test func serverMessageFallsBackToV1AndDefault() {
        var old = MumbleProto_Version()
        old.versionV1 = 0x0001_0204
        #expect(MumbleVersion(message: old) == .v1_2_4)
        #expect(MumbleVersion(message: MumbleProto_Version()) == MumbleVersion(1, 2, 0))
    }

    @Test func clientVersionMessageCarriesBothFormats() throws {
        let msg = MumbleProto_Version.client(release: "Test", os: "iOS", osVersion: "18.0")
        #expect(msg.versionV1 == 0x0001_0500)
        #expect(msg.versionV2 == 0x0001_0005_0000_0000)
        // Über die Leitung und zurück
        let frame = try ControlMessage.version(msg).frame()
        guard case .version(let decoded) = try ControlMessage(frame: frame) else {
            Issue.record("falscher Typ"); return
        }
        #expect(decoded.versionV2 == msg.versionV2)
        #expect(decoded.release == "Test")
    }

    @Test func negotiation() {
        let modern = NegotiatedProtocol(client: .client, server: MumbleVersion(1, 5, 517))
        #expect(modern.usesProtobufUDP)
        #expect(modern.effective == .v1_5_0)
        let legacy = NegotiatedProtocol(client: .client, server: MumbleVersion(1, 4, 287))
        #expect(!legacy.usesProtobufUDP)
    }
}
