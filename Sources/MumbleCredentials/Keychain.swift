// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(Security)
import Foundation
import MumbleTransport
import Security

/// Error of a keychain function with the status code of the system.
public struct KeychainError: Error, Sendable, Equatable, CustomStringConvertible, LocalizedError {
    public let status: OSStatus

    public init(_ status: OSStatus) {
        self.status = status
    }

    public var description: String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? String(localized: "Keychain error \(String(status))", bundle: .module)
    }

    public var errorDescription: String? { description }
}

/// A client identity (certificate and private key) in the keychain.
public struct StoredIdentity: Sendable, Identifiable, Equatable {
    public let info: CertificateInfo
    public let identity: TLSClientIdentity

    /// SHA-1 of the certificate, hexadecimal in lowercase.
    public var id: String { info.hashIdentifier }

    public static func == (lhs: StoredIdentity, rhs: StoredIdentity) -> Bool {
        lhs.info == rhs.info
    }
}

/// Client identities in the app's keychain: list, generate,
/// import, export, delete.
///
/// Key and certificate are stored as separate items; the system combines
/// them into a `SecIdentity` via the hash of the public key. The items are
/// readable after the first unlock (for connections in the background) and
/// do not leave the device.
public enum IdentityKeychain {
    private static var accessibility: CFString { kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }

    /// All identities, sorted by name.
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

    /// Identity with this SHA-1 hash (separators and case do not matter).
    public static func identity(hash: String) throws -> StoredIdentity? {
        try all().first { CertificateFingerprint.matches($0.info.sha1Fingerprint, hash) }
    }

    /// Generates a new self-signed certificate and stores it.
    public static func generate(commonName: String, email: String? = nil) throws -> StoredIdentity {
        try add(try ClientIdentityMaterial.generate(commonName: commonName, email: email))
    }

    /// Stores certificate and key. Existing items are kept.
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

    /// Imports a PKCS#12 file (e.g. from the desktop client).
    ///
    /// Current files (PBES2 with AES, as OpenSSL 3 writes them) are read by
    /// `PKCS12` itself; older schemes (3DES, RC2) are handled by the system.
    @discardableResult
    public static func importPKCS12(_ data: Data, password: String) throws -> StoredIdentity {
        do {
            return try add(try PKCS12.parse(data, password: password))
        } catch PKCS12Error.unsupportedAlgorithm(_) {
            return try add(try systemImport(data, password: password))
        }
    }

    /// Exports an identity as a password-protected PKCS#12 file.
    public static func exportPKCS12(_ stored: StoredIdentity, password: String) throws -> Data {
        try PKCS12.export(try material(of: stored.identity.identity), password: password,
                          friendlyName: stored.info.displayName)
    }

    /// Removes certificate and key.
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

    // MARK: Internal

    private static func stored(_ identity: SecIdentity) -> StoredIdentity? {
        var certificate: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate,
              let info = try? CertificateInfo(der: SecCertificateCopyData(certificate) as Data) else { return nil }
        return StoredIdentity(info: info, identity: TLSClientIdentity(identity))
    }

    /// Certificate and key of an identity as bytes.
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

    /// Read PKCS#12 via the system (for older encryption schemes).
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

/// Passwords (such as server passwords of the favorites) in the keychain.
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

    /// Sets or deletes (`nil` or empty) the password.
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
