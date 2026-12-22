// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto
import MumbleProtocol
import Testing
@testable import MumbleModel

@Suite("Moving users")
struct UserMoveTests {
    private func loggedIn() -> ServerState {
        var state = ServerState()
        state.apply(basicLogin)
        return state
    }

    private func permissions(_ channelID: UInt32, _ bits: UInt32) -> ControlMessage {
        var query = MumbleProto_PermissionQuery()
        query.channelID = channelID
        query.permissions = bits
        return .permissionQuery(query)
    }

    @Test func messageCarriesSessionAndChannel() throws {
        let message = UserMove.message(session: 7, to: 3)
        #expect(message.session == 7)
        #expect(message.channelID == 3)
        #expect(!message.hasName && !message.hasSelfMute && !message.hasUserID)
        let decoded = try MumbleProto_UserState(serializedBytes: try message.serializedBytes() as [UInt8])
        #expect(decoded == message)
    }

    @Test func permissionBits() {
        #expect(ChannelPermissions.move.rawValue == 0x20)
        #expect(ChannelPermissions(rawValue: 0x20).allowsMove)
        #expect(ChannelPermissions(rawValue: 0x01).allowsMove, "Write implies all rights")
        #expect(!ChannelPermissions(rawValue: 0x0E).allowsMove)
    }

    @Test func moveNeedsMoveInSourceChannel() {
        var state = loggedIn()
        #expect(state.canMove(7, to: 2) == nil, "unknown permissions")
        state.apply(permissions(1, 0x0E))
        #expect(state.canMove(7, to: 2) == false)
        state.apply(permissions(1, 0x2E))
        #expect(state.canMove(7, to: 2) == true)
    }

    @Test func ownUserAndSameChannel() {
        var state = loggedIn()
        #expect(state.canMove(5, to: 1) == nil, "own user, destination permissions unknown")
        state.apply(permissions(1, 0x04))
        #expect(state.canMove(5, to: 1) == true, "own user with Enter")
        state.apply(permissions(1, 0x02))
        #expect(state.canMove(5, to: 1) == false, "own user without Enter")
        state.apply(permissions(1, 0x20))
        #expect(state.canMove(5, to: 1) == true, "Move suffices")
        #expect(state.canMove(5, to: 0) == false, "already there")
        #expect(state.canMove(7, to: 1) == false, "already there")
        #expect(state.canMove(7, to: 99) == false, "unknown channel")
        #expect(state.canMove(42, to: 1) == false, "unknown user")
    }

    @Test func recognisesMoveDenials() {
        var denied = MumbleProto_PermissionDenied()
        denied.type = .permission
        denied.permission = 0x20
        #expect(UserMove.isMoveDenial(denied))
        denied.permission = 0x04
        #expect(UserMove.isMoveDenial(denied), "Enter in the destination")
        denied.permission = 0x200
        #expect(!UserMove.isMoveDenial(denied), "text message")
        var full = MumbleProto_PermissionDenied()
        full.type = .channelFull
        #expect(UserMove.isMoveDenial(full))
        var other = MumbleProto_PermissionDenied()
        other.type = .textTooLong
        #expect(!UserMove.isMoveDenial(other))
    }
}
