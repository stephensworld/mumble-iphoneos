// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Fingerprints of certificates (hash over the DER encoding).
///
/// Format as in desktop Mumble: uppercase letters, bytes separated by `:`.
public enum CertificateFingerprint {
    public static func sha1(_ der: Data) -> String {
        format(Array(Insecure.SHA1.hash(data: der)))
    }

    public static func sha256(_ der: Data) -> String {
        format(Array(SHA256.hash(data: der)))
    }

    public static func format(_ bytes: [UInt8]) -> String {
        bytes.map { byte in
            let hex = String(byte, radix: 16, uppercase: true)
            return hex.count == 1 ? "0" + hex : hex
        }.joined(separator: ":")
    }

    /// Only the hex digits in uppercase; separators and whitespace are
    /// dropped. This way "ab:cd", "AB CD" and "abcd" match.
    public static func normalized(_ fingerprint: String) -> String {
        String(fingerprint.uppercased().filter { $0.isHexDigit })
    }

    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(lhs)
        return !a.isEmpty && a == normalized(rhs)
    }
}

/// Certificate chain of the server as presented during the handshake.
public struct ServerCertificateChain: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    /// DER-encoded certificates, server certificate first.
    public let certificates: [Data]
    /// Result of the system check (trust anchor, host name, validity).
    public let isTrustedBySystem: Bool
    /// Reason given by the system if it does not trust the chain.
    public let systemTrustError: String?

    public init(host: String, port: UInt16, certificates: [Data],
                isTrustedBySystem: Bool, systemTrustError: String? = nil) {
        self.host = host
        self.port = port
        self.certificates = certificates
        self.isTrustedBySystem = isTrustedBySystem
        self.systemTrustError = systemTrustError
    }

    public var leaf: Data? { certificates.first }

    /// SHA-1 of the server certificate (as desktop Mumble shows it up to 1.4).
    public var sha1Fingerprint: String? { leaf.map(CertificateFingerprint.sha1) }

    /// SHA-256 of the server certificate.
    public var sha256Fingerprint: String? { leaf.map(CertificateFingerprint.sha256) }

    /// Does one of the fingerprints (SHA-1 or SHA-256) match the server certificate?
    public func matches(anyOf fingerprints: some Sequence<String>) -> Bool {
        guard let sha1 = sha1Fingerprint, let sha256 = sha256Fingerprint else { return false }
        return fingerprints.contains {
            CertificateFingerprint.matches($0, sha256) || CertificateFingerprint.matches($0, sha1)
        }
    }
}

/// Decides whether a server certificate is trusted.
///
/// A chain the system considers valid is always accepted
/// (apart from `.system` there is nothing to decide then). For all
/// other cases – with Mumble servers mostly self-signed certificates –
/// the policy decides based on the fingerprint.
public enum ServerTrustPolicy: Sendable {
    /// Only certificates the system considers valid.
    case system
    /// Additionally certificates with one of these fingerprints (SHA-1 or
    /// SHA-256, case and separators do not matter).
    case pinned(Set<String>)
    /// The caller decides, e.g. with a dialog. Runs outside the handshake
    /// thread; the handshake waits for the answer.
    case askUser(@Sendable (ServerCertificateChain) async -> Bool)
    /// Accept any certificate. Tests only.
    case acceptAny

    public func evaluate(_ chain: ServerCertificateChain) async -> Bool {
        switch self {
        case .acceptAny:
            return true
        case .system:
            return chain.isTrustedBySystem
        case .pinned(let fingerprints):
            return chain.isTrustedBySystem || chain.matches(anyOf: fingerprints)
        case .askUser(let ask):
            if chain.isTrustedBySystem { return true }
            return await ask(chain)
        }
    }

    /// Trust on first use as in desktop Mumble: if the same fingerprint is
    /// stored for host:port, the connection proceeds without asking.
    /// Otherwise `ask` is called with the previously stored fingerprint
    /// (nil on first contact), and an approval is stored.
    public static func trustOnFirstUse(
        store: any ServerCertificateStore,
        ask: @escaping @Sendable (_ chain: ServerCertificateChain, _ previousFingerprint: String?) async -> Bool
    ) -> ServerTrustPolicy {
        .askUser { chain in
            guard let fingerprint = chain.sha256Fingerprint else { return false }
            let stored = store.fingerprint(host: chain.host, port: chain.port)
            if let stored, CertificateFingerprint.matches(stored, fingerprint) { return true }
            guard await ask(chain, stored) else { return false }
            store.setFingerprint(fingerprint, host: chain.host, port: chain.port)
            return true
        }
    }
}

/// Stored trust decisions per host:port (SHA-256).
public protocol ServerCertificateStore: Sendable {
    func fingerprint(host: String, port: UInt16) -> String?
    func setFingerprint(_ fingerprint: String?, host: String, port: UInt16)
}

/// A stored server fingerprint (for display in the settings).
public struct TrustedServerCertificate: Sendable, Equatable, Identifiable {
    public let host: String
    public let port: UInt16
    /// SHA-256 of the server certificate.
    public let fingerprint: String

    public init(host: String, port: UInt16, fingerprint: String) {
        self.host = host
        self.port = port
        self.fingerprint = fingerprint
    }

    public var id: String { UserDefaultsCertificateStore.entryKey(host: host, port: port) }
}

/// Trust decisions in `UserDefaults`, one dictionary under one key:
/// "host:port" → SHA-256 fingerprint.
public final class UserDefaultsCertificateStore: ServerCertificateStore, @unchecked Sendable {
    // UserDefaults is thread-safe; `lock` protects read-modify-write.
    private let defaults: UserDefaults
    private let key: String
    private let lock = NSLock()

    public static let defaultKey = "MumbleTrustedServerCertificates"

    public init(defaults: UserDefaults = .standard, key: String = UserDefaultsCertificateStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    public static func entryKey(host: String, port: UInt16) -> String {
        let host = host.lowercased()
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public func fingerprint(host: String, port: UInt16) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let entries = defaults.dictionary(forKey: key) as? [String: String]
        return entries?[Self.entryKey(host: host, port: port)]
    }

    public func setFingerprint(_ fingerprint: String?, host: String, port: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        var entries = (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
        entries[Self.entryKey(host: host, port: port)] = fingerprint
        defaults.set(entries, forKey: key)
    }

    /// All stored entries, sorted by host and port.
    public func allEntries() -> [TrustedServerCertificate] {
        lock.lock()
        let entries = (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
        lock.unlock()
        return entries.compactMap { entry, fingerprint in
            Self.parseEntryKey(entry).map { TrustedServerCertificate(host: $0.host, port: $0.port, fingerprint: fingerprint) }
        }
        .sorted { ($0.host, $0.port) < ($1.host, $1.port) }
    }

    /// Removes all stored decisions.
    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }

    /// Splits "host:port" or "[v6-address]:port".
    public static func parseEntryKey(_ entry: String) -> (host: String, port: UInt16)? {
        guard let colon = entry.lastIndex(of: ":"), let port = UInt16(entry[entry.index(after: colon)...]) else {
            return nil
        }
        var host = String(entry[..<colon])
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host.isEmpty ? nil : (host, port)
    }
}
