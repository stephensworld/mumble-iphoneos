// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(Security)
import Foundation
import MumbleTransport
import Security

/// Fehler einer Schlüsselbund-Funktion mit dem Statuscode des Systems.
public struct KeychainError: Error, Sendable, Equatable, CustomStringConvertible {
    public let status: OSStatus

    public init(_ status: OSStatus) {
        self.status = status
    }

    public var description: String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "Schlüsselbund-Fehler \(status)"
    }
}

/// Eine Client-Identität (Zertifikat und privater Schlüssel) im Schlüsselbund.
public struct StoredIdentity: Sendable, Identifiable, Equatable {
    public let info: CertificateInfo
    public let identity: TLSClientIdentity

    /// SHA-1 des Zertifikats, hexadezimal in Kleinbuchstaben.
    public var id: String { info.hashIdentifier }

    public static func == (lhs: StoredIdentity, rhs: StoredIdentity) -> Bool {
        lhs.info == rhs.info
    }
}

/// Client-Identitäten im Schlüsselbund der App: auflisten, erzeugen,
/// importieren, exportieren, löschen.
///
/// Schlüssel und Zertifikat werden als getrennte Einträge abgelegt; das
/// System führt sie über den Hash des öffentlichen Schlüssels zu einer
/// `SecIdentity` zusammen. Die Einträge sind nach dem ersten Entsperren
/// lesbar (für Verbindungen im Hintergrund) und verlassen das Gerät nicht.
public enum IdentityKeychain {
    private static var accessibility: CFString { kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }

    /// Alle Identitäten, nach Name sortiert.
    public static func all() throws -> [StoredIdentity] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainError(status) }
        let references = (result as? [AnyObject]) ?? []
        return references.compactMap { reference -> StoredIdentity? in
            guard CFGetTypeID(reference) == SecIdentityGetTypeID() else { return nil }
            return stored(reference as! SecIdentity)
        }
        .sorted { lhs, rhs in
            let order = lhs.info.displayName.localizedStandardCompare(rhs.info.displayName)
            return order == .orderedSame ? lhs.info.notBefore < rhs.info.notBefore : order == .orderedAscending
        }
    }

    /// Identität mit diesem SHA-1-Hash (Trennzeichen und Schreibweise egal).
    public static func identity(hash: String) throws -> StoredIdentity? {
        try all().first { CertificateFingerprint.matches($0.info.sha1Fingerprint, hash) }
    }

    /// Erzeugt ein neues selbstsigniertes Zertifikat und legt es ab.
    public static func generate(commonName: String, email: String? = nil) throws -> StoredIdentity {
        try add(try ClientIdentityMaterial.generate(commonName: commonName, email: email))
    }

    /// Legt Zertifikat und Schlüssel ab. Schon vorhandene Einträge bleiben.
    @discardableResult
    public static func add(_ material: ClientIdentityMaterial, label: String? = nil) throws -> StoredIdentity {
        let info = try material.info()
        guard material.keyMatchesCertificate() else { throw PKCS12Error.keyDoesNotMatchCertificate }

        let keyAttributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(material.privateKey as CFData, keyAttributes as CFDictionary, &error) else {
            throw error.map { $0.takeRetainedValue() as Error } ?? (KeychainError(errSecParam) as Error)
        }
        guard let certificate = SecCertificateCreateWithData(nil, material.certificate as CFData) else {
            throw KeychainError(errSecDecode)
        }

        let label = label ?? info.displayName
        let keyStatus = SecItemAdd([
            kSecClass as String: kSecClassKey,
            kSecValueRef as String: key,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: accessibility,
        ] as CFDictionary, nil)
        guard keyStatus == errSecSuccess || keyStatus == errSecDuplicateItem else { throw KeychainError(keyStatus) }

        let certificateStatus = SecItemAdd([
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: certificate,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: accessibility,
        ] as CFDictionary, nil)
        guard certificateStatus == errSecSuccess || certificateStatus == errSecDuplicateItem else {
            if keyStatus == errSecSuccess { deleteItem(kSecClassKey, key) }
            throw KeychainError(certificateStatus)
        }

        guard let stored = try identity(hash: info.hashIdentifier) else { throw KeychainError(errSecItemNotFound) }
        return stored
    }

    /// Importiert eine PKCS#12-Datei (etwa aus dem Desktop-Client).
    ///
    /// Aktuelle Dateien (PBES2 mit AES, wie OpenSSL 3 sie schreibt) liest
    /// `PKCS12` selbst; ältere Verfahren (3DES, RC2) übernimmt das System.
    @discardableResult
    public static func importPKCS12(_ data: Data, password: String) throws -> StoredIdentity {
        do {
            return try add(try PKCS12.parse(data, password: password))
        } catch PKCS12Error.unsupportedAlgorithm(_) {
            return try add(try systemImport(data, password: password))
        }
    }

    /// Exportiert eine Identität als passwortgeschützte PKCS#12-Datei.
    public static func exportPKCS12(_ stored: StoredIdentity, password: String) throws -> Data {
        try PKCS12.export(try material(of: stored.identity.identity), password: password,
                          friendlyName: stored.info.displayName)
    }

    /// Entfernt Zertifikat und Schlüssel.
    public static func delete(_ stored: StoredIdentity) throws {
        let identity = stored.identity.identity
        var certificate: SecCertificate?
        var key: SecKey?
        let certificateStatus = SecIdentityCopyCertificate(identity, &certificate)
        let keyStatus = SecIdentityCopyPrivateKey(identity, &key)
        guard certificateStatus == errSecSuccess, let certificate else { throw KeychainError(certificateStatus) }
        guard keyStatus == errSecSuccess, let key else { throw KeychainError(keyStatus) }
        let status = deleteItem(kSecClassCertificate, certificate)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status) }
        deleteItem(kSecClassKey, key)
    }

    // MARK: Intern

    private static func stored(_ identity: SecIdentity) -> StoredIdentity? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
              let info = try? CertificateInfo(der: SecCertificateCopyData(certificate) as Data) else { return nil }
        return StoredIdentity(info: info, identity: TLSClientIdentity(identity))
    }

    /// Zertifikat und Schlüssel einer Identität als Bytes.
    private static func material(of identity: SecIdentity) throws -> ClientIdentityMaterial {
        var certificate: SecCertificate?
        var key: SecKey?
        let certificateStatus = SecIdentityCopyCertificate(identity, &certificate)
        guard certificateStatus == errSecSuccess, let certificate else { throw KeychainError(certificateStatus) }
        let keyStatus = SecIdentityCopyPrivateKey(identity, &key)
        guard keyStatus == errSecSuccess, let key else { throw KeychainError(keyStatus) }
        var error: Unmanaged<CFError>?
        guard let keyData = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw error.map { $0.takeRetainedValue() as Error } ?? (KeychainError(errSecParam) as Error)
        }
        return ClientIdentityMaterial(certificate: SecCertificateCopyData(certificate) as Data, privateKey: keyData)
    }

    /// PKCS#12 über das System lesen (für ältere Verschlüsselungsverfahren).
    private static func systemImport(_ data: Data, password: String) throws -> ClientIdentityMaterial {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        let status = SecPKCS12Import(data as CFData, options, &items)
        if status == errSecAuthFailed { throw PKCS12Error.wrongPassword }
        guard status == errSecSuccess else { throw KeychainError(status) }
        let entries = (items as? [[String: Any]]) ?? []
        for entry in entries {
            guard let value = entry[kSecImportItemIdentity as String] else { continue }
            let reference = value as AnyObject
            guard CFGetTypeID(reference) == SecIdentityGetTypeID() else { continue }
            return try material(of: reference as! SecIdentity)
        }
        throw PKCS12Error.noPrivateKey
    }

    @discardableResult
    private static func deleteItem(_ itemClass: CFString, _ reference: AnyObject) -> OSStatus {
        SecItemDelete([
            kSecClass as String: itemClass,
            kSecValueRef as String: reference,
        ] as CFDictionary)
    }
}

/// Passwörter (etwa Serverpasswörter der Favoriten) im Schlüsselbund.
public struct KeychainPasswordStore: Sendable {
    public let service: String

    public init(service: String = "MumbleServerPassword") {
        self.service = service
    }

    public func password(for account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Setzt oder löscht (`nil` oder leer) das Passwort.
    public func setPassword(_ password: String?, for account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let deleteStatus = SecItemDelete(query as CFDictionary)
        guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
            throw KeychainError(deleteStatus)
        }
        guard let password, !password.isEmpty else { return }
        var attributes = query
        attributes[kSecValueData as String] = Data(password.utf8)
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status) }
    }
}
#endif
