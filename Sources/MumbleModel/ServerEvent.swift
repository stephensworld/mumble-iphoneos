// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProto
import MumbleProtocol

/// Eine empfangene Textnachricht.
public struct ReceivedTextMessage: Sendable, Equatable {
    /// Sitzung des Absenders; `nil` bei Nachrichten des Servers.
    public var actor: UInt32?
    public var targetSessions: [UInt32]
    public var targetChannels: [UInt32]
    public var targetTrees: [UInt32]
    public var message: String
}

/// Änderung am Server-Zustand, ausgelöst durch eine Control-Nachricht.
public enum ServerEvent: Sendable, Equatable {
    case serverVersion(MumbleVersion, release: String?)
    case rejected(MumbleProto_Reject.RejectType?, reason: String?)
    case synchronized(ownSession: UInt32)
    case serverConfigChanged

    case channelAdded(UInt32)
    case channelChanged(UInt32)
    case channelMoved(UInt32, from: UInt32?, to: UInt32)
    case channelLinksChanged(UInt32)
    case channelRemoved(UInt32)
    case permissionsChanged(channel: UInt32?)

    case userJoined(UInt32)
    case userChanged(UInt32)
    case userMoved(UInt32, from: UInt32, to: UInt32, actor: UInt32?)
    case userLeft(UInt32, actor: UInt32?, reason: String?, banned: Bool)
    /// Der eigene Benutzer wurde entfernt (gekickt oder gebannt).
    case ownUserRemoved(actor: UInt32?, reason: String?, banned: Bool)

    /// Beginn oder Ende einer Übertragung eines Benutzers.
    case talkingChanged(UInt32, isTalking: Bool)

    case textMessage(ReceivedTextMessage)
    case permissionDenied(MumbleProto_PermissionDenied)
}
