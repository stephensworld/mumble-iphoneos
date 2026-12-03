// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Ein Kanal auf dem Server.
public struct Channel: Sendable, Equatable, Identifiable {
    /// Kennung des Wurzelkanals.
    public static let rootID: UInt32 = 0

    public let id: UInt32
    /// Elternkanal; `nil` nur beim Wurzelkanal.
    public var parentID: UInt32?
    public var name: String
    /// Beschreibung, sofern der Server sie mitgeschickt hat (unter 128 Byte)
    /// oder sie per `RequestBlob` nachgeladen wurde.
    public var description: String?
    /// SHA-1 der Beschreibung, wenn sie zu lang zum Mitsenden war.
    public var descriptionHash: Data?
    public var position: Int32
    public var isTemporary: Bool
    /// Verknüpfte Kanäle. Verknüpfungen sind symmetrisch.
    public var links: Set<UInt32>
    /// 0 bedeutet: Servervorgabe.
    public var maxUsers: UInt32
    public var isEnterRestricted: Bool
    public var canEnter: Bool
    /// Rechte des eigenen Benutzers in diesem Kanal, sofern bekannt.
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
