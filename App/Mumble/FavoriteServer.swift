// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleKit
import SwiftData

/// Eintrag der Serverliste, gespeichert mit SwiftData. Das Passwort liegt
/// im Schlüsselbund unter der Kennung `id`.
@Model
final class FavoriteServer {
    @Attribute(.unique) var id: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
    /// SHA-1 des Client-Zertifikats; `nil` heißt Standardzertifikat.
    var certificateHash: String? = nil
    /// Zugriffstoken, durch Zeilenumbrüche getrennt.
    var accessTokens: String
    var createdAt: Date
    var lastConnectedAt: Date? = nil

    init(_ favorite: ServerFavorite) {
        id = UUID()
        name = ""
        host = ""
        port = Int(ServerAddress.defaultPort)
        username = ""
        accessTokens = ""
        createdAt = .now
        update(from: favorite)
    }

    /// Als Wertetyp, etwa zum Bearbeiten und Verbinden.
    var value: ServerFavorite {
        ServerFavorite(name: name, host: host, port: UInt16(clamping: port), username: username,
                       certificateHash: certificateHash,
                       accessTokens: accessTokens.split(separator: "\n").map(String.init))
    }

    func update(from favorite: ServerFavorite) {
        let favorite = favorite.normalized()
        name = favorite.name
        host = favorite.host
        port = Int(favorite.port)
        username = favorite.username
        certificateHash = favorite.certificateHash
        accessTokens = favorite.accessTokens.joined(separator: "\n")
    }

    var address: ServerAddress { value.address }
    var displayName: String { value.displayName }

    /// Passwort des Servers aus dem Schlüsselbund.
    func loadPassword() -> String? {
        KeychainPasswordStore().password(for: id.uuidString)
    }

    /// Setzt oder löscht (leer) das Passwort im Schlüsselbund.
    func storePassword(_ password: String?) throws {
        try KeychainPasswordStore().setPassword(password, for: id.uuidString)
    }
}
