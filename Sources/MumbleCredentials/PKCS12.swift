// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Crypto
import CryptoExtras
import Foundation

/// Fehler beim Lesen oder Schreiben einer PKCS#12-Datei.
public enum PKCS12Error: Error, Sendable, Equatable {
    /// Integritätsprüfung fehlgeschlagen: meist ein falsches Passwort.
    case wrongPassword
    /// Verfahren wird nicht unterstützt (OID).
    case unsupportedAlgorithm(String)
    case noPrivateKey
    case noCertificate
    /// Kein Zertifikat passt zum privaten Schlüssel.
    case keyDoesNotMatchCertificate
    /// Nur RSA-Schlüssel werden unterstützt.
    case unsupportedKeyType
    /// Datei ohne MAC, aber mit Passwort: Integrität nicht prüfbar.
    case missingIntegrityCheck
    /// Iterationszahl außerhalb von `PKCS12.supportedIterations`.
    case unsupportedIterationCount(Int)
    case malformed
}

/// PKCS#12 (RFC 7292) für Client-Identitäten.
///
/// Geschrieben wird im Aufbau wie von OpenSSL 3 standardmäßig: Zertifikat
/// und Schlüssel mit PBES2 (PBKDF2-HMAC-SHA256, AES-256-CBC), Integrität
/// über HMAC-SHA256 mit dem PKCS#12-Schlüsselableitungsverfahren, aber mit
/// mehr Iterationen und 16 Byte MAC-Salz. Gelesen werden
/// PBES2 mit AES und HMAC-SHA1/-SHA256/-SHA384/-SHA512, ältere Verfahren
/// (3DES, RC2) nicht; die übernimmt auf Apple-Geräten das System.
public enum PKCS12 {
    /// 600 000 Runden PBKDF2-HMAC-SHA256 wie von OWASP (2023) empfohlen; das
    /// kostet beim Import oder Export einmalig Bruchteile einer Sekunde und
    /// gilt ebenso für den MAC, der sonst der billigere Angriffsweg wäre.
    public static let defaultIterations = 600_000
    /// Beim Lesen erlaubte Iterationszahlen für PBKDF2 und den MAC. Mehr
    /// wäre nur ein Mittel, das Gerät minutenlang zu beschäftigen (oder bei
    /// ≥ 2³² in swift-crypto abstürzen zu lassen).
    public static let supportedIterations = 1...1_000_000

    // MARK: Schreiben

    /// Schreibt Zertifikat und Schlüssel als passwortgeschützte PKCS#12-Datei.
    public static func export(_ material: ClientIdentityMaterial, password: String,
                              friendlyName: String? = nil,
                              iterations: Int = PKCS12.defaultIterations) throws -> Data {
        guard supportedIterations.contains(iterations) else { throw PKCS12Error.unsupportedIterationCount(iterations) }
        let localKeyID = Array(Insecure.SHA1.hash(data: material.certificate))
        var attributes = [DER.sequence([DER.oid(.localKeyID), DER.set([DER.octetString(localKeyID)])])]
        if let friendlyName {
            attributes.append(DER.sequence([DER.oid(.friendlyName), DER.set([DER.bmpString(friendlyName)])]))
        }
        let bagAttributes = DER.set(attributes)

        // Zertifikat in einer verschlüsselten SafeContents.
        let certBag = DER.sequence([
            DER.oid(.certBag),
            DER.explicit(0, DER.sequence([
                DER.oid(.x509Certificate),
                DER.explicit(0, DER.octetString([UInt8](material.certificate))),
            ])),
            bagAttributes,
        ])
        let (certAlgorithm, encryptedCerts) = try encryptPBES2(DER.sequence([certBag]), password: password,
                                                               iterations: iterations)
        let encryptedData = DER.sequence([
            DER.integer(0),
            DER.sequence([
                DER.oid(.pkcs7Data),
                certAlgorithm,
                DER.encode(tag: DER.contextTag(0, constructed: false), encryptedCerts),
            ]),
        ])
        let certContentInfo = DER.sequence([DER.oid(.pkcs7EncryptedData), DER.explicit(0, encryptedData)])

        // Schlüssel als pkcs8ShroudedKeyBag in einer unverschlüsselten SafeContents.
        let privateKeyInfo = DER.sequence([
            DER.integer(0),
            DER.sequence([DER.oid(.rsaEncryption), DER.nullValue()]),
            DER.octetString([UInt8](material.privateKey)),
        ])
        let (keyAlgorithm, encryptedKey) = try encryptPBES2(privateKeyInfo, password: password, iterations: iterations)
        let keyBag = DER.sequence([
            DER.oid(.pkcs8ShroudedKeyBag),
            DER.explicit(0, DER.sequence([keyAlgorithm, DER.octetString(encryptedKey)])),
            bagAttributes,
        ])
        let keyContentInfo = DER.sequence([
            DER.oid(.pkcs7Data),
            DER.explicit(0, DER.octetString(DER.sequence([keyBag]))),
        ])

        let authenticatedSafe = DER.sequence([certContentInfo, keyContentInfo])
        let macSalt = randomBytes(16)
        let macKey = deriveKey(SHA256.self, password: password, salt: macSalt, id: 3,
                               iterations: iterations, count: SHA256.byteCount)
        let mac = HMAC<SHA256>.authenticationCode(for: authenticatedSafe, using: SymmetricKey(data: macKey))
        let macData = DER.sequence([
            DER.sequence([DER.sequence([DER.oid(.sha256), DER.nullValue()]), DER.octetString(Array(mac))]),
            DER.octetString(macSalt),
            DER.integer(iterations),
        ])

        return Data(DER.sequence([
            DER.integer(3),
            DER.sequence([DER.oid(.pkcs7Data), DER.explicit(0, DER.octetString(authenticatedSafe))]),
            macData,
        ]))
    }

    private static func encryptPBES2(_ plaintext: [UInt8], password: String, iterations: Int) throws
        -> (algorithm: [UInt8], ciphertext: [UInt8])
    {
        let salt = randomBytes(16)
        let iv = randomBytes(16)
        let key = try KDF.Insecure.PBKDF2.deriveKey(from: Array(password.utf8), salt: salt, using: .sha256,
                                                    outputByteCount: 32, unsafeUncheckedRounds: iterations)
        let ciphertext = try AES._CBC.encrypt(plaintext, using: key, iv: AES._CBC.IV(ivBytes: iv))
        let algorithm = DER.sequence([
            DER.oid(.pbes2),
            DER.sequence([
                DER.sequence([
                    DER.oid(.pbkdf2),
                    DER.sequence([
                        DER.octetString(salt),
                        DER.integer(iterations),
                        DER.sequence([DER.oid(.hmacWithSHA256), DER.nullValue()]),
                    ]),
                ]),
                DER.sequence([DER.oid(.aes256CBC), DER.octetString(iv)]),
            ]),
        ])
        return (algorithm, [UInt8](ciphertext))
    }

    // MARK: Lesen

    /// Liest Zertifikat und Schlüssel aus einer PKCS#12-Datei.
    public static func parse(_ data: Data, password: String) throws -> ClientIdentityMaterial {
        do {
            return try parseUnchecked([UInt8](data), password: password)
        } catch let error as PKCS12Error {
            throw error
        } catch is DERError {
            throw PKCS12Error.malformed
        }
    }

    private static func parseUnchecked(_ bytes: [UInt8], password: String) throws -> ClientIdentityMaterial {
        let pfx = try DER.parse(bytes).children(expecting: DER.Tag.sequence)
        guard pfx.count >= 2, try pfx[0].intValue() == 3 else { throw PKCS12Error.malformed }
        let authSafe = try contentInfo(pfx[1])
        guard authSafe.type == .pkcs7Data else { throw PKCS12Error.unsupportedAlgorithm(authSafe.type.description) }
        let authenticatedSafe = try octetStringContent(authSafe.content)

        // Ohne MAC wäre weder die Integrität prüfbar noch ein falsches
        // Passwort sicher erkennbar (das Polster passt zufällig in etwa
        // 1 von 256 Fällen). Bei leerem Passwort schützt ein MAC ohnehin
        // nichts, denn jeder kann ihn berechnen; nur dann sind Dateien ohne
        // MAC (etwa `openssl pkcs12 -nomac`) erlaubt.
        if pfx.count >= 3 {
            try verifyMAC(pfx[2], data: authenticatedSafe, password: password)
        } else if !password.isEmpty {
            throw PKCS12Error.missingIntegrityCheck
        }

        var keys: [[UInt8]] = []
        var certificates: [[UInt8]] = []
        for info in try DER.parse(authenticatedSafe).children(expecting: DER.Tag.sequence) {
            let content = try contentInfo(info)
            let safeContents: [UInt8]
            switch content.type {
            case .pkcs7Data:
                safeContents = try octetStringContent(content.content)
            case .pkcs7EncryptedData:
                let encryptedData = try content.content.children(expecting: DER.Tag.sequence)
                guard encryptedData.count >= 2 else { throw PKCS12Error.malformed }
                let encryptedContentInfo = try encryptedData[1].children(expecting: DER.Tag.sequence)
                guard encryptedContentInfo.count >= 3 else { throw PKCS12Error.malformed }
                let encrypted = encryptedContentInfo[2]
                let ciphertext: [UInt8]
                if encrypted.tag == DER.contextTag(0, constructed: false) {
                    ciphertext = encrypted.content
                } else if encrypted.tag == DER.contextTag(0) {
                    ciphertext = try encrypted.children().flatMap { try $0.octetString() }
                } else {
                    throw PKCS12Error.malformed
                }
                safeContents = try decrypt(ciphertext, algorithm: encryptedContentInfo[1], password: password)
            default:
                continue
            }
            for bag in try DER.parse(safeContents).children(expecting: DER.Tag.sequence) {
                let fields = try bag.children(expecting: DER.Tag.sequence)
                guard fields.count >= 2 else { throw PKCS12Error.malformed }
                let value = try fields[1].explicitContent()
                switch try fields[0].objectIdentifier() {
                case .keyBag:
                    keys.append(try rsaKey(fromPrivateKeyInfo: value.encoded))
                case .pkcs8ShroudedKeyBag:
                    let shrouded = try value.children(expecting: DER.Tag.sequence)
                    guard shrouded.count == 2 else { throw PKCS12Error.malformed }
                    let info = try decrypt(try shrouded[1].octetString(), algorithm: shrouded[0], password: password)
                    keys.append(try rsaKey(fromPrivateKeyInfo: info))
                case .certBag:
                    let cert = try value.children(expecting: DER.Tag.sequence)
                    guard cert.count == 2, try cert[0].objectIdentifier() == .x509Certificate else { continue }
                    certificates.append(try cert[1].explicitContent().octetString())
                default:
                    continue
                }
            }
        }

        guard !keys.isEmpty else { throw PKCS12Error.noPrivateKey }
        guard !certificates.isEmpty else { throw PKCS12Error.noCertificate }
        for key in keys {
            for certificate in certificates {
                let material = ClientIdentityMaterial(certificate: Data(certificate), privateKey: Data(key))
                if material.keyMatchesCertificate() { return material }
            }
        }
        throw PKCS12Error.keyDoesNotMatchCertificate
    }

    private static func contentInfo(_ node: DER.Node) throws -> (type: ASN1ObjectIdentifier, content: DER.Node) {
        let fields = try node.children(expecting: DER.Tag.sequence)
        guard fields.count == 2 else { throw PKCS12Error.malformed }
        return (try fields[0].objectIdentifier(), try fields[1].explicitContent())
    }

    /// OCTET STRING, auch in der zerstückelten (konstruierten) BER-Form.
    /// Die Rekursion endet spätestens bei `DER.maximumDepth`.
    private static func octetStringContent(_ node: DER.Node) throws -> [UInt8] {
        if node.tag == DER.Tag.octetString | 0x20 {
            return try node.children().flatMap { try octetStringContent($0) }
        }
        return try node.octetString()
    }

    private static func rsaKey(fromPrivateKeyInfo bytes: [UInt8]) throws -> [UInt8] {
        let fields = try DER.parse(bytes).children(expecting: DER.Tag.sequence)
        guard fields.count >= 3 else { throw PKCS12Error.malformed }
        let algorithm = try fields[1].children(expecting: DER.Tag.sequence)
        guard let oid = try algorithm.first?.objectIdentifier(), oid == .rsaEncryption else {
            throw PKCS12Error.unsupportedKeyType
        }
        return try fields[2].octetString()
    }

    private static func verifyMAC(_ node: DER.Node, data: [UInt8], password: String) throws {
        let fields = try node.children(expecting: DER.Tag.sequence)
        guard fields.count >= 2 else { throw PKCS12Error.malformed }
        let digestInfo = try fields[0].children(expecting: DER.Tag.sequence)
        guard digestInfo.count == 2 else { throw PKCS12Error.malformed }
        let algorithm = try digestInfo[0].children(expecting: DER.Tag.sequence)
        guard let oid = try algorithm.first?.objectIdentifier() else { throw PKCS12Error.malformed }
        let expected = try digestInfo[1].octetString()
        let salt = try fields[1].octetString()
        let iterations = fields.count >= 3 ? try fields[2].intValue() : 1
        guard supportedIterations.contains(iterations) else { throw PKCS12Error.unsupportedIterationCount(iterations) }

        func check<H: HashFunction>(_ hash: H.Type) -> Bool {
            // Leeres Passwort: manche Programme kodieren es ohne Endnullen.
            let variants = password.isEmpty ? [bmpPassword(password), []] : [bmpPassword(password)]
            return variants.contains { passwordBytes in
                let key = deriveKey(hash, passwordBytes: passwordBytes, salt: salt, id: 3,
                                    iterations: iterations, count: H.Digest.byteCount)
                // Vergleich in konstanter Zeit.
                return HMAC<H>.isValidAuthenticationCode(expected, authenticating: data, using: SymmetricKey(data: key))
            }
        }
        let valid: Bool
        switch oid {
        case .sha1: valid = check(Insecure.SHA1.self)
        case .sha256: valid = check(SHA256.self)
        case .sha384: valid = check(SHA384.self)
        case .sha512: valid = check(SHA512.self)
        default: throw PKCS12Error.unsupportedAlgorithm(oid.description)
        }
        guard valid else { throw PKCS12Error.wrongPassword }
    }

    private static func decrypt(_ ciphertext: [UInt8], algorithm node: DER.Node, password: String) throws -> [UInt8] {
        let algorithm = try node.children(expecting: DER.Tag.sequence)
        guard let oid = try algorithm.first?.objectIdentifier() else { throw PKCS12Error.malformed }
        guard oid == .pbes2, algorithm.count == 2 else { throw PKCS12Error.unsupportedAlgorithm(oid.description) }
        let parameters = try algorithm[1].children(expecting: DER.Tag.sequence)
        guard parameters.count == 2 else { throw PKCS12Error.malformed }

        let kdf = try parameters[0].children(expecting: DER.Tag.sequence)
        guard kdf.count == 2 else { throw PKCS12Error.malformed }
        let kdfOID = try kdf[0].objectIdentifier()
        guard kdfOID == .pbkdf2 else { throw PKCS12Error.unsupportedAlgorithm(kdfOID.description) }
        var kdfParameters = try kdf[1].children(expecting: DER.Tag.sequence)[...]
        guard kdfParameters.count >= 2 else { throw PKCS12Error.malformed }
        let salt = try kdfParameters.removeFirst().octetString()
        let iterations = try kdfParameters.removeFirst().intValue()
        if kdfParameters.first?.tag == DER.Tag.integer { kdfParameters.removeFirst() }   // keyLength
        var prf = KDF.Insecure.PBKDF2.HashFunction.insecureSHA1
        if let prfNode = kdfParameters.first {
            let prfOID = try prfNode.children(expecting: DER.Tag.sequence).first?.objectIdentifier()
            switch prfOID {
            case .hmacWithSHA1?: prf = .insecureSHA1
            case .hmacWithSHA256?: prf = .sha256
            case .hmacWithSHA384?: prf = .sha384
            case .hmacWithSHA512?: prf = .sha512
            default: throw PKCS12Error.unsupportedAlgorithm(prfOID?.description ?? "?")
            }
        }

        let scheme = try parameters[1].children(expecting: DER.Tag.sequence)
        guard scheme.count == 2 else { throw PKCS12Error.malformed }
        let schemeOID = try scheme[0].objectIdentifier()
        let keyLength: Int
        switch schemeOID {
        case .aes128CBC: keyLength = 16
        case .aes192CBC: keyLength = 24
        case .aes256CBC: keyLength = 32
        default: throw PKCS12Error.unsupportedAlgorithm(schemeOID.description)
        }
        let iv = try scheme[1].octetString()
        guard iv.count == 16 else { throw PKCS12Error.malformed }
        guard supportedIterations.contains(iterations) else { throw PKCS12Error.unsupportedIterationCount(iterations) }

        let key = try KDF.Insecure.PBKDF2.deriveKey(from: Array(password.utf8), salt: salt, using: prf,
                                                    outputByteCount: keyLength, unsafeUncheckedRounds: iterations)
        do {
            return [UInt8](try AES._CBC.decrypt(ciphertext, using: key, iv: AES._CBC.IV(ivBytes: iv)))
        } catch {
            // Falsches Polster: ohne Integritätsprüfung das falsche Passwort.
            throw PKCS12Error.wrongPassword
        }
    }

    // MARK: Schlüsselableitung (RFC 7292, Anhang B)

    /// Passwort als BMPString mit zwei Nullbytes am Ende.
    static func bmpPassword(_ password: String) -> [UInt8] {
        password.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] } + [0, 0]
    }

    static func deriveKey<H: HashFunction>(_ hash: H.Type, password: String, salt: [UInt8], id: UInt8,
                                           iterations: Int, count: Int) -> [UInt8] {
        deriveKey(hash, passwordBytes: bmpPassword(password), salt: salt, id: id, iterations: iterations, count: count)
    }

    static func deriveKey<H: HashFunction>(_ hash: H.Type, passwordBytes: [UInt8], salt: [UInt8], id: UInt8,
                                           iterations: Int, count: Int) -> [UInt8] {
        let v = H.blockByteCount
        func stretched(_ bytes: [UInt8]) -> [UInt8] {
            guard !bytes.isEmpty else { return [] }
            let length = v * ((bytes.count + v - 1) / v)
            return (0..<length).map { bytes[$0 % bytes.count] }
        }
        let diversifier = [UInt8](repeating: id, count: v)
        var input = stretched(salt) + stretched(passwordBytes)
        var result: [UInt8] = []
        while true {
            var digest = H.hash(data: diversifier + input)
            for _ in 1..<max(1, iterations) {
                var hasher = H()
                digest.withUnsafeBytes { hasher.update(bufferPointer: $0) }
                digest = hasher.finalize()
            }
            let block = Array(digest)
            result += block
            if result.count >= count { return Array(result.prefix(count)) }
            // I_j = (I_j + B + 1) mod 2^(8v) für jeden Block von I.
            let b = (0..<v).map { block[$0 % block.count] }
            for start in stride(from: 0, to: input.count, by: v) {
                var carry: UInt16 = 1
                for k in (0..<v).reversed() {
                    let sum = UInt16(input[start + k]) + UInt16(b[k]) + carry
                    input[start + k] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
            }
        }
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }
}
