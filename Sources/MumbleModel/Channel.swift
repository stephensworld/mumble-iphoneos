// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// A channel on the server.
public struct Channel: Sendable, Equatable, Identifiable {
    /// Identifier of the root channel.
    public static let rootID: UInt32 = 0

    public let id: UInt32
    /// Parent channel; `nil` only for the root channel.
    public var parentID: UInt32?
    public var name: String
    /// Description, if the server sent it along (under 128 bytes)
    /// or it was loaded later via `RequestBlob`.
    public var description: String?
    /// SHA-1 of the description if it was too long to be sent along.
    public var descriptionHash: Data?
    public var position: Int32
    public var isTemporary: Bool
    /// Linked channels. Links are symmetric.
    public var links: Set<UInt32>
    /// 0 means: server default.
    public var maxUsers: UInt32
    public var isEnterRestricted: Bool
    public var canEnter: Bool
    /// Permissions of the own user in this channel, if known.
    public var permissions: UInt32?

    public init(
        id: UInt32,
        parentID: UInt32? = nil,
        name: String = "",
        position: Int32 = 0
    ) {
        self.id = id
        self.parentID = parentID
        self.name = name
        self.description = nil
        self.descriptionHash = nil
        self.position = position
        self.isTemporary = false
        self.links = []
        self.maxUsers = 0
        self.isEnterRestricted = false
        self.canEnter = true
        self.permissions = nil
    }

    public var isRoot: Bool { id == Self.rootID }
}
