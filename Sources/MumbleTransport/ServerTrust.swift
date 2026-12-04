// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Fingerabdrücke von Zertifikaten (Hash über die DER-Kodierung).
///
/// Format wie im Desktop-Mumble: Großbuchstaben, Bytes durch `:` getrennt.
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

    /// Nur die Hex-Ziffern in Großbuchstaben; Trennzeichen und Leerraum
    /// fallen weg. So passen „ab:cd“, „AB CD“ und „abcd“ zusammen.
    public static func normalized(_ fingerprint: String) -> String {
        String(fingerprint.uppercased().filter { $0.isHexDigit })
    }

    public static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let a = normalized(lhs)
        return !a.isEmpty && a == normalized(rhs)
    }
}

/// Zertifikatskette des Servers, wie sie beim Handshake vorgelegt wurde.
public struct ServerCertificateChain: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    /// DER-kodierte Zertifikate, Server-Zertifikat zuerst.
    public let certificates: [Data]
    /// Ergebnis der Systemprüfung (Vertrauensanker, Hostname, Gültigkeit).
    public let isTrustedBySystem: Bool
    /// Begründung des Systems, wenn es der Kette nicht vertraut.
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

    /// SHA-1 des Server-Zertifikats (so zeigt es Desktop-Mumble bis 1.4).
    public var sha1Fingerprint: String? { leaf.map(CertificateFingerprint.sha1) }

    /// SHA-256 des Server-Zertifikats.
    public var sha256Fingerprint: String? { leaf.map(CertificateFingerprint.sha256) }

    /// Passt einer der Fingerabdrücke (SHA-1 oder SHA-256) zum Server-Zertifikat?
    public func matches(anyOf fingerprints: some Sequence<String>) -> Bool {
        guard let sha1 = sha1Fingerprint, let sha256 = sha256Fingerprint else { return false }
        return fingerprints.contains {
            CertificateFingerprint.matches($0, sha256) || CertificateFingerprint.matches($0, sha1)
        }
    }
}

/// Entscheidet, ob einem Server-Zertifikat vertraut wird.
///
/// Eine Kette, die das System als gültig ansieht, wird immer angenommen
/// (außer bei `.system` gibt es dann nichts zu entscheiden). Für alle
/// anderen Fälle – bei Mumble-Servern meist selbstsignierte Zertifikate –
/// entscheidet die Richtlinie anhand des Fingerabdrucks.
public enum ServerTrustPolicy: Sendable {
    /// Nur Zertifikate, die das System als gültig ansieht.
    case system
    /// Zusätzlich Zertifikate mit einem dieser Fingerabdrücke (SHA-1 oder
    /// SHA-256, Groß-/Kleinschreibung und Trennzeichen egal).
    case pinned(Set<String>)
    /// Der Aufrufer entscheidet, etwa mit einem Dialog. Läuft außerhalb des
    /// Handshake-Threads; der Handshake wartet auf die Antwort.
    case askUser(@Sendable (ServerCertificateChain) async -> Bool)
    /// Jedes Zertifikat annehmen. Nur für Tests.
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

    /// Vertrauen beim ersten Kontakt wie im Desktop-Mumble: Ist für
    /// Host:Port derselbe Fingerabdruck gespeichert, wird ohne Rückfrage
    /// verbunden. Sonst wird `ask` mit dem bisher gespeicherten
    /// Fingerabdruck (nil beim ersten Kontakt) gefragt und eine Zustimmung
    /// gespeichert.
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

/// Gespeicherte Vertrauensentscheidungen pro Host:Port (SHA-256).
public protocol ServerCertificateStore: Sendable {
    func fingerprint(host: String, port: UInt16) -> String?
    func setFingerprint(_ fingerprint: String?, host: String, port: UInt16)
}

/// Ein gespeicherter Server-Fingerabdruck (für die Anzeige in den Einstellungen).
public struct TrustedServerCertificate: Sendable, Equatable, Identifiable {
    public let host: String
    public let port: UInt16
    /// SHA-256 des Server-Zertifikats.
    public let fingerprint: String

    public init(host: String, port: UInt16, fingerprint: String) {
        self.host = host
        self.port = port
        self.fingerprint = fingerprint
    }

    public var id: String { UserDefaultsCertificateStore.entryKey(host: host, port: port) }
}

/// Vertrauensentscheidungen in `UserDefaults`, ein Wörterbuch unter einem
/// Schlüssel: „host:port“ → SHA-256-Fingerabdruck.
public final class UserDefaultsCertificateStore: ServerCertificateStore, @unchecked Sendable {
    // UserDefaults ist threadsicher; das Lesen-Ändern-Schreiben schützt `lock`.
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

    /// Alle gespeicherten Einträge, nach Host und Port sortiert.
    public func allEntries() -> [TrustedServerCertificate] {
        lock.lock()
        let entries = (defaults.dictionary(forKey: key) as? [String: String]) ?? [:]
        lock.unlock()
        return entries.compactMap { entry, fingerprint in
            Self.parseEntryKey(entry).map { TrustedServerCertificate(host: $0.host, port: $0.port, fingerprint: fingerprint) }
        }
        .sorted { ($0.host, $0.port) < ($1.host, $1.port) }
    }

    /// Entfernt alle gespeicherten Entscheidungen.
    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }

    /// Zerlegt „host:port“ bzw. „[v6-adresse]:port“.
    public static func parseEntryKey(_ entry: String) -> (host: String, port: UInt16)? {
        guard let colon = entry.lastIndex(of: ":"), let port = UInt16(entry[entry.index(after: colon)...]) else {
            return nil
        }
        var host = String(entry[..<colon])
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host.isEmpty ? nil : (host, port)
    }
}
