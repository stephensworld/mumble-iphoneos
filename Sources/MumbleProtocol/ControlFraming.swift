// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// A frame of the TCP control channel: 2 bytes type, 4 bytes length (both
/// big endian), followed by the payload.
public struct ControlFrame: Sendable, Equatable {
    /// Header size in bytes.
    public static let headerSize = 6

    /// Type identifier as it appears on the wire. Unknown types are kept so
    /// that newer servers do not cause an abort.
    public var rawType: UInt16
    public var payload: [UInt8]

    public init(rawType: UInt16, payload: [UInt8]) {
        self.rawType = rawType
        self.payload = payload
    }

    public init(type: MessageType, payload: [UInt8]) {
        self.init(rawType: type.rawValue, payload: payload)
    }

    /// Known message type, or `nil`.
    public var type: MessageType? { MessageType(rawValue: rawType) }

    /// Encoded frame including the header.
    public func encoded() -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(Self.headerSize + payload.count)
        ControlFrameEncoder.appendHeader(rawType: rawType, length: UInt32(payload.count), to: &out)
        out.append(contentsOf: payload)
        return out
    }
}

/// Error while splitting the control data stream.
public enum ControlFramingError: Error, Equatable, Sendable {
    /// The header announces a payload larger than allowed.
    case payloadTooLarge(length: UInt32, limit: UInt32)
}

/// Creates frames for the control channel.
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

/// Splits a byte stream into control frames.
///
/// Data can be appended in chunks of any size; incomplete frames are
/// buffered until they are complete.
public struct ControlFrameDecoder: Sendable {
    /// Upper limit for the payload. The Mumble server disconnects on packets of
    /// 8 MiB (`0x7fffff`) and more; the same limit applies here.
    public static let defaultMaximumPayloadLength: UInt32 = 0x7F_FFFF

    public let maximumPayloadLength: UInt32
    private var buffer: [UInt8] = []
    private var readIndex = 0

    public init(maximumPayloadLength: UInt32 = Self.defaultMaximumPayloadLength) {
        self.maximumPayloadLength = maximumPayloadLength
    }

    /// Number of buffered bytes not yet processed.
    public var bufferedByteCount: Int { buffer.count - readIndex }

    /// Appends received bytes to the buffer.
    public mutating func append<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        compactIfNeeded()
        buffer.append(contentsOf: bytes)
    }

    /// Returns the next complete frame, or `nil` if data is still missing.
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

    /// Appends bytes and returns all frames completed by them.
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
        // Only remove consumed bytes once they make up a significant part of
        // the buffer, so that large packets are not copied over and over.
        if readIndex > 0 && readIndex >= buffer.count / 2 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
    }
}
