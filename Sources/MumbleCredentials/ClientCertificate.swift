// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Crypto
import CryptoExtras
import Foundation
import MumbleTransport

/// Angaben aus einem X.509-Zertifikat für Anzeige und Auswahl.
public struct CertificateInfo: Sendable, Equatable, Hashable {
    /// DER-Kodierung des Zertifikats.
    public let der: Data
    public let subjectCommonName: String?
    public let subjectEmail: String?
    public let issuerCommonName: String?
    public let notBefore: Date
    public let notAfter: Date
    /// Seriennummer, hexadezimal.
    public let serialNumber: String
    /// Aussteller und Inhaber sind gleich (bei Mumble-Zertifikaten üblich).
    public let isSelfIssued: Bool
    /// `SubjectPublicKeyInfo` in DER.
    public let subjectPublicKeyInfo: Data

    public init(der: Data) throws {
        self.der = der
        let certificate = try DER.parse(der).children(expecting: DER.Tag.sequence)
        guard certificate.count == 3 else { throw DERError.malformed }
        var tbs = try certificate[0].children(expecting: DER.Tag.sequence)[...]
        // Version [0] ist optional (v1 ohne).
        if tbs.first?.tag == DER.contextTag(0) { tbs = tbs.dropFirst() }
        guard tbs.count >= 6 else { throw DERError.malformed }
        let fields = Array(tbs)
        serialNumber = CertificateFingerprint.format(try fields[0].unsignedIntegerBytes()).replacingOccurrences(of: ":", with: "")
        let issuer = fields[2]
        let validity = try fields[3].children(expecting: DER.Tag.sequence)
        guard validity.count == 2 else { throw DERError.malformed }
        notBefore = try validity[0].date()
        notAfter = try validity[1].date()
        let subject = fields[4]
        try fields[5].expect(DER.Tag.sequence)
        subjectPublicKeyInfo = Data(fields[5].encoded)
        isSelfIssued = issuer.encoded == subject.encoded

        let subjectAttributes = try Self.attributes(of: subject)
        subjectCommonName = subjectAttributes[.commonName]
        subjectEmail = subjectAttributes[.emailAddress]
        issuerCommonName = try Self.attributes(of: issuer)[.commonName]
    }

    /// SHA-1 der DER-Kodierung; so kennzeichnet Mumble Benutzerzertifikate
    /// (`UserState.hash`).
    public var sha1Fingerprint: String { CertificateFingerprint.sha1(der) }
    public var sha256Fingerprint: String { CertificateFingerprint.sha256(der) }

    /// Kennung für die Ablage: SHA-1 ohne Trennzeichen, Kleinbuchstaben
    /// (wie der Hash im Desktop-Client und in `UserState.hash`).
    public var hashIdentifier: String { CertificateFingerprint.normalized(sha1Fingerprint).lowercased() }

    public func isValid(at date: Date = Date()) -> Bool {
        notBefore <= date && date <= notAfter
    }

    /// Anzeigename: allgemeiner Name, sonst E-Mail, sonst Fingerabdruck.
    public var displayName: String {
        subjectCommonName ?? subjectEmail ?? String(sha1Fingerprint.prefix(23))
    }

    /// Attribute eines `Name` (RDNSequence), erster Wert je OID.
    private static func attributes(of name: DER.Node) throws -> [ASN1ObjectIdentifier: String] {
        var result: [ASN1ObjectIdentifier: String] = [:]
        for rdn in try name.children(expecting: DER.Tag.sequence) {
            for attribute in try rdn.children(expecting: DER.Tag.set) {
                let pair = try attribute.children(expecting: DER.Tag.sequence)
                guard pair.count == 2 else { throw DERError.malformed }
                let oid = try pair[0].objectIdentifier()
                if result[oid] == nil, let value = try? pair[1].string() { result[oid] = value }
            }
        }
        return result
    }
}

/// Client-Zertifikat mit privatem Schlüssel, unabhängig vom Schlüsselbund.
public struct ClientIdentityMaterial: Sendable, Equatable {
    /// Zertifikat in DER.
    public let certificate: Data
    /// Privater RSA-Schlüssel als PKCS#1 `RSAPrivateKey` in DER.
    public let privateKey: Data

    public init(certificate: Data, privateKey: Data) {
        self.certificate = certificate
        self.privateKey = privateKey
    }

    public func info() throws -> CertificateInfo {
        try CertificateInfo(der: certificate)
    }

    /// Prüft, ob Schlüssel und Zertifikat zusammengehören.
    public func keyMatchesCertificate() -> Bool {
        guard let key = try? _RSA.Signing.PrivateKey(derRepresentation: privateKey),
              let info = try? info() else { return false }
        return key.publicKey.derRepresentation == info.subjectPublicKeyInfo
    }

    /// Name, wenn keiner angegeben ist; so macht es auch der Desktop-Client.
    public static let defaultCommonName = "Mumble User"

    /// Erzeugt ein selbstsigniertes Client-Zertifikat wie der Desktop-Client
    /// (`CertWizard`): RSA 2048, SHA-256, CN = Benutzername, optional
    /// E-Mail im Namen und als alternativer Name, Gültigkeit 20 Jahre,
    /// Verwendung „Client-Authentifizierung“.
    public static func generate(commonName: String, email: String? = nil,
                                now: Date = Date(), validYears: Int = 20) throws -> ClientIdentityMaterial {
        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let certificate = try makeSelfSignedCertificate(key: key, commonName: commonName, email: email,
                                                        now: now, validYears: validYears)
        return ClientIdentityMaterial(certificate: certificate, privateKey: key.derRepresentation)
    }

    static func makeSelfSignedCertificate(key: _RSA.Signing.PrivateKey, commonName: String, email: String?,
                                          now: Date, validYears: Int) throws -> Data {
        let trimmedName = commonName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmedName.isEmpty ? defaultCommonName : trimmedName
        let mail = email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        var rdns = [DER.set([DER.sequence([DER.oid(.commonName), DER.utf8String(name)])])]
        if let mail {
            rdns.append(DER.set([DER.sequence([DER.oid(.emailAddress), DER.ia5String(mail)])]))
        }
        let distinguishedName = DER.sequence(rdns)

        let spki = [UInt8](key.publicKey.derRepresentation)
        let spkiFields = try DER.parse(spki).children(expecting: DER.Tag.sequence)
        guard spkiFields.count == 2 else { throw DERError.malformed }
        let publicKeyBits = try spkiFields[1].bitStringBytes()

        // Positive Zufallsseriennummer mit 16 Byte (RFC 5280: höchstens 20).
        var serial = (0..<16).map { _ in UInt8.random(in: 0...255) }
        serial[0] = (serial[0] & 0x7F) | 0x01

        let notAfter = Calendar(identifier: .gregorian).date(byAdding: .year, value: validYears, to: now)
            ?? now.addingTimeInterval(Double(validYears) * 365.25 * 86_400)

        var extensions = [
            // Kritisch, CA:FALSE (leere Sequenz, da FALSE der Standardwert ist).
            DER.sequence([DER.oid(.basicConstraints), DER.boolean(true), DER.octetString(DER.sequence([]))]),
            DER.sequence([DER.oid(.extendedKeyUsage), DER.octetString(DER.sequence([DER.oid(.clientAuth)]))]),
            DER.sequence([DER.oid(.subjectKeyIdentifier),
                          DER.octetString(DER.octetString(Array(Insecure.SHA1.hash(data: publicKeyBits))))]),
        ]
        if let mail {
            // GeneralName rfc822Name ist [1] IMPLICIT IA5String.
            let rfc822 = DER.encode(tag: DER.contextTag(1, constructed: false), Array(mail.utf8))
            extensions.append(DER.sequence([DER.oid(.subjectAltName), DER.octetString(DER.sequence([rfc822]))]))
        }

        let algorithm = DER.sequence([DER.oid(.sha256WithRSAEncryption), DER.nullValue()])
        let tbs = DER.sequence([
            DER.explicit(0, DER.integer(2)),
            DER.unsignedInteger(serial),
            algorithm,
            distinguishedName,
            DER.sequence([DER.time(now), DER.time(notAfter)]),
            distinguishedName,
            spki,
            DER.explicit(3, DER.sequence(extensions)),
        ])
        let signature = try key.signature(for: Data(tbs), padding: .insecurePKCS1v1_5)
        return Data(DER.sequence([tbs, algorithm, DER.bitString([UInt8](signature.rawRepresentation))]))
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
