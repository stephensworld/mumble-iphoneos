// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// Copyright The Mumble Developers (Kodierung nach PacketDataStream.h)
// SPDX-License-Identifier: BSD-3-Clause

/// Variable Ganzzahlkodierung des alten UDP-Formats (`PacketDataStream` im
/// Desktop-Client). Nicht zu verwechseln mit Protobuf-Varints: die Länge
/// steht in den höchsten Bits des ersten Bytes, die Bytes folgen in
/// Big-Endian-Reihenfolge.
///
/// | erstes Byte | Bedeutung |
/// |---|---|
/// | `0xxxxxxx` | 7 Bit |
/// | `10xxxxxx` + 1 Byte | 14 Bit |
/// | `110xxxxx` + 2 Byte | 21 Bit |
/// | `1110xxxx` + 3 Byte | 28 Bit |
/// | `111100__` + 4 Byte | 32 Bit |
/// | `111101__` + 8 Byte | 64 Bit |
/// | `111110__` + Varint | negativer Wert (bitweise invertiert) |
/// | `111111xx` | -1 bis -4 |
public enum LegacyVarint {
    public static func encode(_ value: UInt64, into buffer: inout [UInt8]) {
        var i = value
        if i & 0x8000_0000_0000_0000 != 0 && ~i < 0x1_0000_0000 {
            i = ~i
            if i <= 0x3 {
                buffer.append(0xFC | UInt8(i))
                return
            }
            buffer.append(0xF8)
        }
        if i < 0x80 {
            buffer.append(UInt8(i))
        } else if i < 0x4000 {
            buffer.append(UInt8((i >> 8) | 0x80))
            buffer.append(UInt8(i & 0xFF))
        } else if i < 0x20_0000 {
            buffer.append(UInt8((i >> 16) | 0xC0))
            buffer.append(UInt8((i >> 8) & 0xFF))
            buffer.append(UInt8(i & 0xFF))
        } else if i < 0x1000_0000 {
            buffer.append(UInt8((i >> 24) | 0xE0))
            buffer.append(UInt8((i >> 16) & 0xFF))
            buffer.append(UInt8((i >> 8) & 0xFF))
            buffer.append(UInt8(i & 0xFF))
        } else if i < 0x1_0000_0000 {
            buffer.append(0xF0)
            for shift in stride(from: 24, through: 0, by: -8) {
                buffer.append(UInt8((i >> UInt64(shift)) & 0xFF))
            }
        } else {
            buffer.append(0xF4)
            for shift in stride(from: 56, through: 0, by: -8) {
                buffer.append(UInt8((i >> UInt64(shift)) & 0xFF))
            }
        }
    }

    public static func encode(_ value: UInt64) -> [UInt8] {
        var buffer: [UInt8] = []
        encode(value, into: &buffer)
        return buffer
    }
}

/// Lesecursor über ein Paket im alten Format.
public struct LegacyPacketReader {
    public let bytes: [UInt8]
    public private(set) var offset: Int
    /// `false`, sobald über das Ende hinaus gelesen wurde.
    public private(set) var isValid = true

    public init(_ bytes: [UInt8], offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    public var remaining: Int { max(0, bytes.count - offset) }

    public mutating func nextByte() -> UInt8 {
        guard offset < bytes.count else {
            isValid = false
            return 0
        }
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func readVarint() -> UInt64 {
        readVarint(depth: 0)
    }

    private mutating func readVarint(depth: Int) -> UInt64 {
        let v = UInt64(nextByte())
        if v & 0x80 == 0x00 {
            return v & 0x7F
        }
        if v & 0xC0 == 0x80 {
            return (v & 0x3F) << 8 | UInt64(nextByte())
        }
        if v & 0xF0 == 0xF0 {
            switch v & 0xFC {
            case 0xF0:
                return readBigEndian(count: 4)
            case 0xF4:
                return readBigEndian(count: 8)
            case 0xF8:
                guard depth < 8 else {
                    isValid = false
                    return 0
                }
                return ~readVarint(depth: depth + 1)
            case 0xFC:
                return ~(v & 0x03)
            default:
                isValid = false
                return 0
            }
        }
        if v & 0xF0 == 0xE0 {
            return (v & 0x0F) << 24 | readBigEndian(count: 3)
        }
        if v & 0xE0 == 0xC0 {
            return (v & 0x1F) << 16 | readBigEndian(count: 2)
        }
        isValid = false
        return 0
    }

    private mutating func readBigEndian(count: Int) -> UInt64 {
        var result: UInt64 = 0
        for _ in 0..<count { result = result << 8 | UInt64(nextByte()) }
        return result
    }

    /// Liest `count` Bytes; bei zu kurzem Paket den Rest und markiert ungültig.
    public mutating func read(count: Int) -> [UInt8] {
        let available = min(count, remaining)
        if available < count { isValid = false }
        defer { offset += available }
        return Array(bytes[offset..<(offset + available)])
    }

    /// 32-Bit-Gleitkommazahl in Little-Endian (wie `PacketDataStream`).
    public mutating func readFloat() -> Float {
        let raw = read(count: 4)
        guard raw.count == 4 else { return 0 }
        let bits = UInt32(raw[0]) | UInt32(raw[1]) << 8 | UInt32(raw[2]) << 16 | UInt32(raw[3]) << 24
        return Float(bitPattern: bits)
    }
}
