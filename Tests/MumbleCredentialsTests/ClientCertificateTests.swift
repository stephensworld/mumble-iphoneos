// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleTransport
import Testing
@testable import MumbleCredentials

@Suite("Client-Zertifikat erzeugen")
struct ClientCertificateTests {
    static let material: ClientIdentityMaterial = {
        try! ClientIdentityMaterial.generate(commonName: "DL4STE", email: "dl4ste@example.org",
                                             now: Date(timeIntervalSince1970: 1_796_000_000))
    }()

    @Test func certificateContents() throws {
        let info = try Self.material.info()
        #expect(info.subjectCommonName == "DL4STE")
        #expect(info.subjectEmail == "dl4ste@example.org")
        #expect(info.issuerCommonName == "DL4STE")
        #expect(info.isSelfIssued)
        #expect(info.notBefore == Date(timeIntervalSince1970: 1_796_000_000))
        let years = Calendar(identifier: .gregorian).dateComponents([.year], from: info.notBefore, to: info.notAfter).year
        #expect(years == 20)
        #expect(info.isValid(at: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(!info.isValid(at: Date(timeIntervalSince1970: 1_700_000_000)))
        #expect(info.serialNumber.count == 32)
        #expect(info.displayName == "DL4STE")
        #expect(Self.material.keyMatchesCertificate())
    }

    @Test func fingerprintsMatchDERHash() throws {
        let info = try Self.material.info()
        #expect(info.sha1Fingerprint == CertificateFingerprint.sha1(Self.material.certificate))
        #expect(info.sha256Fingerprint.count == 32 * 3 - 1)
        #expect(info.hashIdentifier.count == 40)
        #expect(info.hashIdentifier == info.hashIdentifier.lowercased())
        #expect(CertificateFingerprint.matches(info.hashIdentifier, info.sha1Fingerprint))
    }

    @Test func emptyNameFallsBackLikeDesktop() throws {
        let material = try ClientIdentityMaterial.generate(commonName: "  ")
        let info = try material.info()
        #expect(info.subjectCommonName == ClientIdentityMaterial.defaultCommonName)
        #expect(info.subjectEmail == nil)
    }

    @Test func foreignKeyDoesNotMatch() throws {
        let other = try ClientIdentityMaterial.generate(commonName: "Andere")
        let mixed = ClientIdentityMaterial(certificate: Self.material.certificate, privateKey: other.privateKey)
        #expect(!mixed.keyMatchesCertificate())
    }

    @Test(.enabled(if: OpenSSL.isAvailable))
    func opensslAcceptsCertificate() throws {
        let pem = OpenSSL.pem(Self.material.certificate, label: "CERTIFICATE")
        let (text, _) = try OpenSSL.run(["x509", "-in", "cert.pem", "-noout", "-text", "-fingerprint", "-sha1"],
                                        files: ["cert.pem": pem])
        #expect(text.status == 0)
        #expect(text.output.contains("Subject: CN=DL4STE, emailAddress=dl4ste@example.org")
                || text.output.contains("Subject: CN = DL4STE, emailAddress = dl4ste@example.org"))
        #expect(text.output.contains("TLS Web Client Authentication"))
        #expect(text.output.contains("CA:FALSE"))
        #expect(text.output.contains("email:dl4ste@example.org"))
        #expect(text.output.contains(try Self.material.info().sha1Fingerprint))

        // Signatur mit dem eigenen öffentlichen Schlüssel prüfbar.
        let (verify, _) = try OpenSSL.run(["verify", "-check_ss_sig", "-partial_chain", "-CAfile", "cert.pem", "cert.pem"],
                                          files: ["cert.pem": pem])
        #expect(verify.status == 0, "\(verify.output)")

        // Schlüssel passt zum Zertifikat.
        let key = OpenSSL.pem(Self.material.privateKey, label: "RSA PRIVATE KEY")
        let (modulus, _) = try OpenSSL.run(["rsa", "-in", "key.pem", "-noout", "-modulus"], files: ["key.pem": key])
        let (certModulus, _) = try OpenSSL.run(["x509", "-in", "cert.pem", "-noout", "-modulus"], files: ["cert.pem": pem])
        #expect(modulus.status == 0)
        #expect(modulus.output == certModulus.output)
    }
}
