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
        let data = try PKCS12.export(Self.material, password: "geheim")
        #expect(throws: PKCS12Error.wrongPassword) { try PKCS12.parse(data, password: "falsch") }
    }

    @Test func emptyPasswordAndUnicode() throws {
        let empty = try PKCS12.export(Self.material, password: "")
        #expect(try PKCS12.parse(empty, password: "") == Self.material)
        let umlaut = try PKCS12.export(Self.material, password: "Größe")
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
}
