// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Host und Port eines Servers.
public struct ServerAddress: Sendable, Hashable, CustomStringConvertible {
    public static let defaultPort: UInt16 = 64738

    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16 = ServerAddress.defaultPort) {
        self.host = host
        self.port = port
    }

    /// Liest „host“, „host:port“, „[2001:db8::1]:port“, eine nackte
    /// IPv6-Adresse oder eine `mumble://`-Adresse.
    public init?(parsing text: String, defaultPort: UInt16 = ServerAddress.defaultPort) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if rest.lowercased().hasPrefix("mumble://") {
            guard let link = MumbleURL(String(rest)) else { return nil }
            self = link.address
            return
        }
        var port = defaultPort
        let host: Substring
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = rest[rest.index(after: rest.startIndex)..<close]
            rest = rest[rest.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let value = UInt16(rest.dropFirst()) else { return nil }
                port = value
            }
        } else if rest.filter({ $0 == ":" }).count == 1, let colon = rest.firstIndex(of: ":") {
            host = rest[..<colon]
            guard let value = UInt16(rest[rest.index(after: colon)...]) else { return nil }
            port = value
        } else {
            host = rest
        }
        guard port > 0, Self.isPlausibleHost(host) else { return nil }
        self.init(host: String(host), port: port)
    }

    /// Nicht leer, ohne Leerraum, Schrägstriche oder Klammern.
    static func isPlausibleHost(_ host: Substring) -> Bool {
        !host.isEmpty && !host.contains { $0.isWhitespace || "/\\@[]?#".contains($0) }
    }

    /// Für die Anzeige: Port nur, wenn er vom Standard abweicht.
    public var description: String {
        let host = self.host.contains(":") ? "[\(self.host)]" : self.host
        return port == Self.defaultPort ? host : "\(host):\(port)"
    }
}

/// Fehler beim Lesen einer `mumble://`-Adresse.
public enum MumbleURLError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Kein `mumble://`-Link oder kein Host.
    case notMumbleURL
    /// Port außerhalb von 1…65535.
    case invalidPort(Int)

    public var description: String {
        switch self {
        case .notMumbleURL: "Kein gültiger mumble://-Link."
        case .invalidPort(let port): "Ungültiger Port \(port) im mumble://-Link."
        }
    }
}

/// Inhalt einer `mumble://`-Adresse (`mumble://name@host:port/kanal/unterkanal`).
public struct MumbleURL: Sendable, Equatable {
    public var address: ServerAddress
    public var username: String?
    public var password: String?
    /// Kanalpfad unter der Wurzel.
    public var channelPath: [String]

    /// `nil` bei jedem Fehler; Einzelheiten liefert `init(validating:)`.
    public init?(_ string: String) {
        guard let url = try? MumbleURL(validating: string) else { return nil }
        self = url
    }

    /// Liest die Adresse; ein ungültiger Port wird gemeldet, nicht ersetzt.
    public init(validating string: String) throws(MumbleURLError) {
        guard let components = URLComponents(string: string), components.scheme?.lowercased() == "mumble",
              var host = components.host, !host.isEmpty else { throw .notMumbleURL }
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        var port = ServerAddress.defaultPort
        if let explicitPort = components.port {
            guard let valid = UInt16(exactly: explicitPort), valid > 0 else { throw .invalidPort(explicitPort) }
            port = valid
        }
        address = ServerAddress(host: host, port: port)
        username = components.user?.removingPercentEncoding.flatMap { $0.isEmpty ? nil : $0 }
        password = components.password?.removingPercentEncoding.flatMap { $0.isEmpty ? nil : $0 }
        channelPath = components.path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
    }
}

/// Ein Eintrag der Serverliste als Wertetyp. Die App speichert ihn mit
/// SwiftData, das Passwort im Schlüsselbund.
public struct ServerFavorite: Sendable, Equatable, Codable {
    public var name: String
    public var host: String
    public var port: UInt16
    public var username: String
    /// SHA-1 des Client-Zertifikats; `nil` heißt: Standardzertifikat.
    public var certificateHash: String?
    /// Zugriffstoken für Kanäle mit Token-Schutz.
    public var accessTokens: [String]

    public init(name: String = "", host: String = "", port: UInt16 = ServerAddress.defaultPort,
                username: String = "", certificateHash: String? = nil, accessTokens: [String] = []) {
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.certificateHash = certificateHash
        self.accessTokens = accessTokens
    }

    /// Aus einer `mumble://`-Adresse.
    public init(url: MumbleURL) {
        self.init(name: url.address.host, host: url.address.host, port: url.address.port,
                  username: url.username ?? "")
    }

    public var address: ServerAddress { ServerAddress(host: host, port: port) }

    /// Name für die Liste: eigener Name, sonst die Adresse.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? address.description : trimmed
    }

    /// Mit bereinigten Eingaben: Leerraum entfernt, „host:port“ im Feld
    /// Adresse aufgeteilt, leere Token entfernt.
    public func normalized() -> ServerFavorite {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = ServerAddress(parsing: trimmedHost, defaultPort: port) {
            result.host = parsed.host
            result.port = parsed.port
        } else {
            result.host = trimmedHost
        }
        result.certificateHash = certificateHash.flatMap { $0.isEmpty ? nil : $0 }
        result.accessTokens = accessTokens.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return result
    }

    /// Grund, warum der Eintrag nicht gespeichert werden kann; `nil` wenn gültig.
    public var validationError: String? {
        let favorite = normalized()
        if favorite.host.isEmpty { return "Adresse fehlt" }
        if !ServerAddress.isPlausibleHost(Substring(favorite.host)) { return "Adresse ungültig" }
        if favorite.port == 0 { return "Port ungültig" }
        if favorite.username.isEmpty { return "Benutzername fehlt" }
        if favorite.username.count > 128 { return "Benutzername zu lang" }
        return nil
    }

    public var isValid: Bool { validationError == nil }
}
