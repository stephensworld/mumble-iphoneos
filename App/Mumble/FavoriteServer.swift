// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleKit
import SwiftData

/// Entry of the server list, stored with SwiftData. The password is kept
/// in the keychain under the identifier `id`.
@Model
final class FavoriteServer {
    @Attribute(.unique) var id: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
    /// SHA-1 of the client certificate; `nil` means the default certificate.
    var certificateHash: String? = nil
    /// Access tokens, separated by line breaks.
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

    /// As a value type, e.g. for editing and connecting.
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

    /// Password of the server from the keychain.
    func loadPassword() -> String? {
        KeychainPasswordStore().password(for: id.uuidString)
    }

    /// Sets or deletes (empty) the password in the keychain.
    func storePassword(_ password: String?) throws {
        try KeychainPasswordStore().setPassword(password, for: id.uuidString)
    }
}
