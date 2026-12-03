// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Ein verbundener Benutzer, identifiziert über die Sitzungsnummer.
public struct User: Sendable, Equatable, Identifiable {
    public let session: UInt32
    public var id: UInt32 { session }

    public var name: String
    /// Kennung des registrierten Benutzers; `nil` bei nicht registrierten.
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
    /// Hash des Client-Zertifikats (SHA-1, hexadezimal).
    public var certificateHash: String?
    /// Kanäle, denen der Benutzer zuhört, ohne darin zu sein.
    public var listeningChannels: Set<UInt32>
    /// Spricht gerade (aus dem Sprachkanal, nicht vom Server gemeldet).
    public var isTalking: Bool
    /// Kontext der laufenden Übertragung (0 normal, 1 Rufen, 2 Flüstern,
    /// 3 Zuhören); nur gültig, solange `isTalking` gesetzt ist.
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
