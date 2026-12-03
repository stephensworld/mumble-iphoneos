// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Ein Rahmen des TCP-Control-Kanals: 2 Byte Typ, 4 Byte Länge (beide
/// Big Endian), danach die Nutzlast.
public struct ControlFrame: Sendable, Equatable {
    /// Größe des Headers in Byte.
    public static let headerSize = 6

    /// Typkennung, wie sie auf der Leitung steht. Unbekannte Typen bleiben
    /// erhalten, damit neuere Server nicht zum Abbruch führen.
    public var rawType: UInt16
    public var payload: [UInt8]

    public init(rawType: UInt16, payload: [UInt8]) {
        self.rawType = rawType
        self.payload = payload
    }

    public init(type: MessageType, payload: [UInt8]) {
        self.init(rawType: type.rawValue, payload: payload)
    }

    /// Bekannter Nachrichtentyp oder `nil`.
    public var type: MessageType? { MessageType(rawValue: rawType) }

    /// Kodierter Rahmen inklusive Header.
    public func encoded() -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(Self.headerSize + payload.count)
        ControlFrameEncoder.appendHeader(rawType: rawType, length: UInt32(payload.count), to: &out)
        out.append(contentsOf: payload)
        return out
    }
}

/// Fehler beim Zerlegen des Control-Datenstroms.
public enum ControlFramingError: Error, Equatable, Sendable {
    /// Der Header kündigt eine Nutzlast an, die größer ist als erlaubt.
    case payloadTooLarge(length: UInt32, limit: UInt32)
}

/// Erzeugt Rahmen für den Control-Kanal.
public enum ControlFrameEncoder {
    public static func encode(rawType: UInt16, payload: [UInt8]) -> [UInt8] {
        ControlFrame(rawType: rawType, payload: payload).encoded()
    }

    public static func encode(type: MessageType, payload: [UInt8]) -> [UInt8] {
        encode(rawType: type.rawValue, payload: payload)
    }

    static func appendHeader(rawType: UInt16, length: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(truncatingIfNeeded: rawType >> 8))
        out.append(UInt8(truncatingIfNeeded: rawType))
        out.append(UInt8(truncatingIfNeeded: length >> 24))
        out.append(UInt8(truncatingIfNeeded: length >> 16))
        out.append(UInt8(truncatingIfNeeded: length >> 8))
        out.append(UInt8(truncatingIfNeeded: length))
    }
}

/// Zerlegt einen Bytestrom in Control-Rahmen.
///
/// Daten können in beliebig großen Stücken angehängt werden; unvollständige
/// Rahmen werden gepuffert, bis sie komplett sind.
public struct ControlFrameDecoder: Sendable {
    /// Obergrenze der Nutzlast. Der Mumble-Server trennt bei Paketen ab
    /// 8 MiB (`0x7fffff`); dieselbe Grenze gilt hier.
    public static let defaultMaximumPayloadLength: UInt32 = 0x7F_FFFF

    public let maximumPayloadLength: UInt32
    private var buffer: [UInt8] = []
    private var readIndex = 0

    public init(maximumPayloadLength: UInt32 = Self.defaultMaximumPayloadLength) {
        self.maximumPayloadLength = maximumPayloadLength
    }

    /// Anzahl gepufferter, noch nicht verarbeiteter Bytes.
    public var bufferedByteCount: Int { buffer.count - readIndex }

    /// Hängt empfangene Bytes an den Puffer an.
    public mutating func append<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        compactIfNeeded()
        buffer.append(contentsOf: bytes)
    }

    /// Liefert den nächsten vollständigen Rahmen oder `nil`, wenn noch Daten fehlen.
    public mutating func nextFrame() throws(ControlFramingError) -> ControlFrame? {
        guard bufferedByteCount >= ControlFrame.headerSize else { return nil }
        let h = readIndex
        let rawType = UInt16(buffer[h]) << 8 | UInt16(buffer[h + 1])
        let length = UInt32(buffer[h + 2]) << 24 | UInt32(buffer[h + 3]) << 16
            | UInt32(buffer[h + 4]) << 8 | UInt32(buffer[h + 5])
        guard length <= maximumPayloadLength else {
            throw .payloadTooLarge(length: length, limit: maximumPayloadLength)
        }
        let total = ControlFrame.headerSize + Int(length)
        guard bufferedByteCount >= total else { return nil }
        let start = h + ControlFrame.headerSize
        let payload = Array(buffer[start..<(start + Int(length))])
        readIndex += total
        if readIndex == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readIndex = 0
        }
        return ControlFrame(rawType: rawType, payload: payload)
    }

    /// Hängt Bytes an und liefert alle dadurch vollständigen Rahmen.
    public mutating func feed<Bytes: Sequence>(_ bytes: Bytes) throws(ControlFramingError) -> [ControlFrame]
    where Bytes.Element == UInt8 {
        append(bytes)
        var frames: [ControlFrame] = []
        while let frame = try nextFrame() {
            frames.append(frame)
        }
        return frames
    }

    private mutating func compactIfNeeded() {
        // Verbrauchte Bytes erst entfernen, wenn sie einen nennenswerten Teil
        // des Puffers ausmachen, damit große Pakete nicht ständig kopiert werden.
        if readIndex > 0 && readIndex >= buffer.count / 2 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
    }
}
