// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import MumbleModel

@Suite("Server list: addresses and favorites")
struct ServerFavoriteTests {
    @Test func addressParsing() {
        #expect(ServerAddress(parsing: "mumble.example.org") == ServerAddress(host: "mumble.example.org", port: 64738))
        #expect(ServerAddress(parsing: " stwo.biz:8085 ") == ServerAddress(host: "stwo.biz", port: 8085))
        #expect(ServerAddress(parsing: "[2001:db8::1]:1234") == ServerAddress(host: "2001:db8::1", port: 1234))
        #expect(ServerAddress(parsing: "[2001:db8::1]") == ServerAddress(host: "2001:db8::1", port: 64738))
        #expect(ServerAddress(parsing: "2001:db8::1") == ServerAddress(host: "2001:db8::1", port: 64738))
        #expect(ServerAddress(parsing: "host", defaultPort: 100)?.port == 100)
        #expect(ServerAddress(parsing: "") == nil)
        #expect(ServerAddress(parsing: "host:0") == nil)
        #expect(ServerAddress(parsing: "host:99999") == nil)
        #expect(ServerAddress(parsing: "ho st") == nil)
        #expect(ServerAddress(parsing: "[::1") == nil)
    }

    @Test func addressDescription() {
        #expect(ServerAddress(host: "a.b").description == "a.b")
        #expect(ServerAddress(host: "a.b", port: 1).description == "a.b:1")
        #expect(ServerAddress(host: "::1", port: 2).description == "[::1]:2")
    }

    @Test func mumbleURL() throws {
        let url = try #require(MumbleURL("mumble://DL4STE:geheim@stwo.biz:8085/Relais/Technik%20Ecke?version=1.2.0"))
        #expect(url.address == ServerAddress(host: "stwo.biz", port: 8085))
        #expect(url.username == "DL4STE")
        #expect(url.password == "geheim")
        #expect(url.channelPath == ["Relais", "Technik Ecke"])
        #expect(MumbleURL("mumble://[::1]")?.address == ServerAddress(host: "::1"))
        #expect(MumbleURL("https://stwo.biz") == nil)
        #expect(ServerAddress(parsing: "mumble://a.b:5") == ServerAddress(host: "a.b", port: 5))

        let favorite = ServerFavorite(url: url)
        #expect(favorite.username == "DL4STE")
        #expect(favorite.port == 8085)
    }

    @Test func invalidPortInLinkIsReported() throws {
        // Previously replaced silently by 64738.
        #expect(throws: MumbleURLError.invalidPort(70000)) { try MumbleURL(validating: "mumble://a.b:70000") }
        #expect(throws: MumbleURLError.invalidPort(0)) { try MumbleURL(validating: "mumble://a.b:0") }
        #expect(throws: MumbleURLError.notMumbleURL) { try MumbleURL(validating: "https://a.b") }
        #expect(MumbleURL("mumble://a.b:70000") == nil)
        #expect(ServerAddress(parsing: "mumble://a.b:70000") == nil)
        #expect(try MumbleURL(validating: "mumble://a.b:65535").address.port == 65535)
        #expect(try MumbleURL(validating: "mumble://a.b").address.port == ServerAddress.defaultPort)
        #expect(MumbleURLError.invalidPort(70000).description.contains("70000"))
    }

    @Test func normalizationAndValidation() {
        var favorite = ServerFavorite(name: "  ", host: " stwo.biz:8085 ", username: " DL4STE ",
                                      certificateHash: "", accessTokens: [" a ", "", "b"])
        #expect(favorite.isValid)
        let normalized = favorite.normalized()
        #expect(normalized.host == "stwo.biz")
        #expect(normalized.port == 8085)
        #expect(normalized.username == "DL4STE")
        #expect(normalized.certificateHash == nil)
        #expect(normalized.accessTokens == ["a", "b"])
        #expect(normalized.displayName == "stwo.biz:8085")

        favorite.name = "Ortsverband"
        #expect(favorite.displayName == "Ortsverband")

        #expect(matchesLocalized(ServerFavorite(host: "", username: "x").validationError, en: "Address missing", de: "Adresse fehlt"))
        #expect(matchesLocalized(ServerFavorite(host: "a b", username: "x").validationError, en: "Address invalid", de: "Adresse ungültig"))
        #expect(matchesLocalized(ServerFavorite(host: "a.b", username: " ").validationError, en: "User name missing", de: "Benutzername fehlt"))
        #expect(matchesLocalized(ServerFavorite(host: "a.b", port: 0, username: "x").validationError, en: "Port invalid", de: "Port ungültig"))
    }

    @Test func codableRoundTrip() throws {
        let favorite = ServerFavorite(name: "OV", host: "a.b", port: 1, username: "u", certificateHash: "ab", accessTokens: ["t"])
        let data = try JSONEncoder().encode(favorite)
        #expect(try JSONDecoder().decode(ServerFavorite.self, from: data) == favorite)
    }
}
