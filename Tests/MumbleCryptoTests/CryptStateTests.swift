// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// Copyright The Mumble Developers (Testfälle aus src/tests/TestCrypt)
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleCrypto

private let rawKey: [UInt8] = Array(0x00...0x0f)
private let fixedNonce: [UInt8] = [0xff, 0xee, 0xdd, 0xcc, 0xbb, 0xaa, 0x99, 0x88,
                                   0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0x00]

@Suite("AES-Blockfunktion")
struct AESBlockTests {
    /// FIPS-197, Anhang C.1.
    @Test func fips197Vector() throws {
        let cipher = try #require(AESBlockCipher(key: rawKey))
        let plain = Block128(bytes: [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77,
                                     0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff] as [UInt8])
        let expected: [UInt8] = [0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30,
                                 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a]
        let encrypted = cipher.encrypt(plain)
        #expect(encrypted.bytes == expected)
        #expect(cipher.decrypt(encrypted) == plain)
    }

    @Test func rejectsWrongKeySize() {
        #expect(AESBlockCipher(key: [1, 2, 3]) == nil)
    }

    @Test func blockByteAccess() {
        var block = Block128(bytes: Array(UInt8(0)..<16))
        #expect(block[byte: 0] == 0 && block[byte: 9] == 9 && block[byte: 15] == 15)
        block[byte: 3] = 0xAB
        block[byte: 12] = 0xCD
        #expect(block.bytes == [0, 1, 2, 0xAB, 4, 5, 6, 7, 8, 9, 10, 11, 0xCD, 13, 14, 15])
    }
}

@Suite("OCB2 (CryptState)")
struct CryptStateTests {
    /// Testvektoren aus draft-krovetz-ocb-00, wie im Desktop-Client.
    @Test func testVectors() throws {
        let cipher = try #require(AESBlockCipher(key: rawKey))

        let empty = CryptState.ocbEncrypt([], nonce: rawKey, cipher: cipher)
        #expect(empty.success)
        #expect(empty.tag.bytes == [0xBF, 0x31, 0x08, 0x13, 0x07, 0x73, 0xAD, 0x5E,
                                    0xC7, 0x0E, 0xC6, 0x9E, 0x78, 0x75, 0xA7, 0xB0])

        let source = Array(UInt8(0)..<40)
        let long = CryptState.ocbEncrypt(source, nonce: rawKey, cipher: cipher)
        #expect(long.success)
        #expect(long.tag.bytes == [0x9D, 0xB0, 0xCD, 0xF8, 0x80, 0xF7, 0x3E, 0x3E,
                                   0x10, 0xD4, 0xEB, 0x32, 0x17, 0x76, 0x66, 0x88])
        #expect(long.ciphertext == [0xF7, 0x5D, 0x6B, 0xC8, 0xB4, 0xDC, 0x8D, 0x66, 0xB8, 0x36,
                                    0xA2, 0xB0, 0x8B, 0x32, 0xA6, 0x36, 0x9F, 0x1C, 0xD3, 0xC5,
                                    0x22, 0x8D, 0x79, 0xFD, 0x6C, 0x26, 0x7F, 0x5F, 0x6A, 0xA7,
                                    0xB2, 0x31, 0xC7, 0xDF, 0xB9, 0xD5, 0x99, 0x51, 0xAE, 0x9C])
    }

    @Test func authcrypt() throws {
        let cipher = try #require(AESBlockCipher(key: rawKey))
        for length in 0..<128 {
            let source = (0..<length).map { UInt8(truncatingIfNeeded: $0 + 1) }
            let enc = CryptState.ocbEncrypt(source, nonce: fixedNonce, cipher: cipher)
            let dec = CryptState.ocbDecrypt(enc.ciphertext, nonce: fixedNonce, cipher: cipher)
            #expect(enc.success && dec.success)
            #expect(enc.tag == dec.tag)
            #expect(dec.plaintext == source)
        }
    }

    /// Abwehr des Angriffs aus eprint 2019/311, Abschnitt 4.1.
    @Test func xexStarAttack() throws {
        let cipher = try #require(AESBlockCipher(key: rawKey))
        var source = [UInt8](repeating: 0, count: 32)
        source[15] = 16 * 8
        for i in 16..<32 { source[i] = 42 }

        let attackEnc = CryptState.ocbEncrypt(source, nonce: fixedNonce, cipher: cipher,
                                              modifyPlainOnXEXStarAttack: false)
        var encrypted = attackEnc.ciphertext
        encrypted[15] ^= 16 * 8
        var forgedTag = [UInt8](repeating: 0, count: 16)
        for i in 0..<16 { forgedTag[i] = source[16 + i] ^ encrypted[16 + i] }

        let attackDec = CryptState.ocbDecrypt(Array(encrypted[0..<16]), nonce: fixedNonce, cipher: cipher)
        // Der Angriff ist korrekt nachgebildet, wenn das gefälschte Tag passt …
        #expect(attackDec.tag.bytes == forgedTag)
        // … und beide Seiten ihn erkennen.
        #expect(!attackEnc.success)
        #expect(!attackDec.success)

        // Standardverhalten: Bit kippen statt Fehler.
        let enc = CryptState.ocbEncrypt(source, nonce: fixedNonce, cipher: cipher)
        let dec = CryptState.ocbDecrypt(enc.ciphertext, nonce: fixedNonce, cipher: cipher)
        #expect(enc.success && dec.success)
        #expect(enc.tag == dec.tag)
        #expect(source[0] == 0)
        #expect(dec.plaintext[0] == 1)
    }

    @Test func tamperedPacketsAreRejected() {
        let cs = CryptState()
        #expect(cs.setKey(rawKey, clientNonce: fixedNonce, serverNonce: fixedNonce))
        let message = Array("It was a funky funky town!".utf8) + [0]
        var encrypted = cs.encrypt(message)!
        #expect(encrypted.count == message.count + 4)
        for bit in 0..<(message.count * 8) {
            encrypted[bit / 8] ^= UInt8(1 << (bit % 8))
            #expect(cs.decrypt(encrypted) == nil)
            encrypted[bit / 8] ^= UInt8(1 << (bit % 8))
        }
        #expect(cs.decrypt(encrypted) == message)
    }

    private func pair() -> (enc: CryptState, dec: CryptState) {
        let enc = CryptState()
        enc.generateKey()
        enc.setEncryptIV([UInt8](repeating: 0x55, count: 16))
        let dec = CryptState()
        dec.setKey(enc.rawKey, clientNonce: enc.decryptIV, serverNonce: enc.encryptIV)
        return (enc, dec)
    }

    @Test func ivRecovery() throws {
        let (enc, dec) = pair()
        let secret = Array("abcdefghi".utf8) + [0]

        var crypted = try #require(enc.encrypt(secret))
        #expect(dec.decrypt(crypted) == secret)
        // Dieselbe Nonce wird nicht noch einmal angenommen.
        #expect(dec.decrypt(crypted) == nil)

        // Verlorene Pakete überbrücken.
        for _ in 0..<16 { crypted = enc.encrypt(secret)! }
        #expect(dec.decrypt(crypted) != nil)

        // Überlauf des untersten Nonce-Bytes.
        for _ in 0..<128 {
            dec.localStats.lost = 0
            for _ in 0..<15 { crypted = enc.encrypt(secret)! }
            #expect(dec.decrypt(crypted) != nil)
            #expect(dec.localStats.lost == 14)
        }
        #expect(enc.encryptIV == dec.decryptIV)

        // Zu weit gelaufen.
        for _ in 0..<257 { crypted = enc.encrypt(secret)! }
        #expect(dec.decrypt(crypted) == nil)

        // Resync.
        dec.setDecryptIV(enc.encryptIV)
        crypted = enc.encrypt(secret)!
        #expect(dec.decrypt(crypted) != nil)
    }

    @Test func reverseRecovery() {
        let (enc, dec) = pair()
        let secret = Array("abcdefghi".utf8) + [0]

        // Rückwärts bis 30 Pakete, nicht weiter.
        var crypted = (0..<128).map { _ in enc.encrypt(secret)! }
        for i in 0..<30 { #expect(dec.decrypt(crypted[127 - i]) != nil) }
        for i in 30..<128 { #expect(dec.decrypt(crypted[127 - i]) == nil) }
        for i in 0..<30 { #expect(dec.decrypt(crypted[127 - i]) == nil) }

        // Wiederholungsangriff.
        crypted = (0..<512).map { _ in enc.encrypt(secret)! }
        for i in 0..<512 { #expect(dec.decrypt(crypted[i]) != nil) }
        for i in 0..<512 { #expect(dec.decrypt(crypted[i]) == nil) }
    }

    @Test func lateAndLostStatistics() {
        let (enc, dec) = pair()
        let packets = (0..<5).map { _ in enc.encrypt([1, 2, 3])! }
        #expect(dec.decrypt(packets[0]) != nil)
        #expect(dec.decrypt(packets[2]) != nil)   // 1 fehlt
        #expect(dec.localStats.lost == 1)
        #expect(dec.decrypt(packets[1]) != nil)   // kommt verspätet
        #expect(dec.localStats.late == 1)
        // Wie im Desktop-Client wird `lost` nur verringert, solange der
        // Zähler größer als die Korrektur ist.
        #expect(dec.localStats.lost == 1)
        #expect(dec.localStats.good == 3)
    }

    @Test func resyncRequestTiming() {
        let cs = CryptState()
        let start = ContinuousClock.now
        #expect(cs.shouldRequestResync(now: start))
        #expect(!cs.shouldRequestResync(now: start + .seconds(2)))
        #expect(cs.shouldRequestResync(now: start + .seconds(6)))
    }

    @Test func invalidKeyOrMissingKey() {
        let cs = CryptState()
        #expect(!cs.isValid)
        #expect(cs.encrypt([1]) == nil)
        #expect(cs.decrypt([1, 2, 3, 4, 5]) == nil)
        #expect(!cs.setKey([1, 2], clientNonce: fixedNonce, serverNonce: fixedNonce))
    }
}
