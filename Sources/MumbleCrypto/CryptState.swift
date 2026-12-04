// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// Copyright The Mumble Developers (logic of CryptStateOCB2.cpp)
// SPDX-License-Identifier: BSD-3-Clause
//
// OCB-AES128 after Rogaway's draft (public domain, see
// https://www.cs.ucdavis.edu/~rogaway/ocb/license.htm), in the form
// Mumble uses for the voice channel ("OCB2"), including the
// countermeasures from https://eprint.iacr.org/2019/311 section 9.

/// Packet statistics of one direction of the voice channel.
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

/// Encryption state of the UDP voice channel (OCB2-AES128).
///
/// Key and nonces come from the server via `CryptSetup`. Every packet
/// carries a 4-byte header: the lowest byte of the nonce and the first 3
/// bytes of the tag. The nonce is incremented per packet; late, lost and
/// repeated packets are detected as in the desktop client.
///
/// Not thread-safe; belongs to exactly one owner (such as an actor).
public final class CryptState {
    public static let keySize = 16
    public static let nonceSize = 16
    /// Additional bytes per packet.
    public static let overhead = 4

    public private(set) var rawKey: [UInt8] = []
    public private(set) var encryptIV = [UInt8](repeating: 0, count: 16)
    public private(set) var decryptIV = [UInt8](repeating: 0, count: 16)
    private var decryptHistory = [UInt8](repeating: 0, count: 256)
    private var cipher: AESBlockCipher?

    /// Statistics of the received packets.
    public var localStats = PacketStats()
    /// Statistics the server reports about our packets (TCP ping).
    public var remoteStats = PacketStats()
    /// Time of the last successful decryption.
    public private(set) var lastGood: ContinuousClock.Instant?
    /// Time of the last resync request.
    public private(set) var lastResyncRequest: ContinuousClock.Instant?

    public init() {}

    /// `true` as soon as a key is set.
    public var isValid: Bool { cipher != nil }

    /// Sets the key and both nonces as they appear in `CryptSetup`:
    /// `clientNonce` is used for encryption, `serverNonce` for decryption.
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

    /// Generates a random key and nonces (for tests and the server role).
    public func generateKey() {
        var rng = SystemRandomNumberGenerator()
        let random = { (count: Int) in (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) } }
        setKey(random(Self.keySize), clientNonce: random(Self.nonceSize), serverNonce: random(Self.nonceSize))
    }

    /// Sets only the decryption nonce (resync by the server).
    @discardableResult
    public func setDecryptIV(_ iv: [UInt8]) -> Bool {
        guard iv.count == Self.nonceSize else { return false }
        decryptIV = iv
        return true
    }

    /// Sets only the encryption nonce.
    @discardableResult
    public func setEncryptIV(_ iv: [UInt8]) -> Bool {
        guard iv.count == Self.nonceSize else { return false }
        encryptIV = iv
        return true
    }

    // MARK: Packets

    /// Encrypts a packet; the result is 4 bytes longer. `nil` without a key.
    public func encrypt(_ plain: [UInt8]) -> [UInt8]? {
        guard let cipher else { return nil }
        for i in 0..<16 {
            encryptIV[i] &+= 1
            if encryptIV[i] != 0 { break }
        }
        let (encrypted, tag, _) = Self.ocbEncrypt(plain, nonce: encryptIV, cipher: cipher)
        return [encryptIV[0], tag[byte: 0], tag[byte: 1], tag[byte: 2]] + encrypted
    }

    /// Decrypts a packet and checks the tag. `nil` for a wrong tag,
    /// repetition, too large an offset or a missing key.
    public func decrypt(_ packet: [UInt8], now: ContinuousClock.Instant = .now) -> [UInt8]? {
        guard let cipher, packet.count >= Self.overhead else { return nil }

        let saveIV = decryptIV
        let ivByte = packet[0]
        var restore = false
        var lost = 0
        var late = 0

        if decryptIV[0] &+ 1 == ivByte {
            // In the expected order.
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
            // Out of order or repetition.
            var diff = Int(ivByte) - Int(decryptIV[0])
            if diff > 128 {
                diff -= 256
            } else if diff < -128 {
                diff += 256
            }

            if ivByte < decryptIV[0] && diff > -30 && diff < 0 {
                // Late, without wraparound.
                late = 1
                lost = -1
                decryptIV[0] = ivByte
                restore = true
            } else if ivByte > decryptIV[0] && diff > -30 && diff < 0 {
                // Late from the previous round (last 0x02, now 0xff).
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
                // Some packets lost.
                lost = Int(ivByte) - Int(decryptIV[0]) - 1
                decryptIV[0] = ivByte
            } else if ivByte < decryptIV[0] && diff > 0 {
                // Some packets lost, with wraparound.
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

    /// After a decryption failure: `true` if no packet has succeeded for 5 s
    /// and no resync has been requested for 5 s. The caller then sends an
    /// empty `CryptSetup`. Remembers the time.
    public func shouldRequestResync(now: ContinuousClock.Instant = .now,
                                    interval: Duration = .seconds(5)) -> Bool {
        if let lastGood, now - lastGood <= interval { return false }
        if let lastResyncRequest, now - lastResyncRequest <= interval { return false }
        lastResyncRequest = now
        return true
    }

    // MARK: OCB

    /// OCB encryption. `success` is `false` if the plaintext has the shape
    /// of an XEX* attack and `modifyPlainOnXEXStarAttack` is off; if it is
    /// on, a bit in the critical block is flipped instead.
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
            // Countermeasure from eprint 2019/311, section 9: for an attack, the
            // second-to-last block would have to be zero except for the last byte.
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

    /// OCB decryption. `success` is `false` if the last block has the shape
    /// of an XEX* attack; the tag is computed anyway.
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

        // Countermeasure from eprint 2019/311, section 9: in an attack, the
        // decrypted last block would equal `delta ^ len(128)`.
        if tmp.hi == delta.hi && (tmp.lo >> 8) == (delta.lo >> 8) {
            success = false
        }

        delta = delta.times3
        let tag = cipher.encrypt(delta ^ checksum)
        return (output, tag, success)
    }
}
