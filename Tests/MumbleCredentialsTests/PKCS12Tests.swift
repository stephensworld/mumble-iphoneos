// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Crypto
import Foundation
import Testing
@testable import MumbleCredentials

@Suite("PKCS#12")
struct PKCS12Tests {
    static let material: ClientIdentityMaterial = {
        try! ClientIdentityMaterial.generate(commonName: "Ortsverband")
    }()

    @Test func roundTrip() throws {
        let data = try PKCS12.export(Self.material, password: "geheim", friendlyName: "Mumble")
        #expect(try PKCS12.parse(data, password: "geheim") == Self.material)
    }

    @Test func wrongPasswordIsDetected() throws {
        let data = try PKCS12.export(Self.material, password: "geheim", iterations: 2048)
        #expect(throws: PKCS12Error.wrongPassword) { try PKCS12.parse(data, password: "falsch") }
    }

    @Test func emptyPasswordAndUnicode() throws {
        let empty = try PKCS12.export(Self.material, password: "", iterations: 2048)
        #expect(try PKCS12.parse(empty, password: "") == Self.material)
        let umlaut = try PKCS12.export(Self.material, password: "Größe", iterations: 2048)
        #expect(try PKCS12.parse(umlaut, password: "Größe") == Self.material)
    }

    @Test func garbageIsMalformed() {
        #expect(throws: PKCS12Error.malformed) { try PKCS12.parse(Data([0x30, 0x03, 0x02, 0x01]), password: "") }
    }

    /// Testvektor für die PKCS#12-Schlüsselableitung (SHA-1, ID 1), wie er
    /// in den Tests von BouncyCastle und OpenSSL verwendet wird.
    @Test func keyDerivationVector() {
        let key = PKCS12.deriveKey(Insecure.SHA1.self, password: "smeg",
                                   salt: [0x0A, 0x58, 0xCF, 0x64, 0x53, 0x0D, 0x82, 0x3F],
                                   id: 1, iterations: 1, count: 24)
        #expect(key == [0x8A, 0xAA, 0xE6, 0x29, 0x7B, 0x6C, 0xB0, 0x46, 0x42, 0xAB, 0x5B, 0x07,
                        0x78, 0x51, 0x28, 0x4E, 0xB7, 0x12, 0x8F, 0x1A, 0x2A, 0x7F, 0xBC, 0xA3])
    }

    @Test(.enabled(if: OpenSSL.isAvailable))
    func opensslReadsExport() throws {
        let data = try PKCS12.export(Self.material, password: "geheim", friendlyName: "Mumble")
        let (result, out) = try OpenSSL.run(["pkcs12", "-in", "id.p12", "-passin", "pass:geheim", "-nodes", "-out", "out"],
                                            files: ["id.p12": data])
        #expect(result.status == 0, "\(result.output)")
        let pem = String(decoding: out ?? Data(), as: UTF8.self)
        #expect(pem.contains("BEGIN CERTIFICATE"))
        #expect(pem.contains("BEGIN PRIVATE KEY"))
        #expect(pem.contains("friendlyName: Mumble"))
        #expect(pem.contains(String(decoding: OpenSSL.pem(Self.material.certificate, label: "CERTIFICATE"), as: UTF8.self)))

        // Standardparameter: 600 000 Iterationen, 16 Byte MAC-Salz.
        let (info, _) = try OpenSSL.run(["pkcs12", "-in", "id.p12", "-passin", "pass:geheim", "-info", "-noout"],
                                        files: ["id.p12": data])
        #expect(info.status == 0, "\(info.output)")
        #expect(info.output.contains("MAC: sha256, Iteration 600000"), "\(info.output)")
        #expect(info.output.contains("salt length: 16"), "\(info.output)")
        #expect(info.output.contains("PBKDF2, AES-256-CBC, Iteration 600000"), "\(info.output)")

        let (wrong, _) = try OpenSSL.run(["pkcs12", "-in", "id.p12", "-passin", "pass:falsch", "-nodes", "-out", "out"],
                                         files: ["id.p12": data])
        #expect(wrong.status != 0)
    }

    @Test(.enabled(if: OpenSSL.isAvailable))
    func readsOpenSSLExport() throws {
        // So exportiert auch der Desktop-Client mit OpenSSL 3 (PBES2, AES-256).
        let files = [
            "cert.pem": OpenSSL.pem(Self.material.certificate, label: "CERTIFICATE"),
            "key.pem": OpenSSL.pem(Self.material.privateKey, label: "RSA PRIVATE KEY"),
        ]
        let (result, out) = try OpenSSL.run(["pkcs12", "-export", "-in", "cert.pem", "-inkey", "key.pem",
                                             "-name", "Mumble Identity", "-passout", "pass:73", "-out", "out"],
                                            files: files)
        #expect(result.status == 0, "\(result.output)")
        let data = try #require(out)
        #expect(try PKCS12.parse(data, password: "73") == Self.material)
        #expect(throws: PKCS12Error.wrongPassword) { try PKCS12.parse(data, password: "74") }

        // MAC mit SHA-1 und AES-128 wie ältere Programme.
        let (sha1Result, sha1Out) = try OpenSSL.run(["pkcs12", "-export", "-in", "cert.pem", "-inkey", "key.pem",
                                                     "-macalg", "sha1", "-certpbe", "AES-128-CBC", "-keypbe", "AES-128-CBC",
                                                     "-passout", "pass:x", "-out", "out"], files: files)
        #expect(sha1Result.status == 0, "\(sha1Result.output)")
        #expect(try PKCS12.parse(try #require(sha1Out), password: "x") == Self.material)

        // Unverschlüsseltes Zertifikat.
        let (plainResult, plainOut) = try OpenSSL.run(["pkcs12", "-export", "-in", "cert.pem", "-inkey", "key.pem",
                                                       "-certpbe", "NONE", "-passout", "pass:x", "-out", "out"], files: files)
        #expect(plainResult.status == 0, "\(plainResult.output)")
        #expect(try PKCS12.parse(try #require(plainOut), password: "x") == Self.material)
    }

    // MARK: Präparierte Dateien (Fuzz-Fälle aus der Abnahme)

    /// Minimale PFX mit einem verschlüsselten Schlüssel-Bag, wahlweise mit MAC.
    static func craftedPFX(iterations: Int, withMAC: Bool = false, macIterations: Int = 1) -> Data {
        let algorithm = DER.sequence([
            DER.oid(.pbes2),
            DER.sequence([
                DER.sequence([DER.oid(.pbkdf2), DER.sequence([DER.octetString([UInt8](repeating: 1, count: 8)),
                                                              DER.integer(iterations)])]),
                DER.sequence([DER.oid(.aes256CBC), DER.octetString([UInt8](repeating: 2, count: 16))]),
            ]),
        ])
        let bag = DER.sequence([DER.oid(.pkcs8ShroudedKeyBag),
                                DER.explicit(0, DER.sequence([algorithm, DER.octetString([UInt8](repeating: 3, count: 16))]))])
        let contentInfo = DER.sequence([DER.oid(.pkcs7Data), DER.explicit(0, DER.octetString(DER.sequence([bag])))])
        let authenticatedSafe = DER.sequence([contentInfo])
        var top = [DER.integer(3), DER.sequence([DER.oid(.pkcs7Data), DER.explicit(0, DER.octetString(authenticatedSafe))])]
        if withMAC {
            top.append(DER.sequence([
                DER.sequence([DER.sequence([DER.oid(.sha256), DER.nullValue()]), DER.octetString([UInt8](repeating: 0, count: 32))]),
                DER.octetString([1, 2, 3, 4, 5, 6, 7, 8]),
                DER.integer(macIterations),
            ]))
        }
        return Data(DER.sequence(top))
    }

    @Test func hugePBKDF2IterationsAreRejected() {
        // ≥ 2³² ließ swift-crypto abstürzen.
        for iterations in [0, PKCS12.supportedIterations.upperBound + 1, 1 << 32, Int.max] {
            #expect(throws: PKCS12Error.unsupportedIterationCount(iterations)) {
                try PKCS12.parse(Self.craftedPFX(iterations: iterations), password: "")
            }
        }
    }

    @Test func hugeMACIterationsAreRejectedQuickly() {
        let start = ContinuousClock.now
        #expect(throws: PKCS12Error.unsupportedIterationCount(30_000_000)) {
            try PKCS12.parse(Self.craftedPFX(iterations: 1, withMAC: true, macIterations: 30_000_000), password: "x")
        }
        #expect(throws: PKCS12Error.unsupportedIterationCount(0)) {
            try PKCS12.parse(Self.craftedPFX(iterations: 1, withMAC: true, macIterations: 0), password: "x")
        }
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test func exportRejectsUnsupportedIterations() {
        #expect(throws: PKCS12Error.unsupportedIterationCount(0)) {
            try PKCS12.export(Self.material, password: "x", iterations: 0)
        }
    }

    @Test func deeplyNestedOctetStringIsMalformed() {
        // Konstruierter OCTET STRING mit 200 000 Ebenen: früher Stapelüberlauf.
        for depth in [33, 1_000, 200_000] {
            let inner = DERTests.nested(tag: DER.Tag.octetString | 0x20, depth: depth, around: [0x04, 0x00])
            let pfx = DER.sequence([DER.integer(3), DER.sequence([DER.oid(.pkcs7Data), DER.explicit(0, inner)])])
            let start = ContinuousClock.now
            #expect(throws: PKCS12Error.malformed) { try PKCS12.parse(Data(pfx), password: "x") }
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    @Test func mutatedFilesNeverCrash() throws {
        let valid = [UInt8](try PKCS12.export(Self.material, password: "pw", iterations: 1))
        var rng = SystemRandomNumberGenerator()
        for i in 0..<2_000 {
            var bytes = valid
            switch i % 3 {
            case 0: bytes[Int.random(in: 0..<bytes.count, using: &rng)] ^= 1 << UInt8.random(in: 0..<8, using: &rng)
            case 1: bytes = Array(bytes.prefix(Int.random(in: 0..<bytes.count, using: &rng)))
            default:
                for _ in 0..<4 { bytes[Int.random(in: 0..<min(200, bytes.count), using: &rng)] = .random(in: 0...255, using: &rng) }
            }
            _ = try? PKCS12.parse(Data(bytes), password: "pw")
        }
    }

    // MARK: Integritätsprüfung

    /// Entfernt den MAC (drittes Element der PFX).
    static func withoutMAC(_ data: Data) throws -> Data {
        let top = try DER.parse(data).children()
        return Data(DER.sequence([top[0].encoded, top[1].encoded]))
    }

    @Test func missingMACIsRejectedWithPassword() throws {
        let stripped = try Self.withoutMAC(try PKCS12.export(Self.material, password: "pw", iterations: 1))
        #expect(throws: PKCS12Error.missingIntegrityCheck) { try PKCS12.parse(stripped, password: "pw") }
        #expect(throws: PKCS12Error.missingIntegrityCheck) { try PKCS12.parse(stripped, password: "falsch") }
    }

    @Test func missingMACIsAcceptedWithEmptyPassword() throws {
        let stripped = try Self.withoutMAC(try PKCS12.export(Self.material, password: "", iterations: 1))
        #expect(try PKCS12.parse(stripped, password: "") == Self.material)
    }

    @Test func truncatedMACIsWrongPassword() throws {
        let data = try PKCS12.export(Self.material, password: "pw", iterations: 1)
        let top = try DER.parse(data).children()
        let macData = try top[2].children()
        let digestInfo = try macData[0].children()
        let shortened = DER.sequence([
            DER.sequence([digestInfo[0].encoded, DER.octetString(Array(try digestInfo[1].octetString().prefix(16)))]),
            macData[1].encoded, macData[2].encoded,
        ])
        let tampered = Data(DER.sequence([top[0].encoded, top[1].encoded, shortened]))
        #expect(throws: PKCS12Error.wrongPassword) { try PKCS12.parse(tampered, password: "pw") }
    }

    @Test(.enabled(if: OpenSSL.isAvailable))
    func opensslNoMACFiles() throws {
        let files = [
            "cert.pem": OpenSSL.pem(Self.material.certificate, label: "CERTIFICATE"),
            "key.pem": OpenSSL.pem(Self.material.privateKey, label: "RSA PRIVATE KEY"),
        ]
        for password in ["", "x"] {
            let (result, out) = try OpenSSL.run(["pkcs12", "-export", "-in", "cert.pem", "-inkey", "key.pem", "-nomac",
                                                 "-passout", "pass:\(password)", "-out", "out"], files: files)
            #expect(result.status == 0, "\(result.output)")
            let data = try #require(out)
            #expect(try DER.parse(data).children().count == 2)
            if password.isEmpty {
                #expect(try PKCS12.parse(data, password: password) == Self.material)
            } else {
                #expect(throws: PKCS12Error.missingIntegrityCheck) { try PKCS12.parse(data, password: password) }
            }
        }
    }
}
