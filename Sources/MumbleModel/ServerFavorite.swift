// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Host and port of a server.
public struct ServerAddress: Sendable, Hashable, CustomStringConvertible {
    public static let defaultPort: UInt16 = 64738

    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16 = ServerAddress.defaultPort) {
        self.host = host
        self.port = port
    }

    /// Reads "host", "host:port", "[2001:db8::1]:port", a bare
    /// IPv6 address or a `mumble://` address.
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

    /// Not empty, without whitespace, slashes or brackets.
    static func isPlausibleHost(_ host: Substring) -> Bool {
        !host.isEmpty && !host.contains { $0.isWhitespace || "/\\@[]?#".contains($0) }
    }

    /// For display: port only if it differs from the default.
    public var description: String {
        let host = self.host.contains(":") ? "[\(self.host)]" : self.host
        return port == Self.defaultPort ? host : "\(host):\(port)"
    }
}

/// Error while reading a `mumble://` address.
public enum MumbleURLError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    /// Not a `mumble://` link, or no host.
    case notMumbleURL
    /// Port outside of 1…65535.
    case invalidPort(Int)

    public var description: String {
        switch self {
        case .notMumbleURL: String(localized: "Not a valid mumble:// link.", bundle: .module)
        case .invalidPort(let port): String(localized: "Invalid port \(String(port)) in the mumble:// link.", bundle: .module)
        }
    }

    public var errorDescription: String? { description }
}

/// Content of a `mumble://` address (`mumble://name@host:port/channel/subchannel`).
public struct MumbleURL: Sendable, Equatable {
    public var address: ServerAddress
    public var username: String?
    public var password: String?
    /// Channel path below the root.
    public var channelPath: [String]

    /// `nil` on any error; `init(validating:)` provides the details.
    public init?(_ string: String) {
        guard let url = try? MumbleURL(validating: string) else { return nil }
        self = url
    }

    /// Reads the address; an invalid port is reported, not replaced.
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

/// An entry of the server list as a value type. The app stores it with
/// SwiftData, the password in the keychain.
public struct ServerFavorite: Sendable, Equatable, Codable {
    public var name: String
    public var host: String
    public var port: UInt16
    public var username: String
    /// SHA-1 of the client certificate; `nil` means: default certificate.
    public var certificateHash: String?
    /// Access tokens for token-protected channels.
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

    /// From a `mumble://` address.
    public init(url: MumbleURL) {
        self.init(name: url.address.host, host: url.address.host, port: url.address.port,
                  username: url.username ?? "")
    }

    public var address: ServerAddress { ServerAddress(host: host, port: port) }

    /// Name for the list: own name, otherwise the address.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? address.description : trimmed
    }

    /// With cleaned-up input: whitespace removed, "host:port" in the address
    /// field split up, empty tokens removed.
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

    /// Reason why the entry cannot be saved; `nil` if valid.
    public var validationError: String? {
        let favorite = normalized()
        if favorite.host.isEmpty { return String(localized: "Address missing", bundle: .module) }
        if !ServerAddress.isPlausibleHost(Substring(favorite.host)) { return String(localized: "Address invalid", bundle: .module) }
        if favorite.port == 0 { return String(localized: "Port invalid", bundle: .module) }
        if favorite.username.isEmpty { return String(localized: "User name missing", bundle: .module) }
        if favorite.username.count > 128 { return String(localized: "User name too long", bundle: .module) }
        return nil
    }

    public var isValid: Bool { validationError == nil }
}
