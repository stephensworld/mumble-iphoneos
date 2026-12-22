// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import Testing
@testable import MumbleModel

@Suite("Permission denial texts")
struct PermissionDenialTests {
    private func loggedIn() -> ServerState {
        var state = ServerState()
        state.apply(basicLogin)
        return state
    }

    @Test func missingPermissionNamesPermissionAndChannel() {
        var denied = MumbleProto_PermissionDenied()
        denied.type = .permission
        denied.permission = 0x20
        denied.channelID = 1
        let text = PermissionDenial.describe(denied, in: loggedIn())
        #expect(matchesLocalized(text, en: "No “Move” permission in Relais", de: "Keine Berechtigung „Verschieben“ in Relais"))
        #expect(!text.contains("permission)"))
    }

    @Test func unknownChannelIsLeftOut() {
        var denied = MumbleProto_PermissionDenied()
        denied.type = .permission
        denied.permission = 0x04
        denied.channelID = 99
        #expect(matchesLocalized(PermissionDenial.describe(denied, in: loggedIn()),
                                 en: "No “Enter” permission", de: "Keine Berechtigung „Betreten“"))
    }

    @Test func fullChannel() {
        var denied = MumbleProto_PermissionDenied()
        denied.type = .channelFull
        denied.channelID = 2
        #expect(matchesLocalized(PermissionDenial.describe(denied, in: loggedIn()),
                                 en: "Channel Ortsverband is full", de: "Kanal Ortsverband ist voll"))
    }

    @Test func serverReasonWins() {
        var denied = MumbleProto_PermissionDenied()
        denied.type = .text
        denied.reason = "Only on weekends"
        #expect(PermissionDenial.describe(denied, in: loggedIn()) == "Only on weekends")
        denied.reason = "  "
        #expect(matchesLocalized(PermissionDenial.describe(denied, in: loggedIn()),
                                 en: "Denied by the server", de: "Vom Server abgelehnt"))
    }

    @Test func unknownPermissionBitsAsHex() {
        #expect(PermissionDenial.permissionName(0x4000_0000) == "0x40000000")
    }
}
