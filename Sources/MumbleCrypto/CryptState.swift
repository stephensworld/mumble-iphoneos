// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// Copyright The Mumble Developers (Logik von CryptStateOCB2.cpp)
// SPDX-License-Identifier: BSD-3-Clause
//
// OCB-AES128 nach dem Entwurf von Rogaway (gemeinfrei, siehe
// https://www.cs.ucdavis.edu/~rogaway/ocb/license.htm), in der Form, die
// Mumble für den Sprachkanal verwendet ("OCB2"), einschließlich der
// Gegenmaßnahmen aus https://eprint.iacr.org/2019/311 Abschnitt 9.

/// Paketstatistik einer Richtung des Sprachkanals.
public struct PacketStats: Sendable, Equatable {
    public var good: UInt32 = 0
    public var late: UInt32 = 0
    public var lost: UInt32 = 0
    public var resync: UInt32 = 0

    public init(good: UInt32 = 0, late: UInt32 = 0, lost: UInt32 = 0, resync: UInt32 = 0) {
        self.good = good
        self.late = late
        self.lost = lost
        self.resync = resync
    }
}

/// Verschlüsselungszustand des UDP-Sprachkanals (OCB2-AES128).
///
/// Schlüssel und Nonces kommen vom Server per `CryptSetup`. Jedes Paket
/// trägt 4 Byte Kopf: das niedrigste Byte der Nonce und die ersten 3 Byte
/// des Tags. Die Nonce wird je Paket hochgezählt; späte, verlorene und
/// wiederholte Pakete werden wie im Desktop-Client erkannt.
///
/// Nicht threadsicher; gehört genau einem Besitzer (etwa einem Actor).
public final class CryptState {
    public static let keySize = 16
    public static let nonceSize = 16
    /// Zusätzliche Bytes pro Paket.
    public static let overhead = 4

    public private(set) var rawKey: [UInt8] = []
    public private(set) var encryptIV = [UInt8](repeating: 0, count: 16)
    public private(set) var decryptIV = [UInt8](repeating: 0, count: 16)
    private var decryptHistory = [UInt8](repeating: 0, count: 256)
    private var cipher: AESBlockCipher?

    /// Statistik der empfangenen Pakete.
    public var localStats = PacketStats()
    /// Statistik, die der Server über unsere Pakete meldet (TCP-Ping).
    public var remoteStats = PacketStats()
    /// Zeitpunkt der letzten erfolgreichen Entschlüsselung.
    public private(set) var lastGood: ContinuousClock.Instant?
    /// Zeitpunkt der letzten Resync-Anforderung.
    public private(set) var lastResyncRequest: ContinuousClock.Instant?

    public init() {}

    /// `true`, sobald ein Schlüssel gesetzt ist.
    public var isValid: Bool { cipher != nil }

    /// Setzt Schlüssel und beide Nonces, wie sie in `CryptSetup` stehen:
    /// `clientNonce` dient zum Verschlüsseln, `serverNonce` zum Entschlüsseln.
    @discardableResult
    public func setKey(_ key: [UInt8], clientNonce: [UInt8], serverNonce: [UInt8]) -> Bool {
        guard key.count == Self.keySize, clientNonce.count == Self.nonceSize, serverNonce.count == Self.nonceSize,
              let cipher = AESBlockCipher(key: key)
        else { return false }
        self.cipher = cipher
        rawKey = key
        encryptIV = clientNonce
        decryptIV = serverNonce
        decryptHistory = [UInt8](repeating: 0, count: 256)
        return true
    }

    /// Erzeugt zufälligen Schlüssel und Nonces (für Tests und Serverrolle).
    public func generateKey() {
        var rng = SystemRandomNumberGenerator()
        let random = { (count: Int) in (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) } }
        setKey(random(Self.keySize), clientNonce: random(Self.nonceSize), serverNonce: random(Self.nonceSize))
    }

    /// Setzt nur die Entschlüsselungs-Nonce (Resync durch den Server).
    @discardableResult
    public func setDecryptIV(_ iv: [UInt8]) -> Bool {
        guard iv.count == Self.nonceSize else { return false }
        decryptIV = iv
        return true
    }

    /// Setzt nur die Verschlüsselungs-Nonce.
    @discardableResult
    public func setEncryptIV(_ iv: [UInt8]) -> Bool {
        guard iv.count == Self.nonceSize else { return false }
        encryptIV = iv
        return true
    }

    // MARK: Pakete

    /// Verschlüsselt ein Paket; Ergebnis ist 4 Byte länger. `nil` ohne Schlüssel.
    public func encrypt(_ plain: [UInt8]) -> [UInt8]? {
        guard let cipher else { return nil }
        for i in 0..<16 {
            encryptIV[i] &+= 1
            if encryptIV[i] != 0 { break }
        }
        let (encrypted, tag, _) = Self.ocbEncrypt(plain, nonce: encryptIV, cipher: cipher)
        return [encryptIV[0], tag[byte: 0], tag[byte: 1], tag[byte: 2]] + encrypted
    }

    /// Entschlüsselt ein Paket und prüft das Tag. `nil` bei falschem Tag,
    /// Wiederholung, zu großem Versatz oder fehlendem Schlüssel.
    public func decrypt(_ packet: [UInt8], now: ContinuousClock.Instant = .now) -> [UInt8]? {
        guard let cipher, packet.count >= Self.overhead else { return nil }

        let saveIV = decryptIV
        let ivByte = packet[0]
        var restore = false
        var lost = 0
        var late = 0

        if decryptIV[0] &+ 1 == ivByte {
            // In der erwarteten Reihenfolge.
            if ivByte > decryptIV[0] {
                decryptIV[0] = ivByte
            } else if ivByte < decryptIV[0] {
                decryptIV[0] = ivByte
                for i in 1..<16 {
                    decryptIV[i] &+= 1
                    if decryptIV[i] != 0 { break }
                }
            } else {
                return nil
            }
        } else {
            // Außer der Reihe oder Wiederholung.
            var diff = Int(ivByte) - Int(decryptIV[0])
            if diff > 128 {
                diff -= 256
            } else if diff < -128 {
                diff += 256
            }

            if ivByte < decryptIV[0] && diff > -30 && diff < 0 {
                // Verspätet, ohne Überlauf.
                late = 1
                lost = -1
                decryptIV[0] = ivByte
                restore = true
            } else if ivByte > decryptIV[0] && diff > -30 && diff < 0 {
                // Verspätet aus der vorigen Runde (zuletzt 0x02, jetzt 0xff).
                late = 1
                lost = -1
                decryptIV[0] = ivByte
                for i in 1..<16 {
                    let before = decryptIV[i]
                    decryptIV[i] &-= 1
                    if before != 0 { break }
                }
                restore = true
            } else if ivByte > decryptIV[0] && diff > 0 {
                // Einige Pakete verloren.
                lost = Int(ivByte) - Int(decryptIV[0]) - 1
                decryptIV[0] = ivByte
            } else if ivByte < decryptIV[0] && diff > 0 {
                // Einige Pakete verloren, mit Überlauf.
                lost = 256 - Int(decryptIV[0]) + Int(ivByte) - 1
                decryptIV[0] = ivByte
                for i in 1..<16 {
                    decryptIV[i] &+= 1
                    if decryptIV[i] != 0 { break }
                }
            } else {
                return nil
            }

            if decryptHistory[Int(decryptIV[0])] == decryptIV[1] {
                decryptIV = saveIV
                return nil
            }
        }

        let body = Array(packet[Self.overhead...])
        let (plain, tag, success) = Self.ocbDecrypt(body, nonce: decryptIV, cipher: cipher)
        guard success, tag[byte: 0] == packet[1], tag[byte: 1] == packet[2], tag[byte: 2] == packet[3] else {
            decryptIV = saveIV
            return nil
        }
        decryptHistory[Int(decryptIV[0])] = decryptIV[1]

        if restore {
            decryptIV = saveIV
        }

        localStats.good &+= 1
        if late > 0 {
            localStats.late &+= UInt32(late)
        } else if Int(localStats.late) > abs(late) {
            localStats.late -= UInt32(abs(late))
        }
        if lost > 0 {
            localStats.lost &+= UInt32(lost)
        } else if Int(localStats.lost) > abs(lost) {
            localStats.lost -= UInt32(abs(lost))
        }
        lastGood = now
        return plain
    }

    /// Nach einem Entschlüsselungsfehler: `true`, wenn seit 5 s kein Paket
    /// gelungen ist und seit 5 s kein Resync angefordert wurde. Der Aufrufer
    /// sendet dann ein leeres `CryptSetup`. Merkt sich den Zeitpunkt.
    public func shouldRequestResync(now: ContinuousClock.Instant = .now,
                                    interval: Duration = .seconds(5)) -> Bool {
        if let lastGood, now - lastGood <= interval { return false }
        if let lastResyncRequest, now - lastResyncRequest <= interval { return false }
        lastResyncRequest = now
        return true
    }

    // MARK: OCB

    /// OCB-Verschlüsselung. `success` ist `false`, wenn der Klartext die
    /// Form eines XEX*-Angriffs hat und `modifyPlainOnXEXStarAttack` aus ist;
    /// ist es an, wird stattdessen ein Bit im kritischen Block gekippt.
    static func ocbEncrypt(_ plain: [UInt8], nonce: [UInt8], cipher: AESBlockCipher,
                           modifyPlainOnXEXStarAttack: Bool = true)
        -> (ciphertext: [UInt8], tag: Block128, success: Bool)
    {
        var success = true
        var delta = cipher.encrypt(Block128(bytes: nonce))
        var checksum = Block128.zero
        var output: [UInt8] = []
        output.reserveCapacity(plain.count)

        var offset = 0
        var length = plain.count
        while length > 16 {
            // Gegenmaßnahme aus eprint 2019/311, Abschnitt 9: Für einen
            // Angriff müsste der vorletzte Block bis auf das letzte Byte null sein.
            var flipABit = false
            if length - 16 <= 16 {
                var sum: UInt8 = 0
                for i in 0..<15 { sum |= plain[offset + i] }
                if sum == 0 {
                    if modifyPlainOnXEXStarAttack {
                        flipABit = true
                    } else {
                        success = false
                    }
                }
            }

            let block = Block128(bytes: plain, offset: offset)
            delta = delta.times2
            var tmp = delta ^ block
            if flipABit { tmp[byte: 0] ^= 1 }
            tmp = cipher.encrypt(tmp)
            output += (delta ^ tmp).bytes
            checksum ^= block
            if flipABit { checksum[byte: 0] ^= 1 }

            length -= 16
            offset += 16
        }

        delta = delta.times2
        let pad = cipher.encrypt(Block128(hi: 0, lo: UInt64(length * 8)) ^ delta)
        var tmp = Block128(bytes: plain, offset: offset, count: length)
        for i in length..<16 { tmp[byte: i] = pad[byte: i] }
        checksum ^= tmp
        tmp = pad ^ tmp
        output += tmp.bytes.prefix(length)

        delta = delta.times3
        let tag = cipher.encrypt(delta ^ checksum)
        return (output, tag, success)
    }

    /// OCB-Entschlüsselung. `success` ist `false`, wenn der letzte Block die
    /// Form eines XEX*-Angriffs hat; das Tag wird trotzdem berechnet.
    static func ocbDecrypt(_ encrypted: [UInt8], nonce: [UInt8], cipher: AESBlockCipher)
        -> (plaintext: [UInt8], tag: Block128, success: Bool)
    {
        var success = true
        var delta = cipher.encrypt(Block128(bytes: nonce))
        var checksum = Block128.zero
        var output: [UInt8] = []
        output.reserveCapacity(encrypted.count)

        var offset = 0
        var length = encrypted.count
        while length > 16 {
            delta = delta.times2
            var tmp = delta ^ Block128(bytes: encrypted, offset: offset)
            tmp = cipher.decrypt(tmp)
            let plain = delta ^ tmp
            output += plain.bytes
            checksum ^= plain
            length -= 16
            offset += 16
        }

        delta = delta.times2
        let pad = cipher.encrypt(Block128(hi: 0, lo: UInt64(length * 8)) ^ delta)
        var tmp = Block128(bytes: encrypted, offset: offset, count: length)
        tmp ^= pad
        checksum ^= tmp
        output += tmp.bytes.prefix(length)

        // Gegenmaßnahme aus eprint 2019/311, Abschnitt 9: Bei einem Angriff
        // wäre der entschlüsselte letzte Block gleich `delta ^ len(128)`.
        if tmp.hi == delta.hi && (tmp.lo >> 8) == (delta.lo >> 8) {
            success = false
        }

        delta = delta.times3
        let tag = cipher.encrypt(delta ^ checksum)
        return (output, tag, success)
    }
}
