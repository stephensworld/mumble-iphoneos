// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// A connected user, identified by the session number.
public struct User: Sendable, Equatable, Identifiable {
    public let session: UInt32
    public var id: UInt32 { session }

    public var name: String
    /// Identifier of the registered user; `nil` for unregistered users.
    public var userID: UInt32?
    public var channelID: UInt32

    public var isMuted: Bool
    public var isDeafened: Bool
    public var isSuppressed: Bool
    public var isSelfMuted: Bool
    public var isSelfDeafened: Bool
    public var isPrioritySpeaker: Bool
    public var isRecording: Bool

    public var comment: String?
    public var commentHash: Data?
    public var texture: Data?
    public var textureHash: Data?
    /// Hash of the client certificate (SHA-1, hexadecimal).
    public var certificateHash: String?
    /// Channels the user listens to without being in them.
    public var listeningChannels: Set<UInt32>
    /// Currently talking (from the voice channel, not reported by the server).
    public var isTalking: Bool
    /// Context of the ongoing transmission (0 normal, 1 shout, 2 whisper,
    /// 3 listening); only valid while `isTalking` is set.
    public var talkContext: UInt32

    public init(session: UInt32, name: String, channelID: UInt32 = Channel.rootID) {
        self.session = session
        self.name = name
        self.userID = nil
        self.channelID = channelID
        self.isMuted = false
        self.isDeafened = false
        self.isSuppressed = false
        self.isSelfMuted = false
        self.isSelfDeafened = false
        self.isPrioritySpeaker = false
        self.isRecording = false
        self.comment = nil
        self.commentHash = nil
        self.texture = nil
        self.textureHash = nil
        self.certificateHash = nil
        self.listeningChannels = []
        self.isTalking = false
        self.talkContext = 0
    }

    public var isRegistered: Bool { userID != nil }
}
