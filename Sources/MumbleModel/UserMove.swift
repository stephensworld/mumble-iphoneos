// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto

/// Channel permission bits as in the ACL of the server (`ChanACL`).
public struct ChannelPermissions: OptionSet, Sendable, Hashable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let write = ChannelPermissions(rawValue: 0x01)
    public static let traverse = ChannelPermissions(rawValue: 0x02)
    public static let enter = ChannelPermissions(rawValue: 0x04)
    public static let speak = ChannelPermissions(rawValue: 0x08)
    public static let muteDeafen = ChannelPermissions(rawValue: 0x10)
    public static let move = ChannelPermissions(rawValue: 0x20)
    public static let makeChannel = ChannelPermissions(rawValue: 0x40)
    public static let linkChannel = ChannelPermissions(rawValue: 0x80)
    public static let whisper = ChannelPermissions(rawValue: 0x100)
    public static let textMessage = ChannelPermissions(rawValue: 0x200)

    /// Whether moving users is allowed (Write implies all rights).
    public var allowsMove: Bool { contains(.move) || contains(.write) }
}

extension Channel {
    /// Known permissions of the own user; `nil` if the server has not sent them yet.
    public var knownPermissions: ChannelPermissions? { permissions.map(ChannelPermissions.init(rawValue:)) }
}

/// Moving users into other channels.
public enum UserMove {
    /// `UserState` that asks the server to move a user (also the own one).
    public static func message(session: UInt32, to channelID: UInt32) -> MumbleProto_UserState {
        var move = MumbleProto_UserState()
        move.session = session
        move.channelID = channelID
        return move
    }

    /// Whether a `PermissionDenied` answers a move: missing Move or Enter
    /// permission, or the destination is full.
    public static func isMoveDenial(_ denied: MumbleProto_PermissionDenied) -> Bool {
        switch denied.type {
        case .permission:
            let bits = ChannelPermissions(rawValue: denied.permission)
            return bits.contains(.move) || bits.contains(.enter)
        case .channelFull:
            return true
        default:
            return false
        }
    }
}

extension ServerState {
    /// Whether the own user may move `session` into `channelID`, as far as
    /// known: `false` only if the permissions say so, `nil` if unknown.
    /// Moving others needs Move in their current channel; the own user only
    /// needs to be in a different channel.
    public func canMove(_ session: UInt32, to channelID: UInt32) -> Bool? {
        guard let user = users[session], channels[channelID] != nil else { return false }
        if user.channelID == channelID { return false }
        if session == ownSession { return true }
        guard let permissions = channels[user.channelID]?.knownPermissions else { return nil }
        return permissions.allowsMove
    }
}
