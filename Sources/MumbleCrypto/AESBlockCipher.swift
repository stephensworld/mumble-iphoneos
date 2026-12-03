// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(CommonCrypto)
import CommonCrypto
#else
import Crypto
import CryptoExtras
#endif

/// AES-128 als reine Blockfunktion (ein 16-Byte-Block, kein Betriebsmodus).
///
/// Grundbaustein für OCB2. Auf Apple-Plattformen über CommonCrypto (ECB mit
/// je einem wiederverwendeten Cryptor pro Richtung), sonst über die
/// AES-Blockfunktion von swift-crypto (BoringSSL).
final class AESBlockCipher {
    static let keySize = 16
    static let blockSize = 16

#if canImport(CommonCrypto)
    private let encryptor: CCCryptorRef
    private let decryptor: CCCryptorRef
#else
    private let key: SymmetricKey
#endif

    /// - Parameter key: genau 16 Byte.
    init?(key: [UInt8]) {
        guard key.count == Self.keySize else { return nil }
#if canImport(CommonCrypto)
        var enc: CCCryptorRef?
        var dec: CCCryptorRef?
        let encStatus = key.withUnsafeBytes { raw in
            CCCryptorCreate(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            raw.baseAddress, Self.keySize, nil, &enc)
        }
        let decStatus = key.withUnsafeBytes { raw in
            CCCryptorCreate(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            raw.baseAddress, Self.keySize, nil, &dec)
        }
        guard encStatus == kCCSuccess, decStatus == kCCSuccess, let enc, let dec else {
            if let enc { CCCryptorRelease(enc) }
            if let dec { CCCryptorRelease(dec) }
            return nil
        }
        encryptor = enc
        decryptor = dec
#else
        self.key = SymmetricKey(data: key)
#endif
    }

#if canImport(CommonCrypto)
    deinit {
        CCCryptorRelease(encryptor)
        CCCryptorRelease(decryptor)
    }
#endif

    /// Verschlüsselt einen Block.
    func encrypt(_ block: Block128) -> Block128 {
        transform(block, encrypt: true)
    }

    /// Entschlüsselt einen Block.
    func decrypt(_ block: Block128) -> Block128 {
        transform(block, encrypt: false)
    }

    private func transform(_ block: Block128, encrypt: Bool) -> Block128 {
        var bytes = block.bytes
#if canImport(CommonCrypto)
        let cryptor = encrypt ? encryptor : decryptor
        var output = [UInt8](repeating: 0, count: Self.blockSize)
        var moved = 0
        let status = bytes.withUnsafeBytes { input in
            output.withUnsafeMutableBytes { out in
                CCCryptorUpdate(cryptor, input.baseAddress, Self.blockSize, out.baseAddress, Self.blockSize, &moved)
            }
        }
        precondition(status == kCCSuccess && moved == Self.blockSize, "AES-Blockoperation fehlgeschlagen")
        bytes = output
#else
        do {
            if encrypt {
                try AES.permute(&bytes, key: key)
            } else {
                try AES.inversePermute(&bytes, key: key)
            }
        } catch {
            preconditionFailure("AES-Blockoperation fehlgeschlagen: \(error)")
        }
#endif
        return Block128(bytes: bytes)
    }
}

/// 128-Bit-Block, als zwei 64-Bit-Hälften in Big-Endian-Lesart (Byte 0 ist
/// das höchstwertige Byte von `hi`).
struct Block128: Equatable {
    var hi: UInt64
    var lo: UInt64

    static let zero = Block128(hi: 0, lo: 0)

    init(hi: UInt64, lo: UInt64) {
        self.hi = hi
        self.lo = lo
    }

    /// Liest 16 Byte ab `offset`; fehlende Bytes werden mit 0 aufgefüllt.
    init<C: RandomAccessCollection>(bytes: C, offset: Int = 0, count: Int = 16) where C.Element == UInt8, C.Index == Int {
        var hi: UInt64 = 0
        var lo: UInt64 = 0
        let start = bytes.startIndex + offset
        for i in 0..<16 {
            let byte: UInt64 = i < count ? UInt64(bytes[start + i]) : 0
            if i < 8 {
                hi |= byte << (56 - 8 * UInt64(i))
            } else {
                lo |= byte << (56 - 8 * UInt64(i - 8))
            }
        }
        self.hi = hi
        self.lo = lo
    }

    var bytes: [UInt8] {
        var result = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            result[i] = UInt8(truncatingIfNeeded: hi >> (56 - 8 * UInt64(i)))
            result[i + 8] = UInt8(truncatingIfNeeded: lo >> (56 - 8 * UInt64(i)))
        }
        return result
    }

    /// Byte an Position `index` (0 bis 15).
    subscript(byte index: Int) -> UInt8 {
        get {
            index < 8
                ? UInt8(truncatingIfNeeded: hi >> (56 - 8 * UInt64(index)))
                : UInt8(truncatingIfNeeded: lo >> (56 - 8 * UInt64(index - 8)))
        }
        set {
            if index < 8 {
                let shift = 56 - 8 * UInt64(index)
                hi = (hi & ~(0xFF << shift)) | (UInt64(newValue) << shift)
            } else {
                let shift = 56 - 8 * UInt64(index - 8)
                lo = (lo & ~(0xFF << shift)) | (UInt64(newValue) << shift)
            }
        }
    }

    static func ^ (lhs: Block128, rhs: Block128) -> Block128 {
        Block128(hi: lhs.hi ^ rhs.hi, lo: lhs.lo ^ rhs.lo)
    }

    static func ^= (lhs: inout Block128, rhs: Block128) {
        lhs = lhs ^ rhs
    }

    /// Multiplikation mit x in GF(2^128) (OCB: "S2").
    var times2: Block128 {
        let carry = hi >> 63
        return Block128(hi: (hi << 1) | (lo >> 63), lo: (lo << 1) ^ (carry * 0x87))
    }

    /// Multiplikation mit x+1 in GF(2^128) (OCB: "S3").
    var times3: Block128 {
        self ^ times2
    }
}
