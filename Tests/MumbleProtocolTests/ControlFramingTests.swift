// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleProtocol

@Suite("TCP-Framing")
struct ControlFramingTests {
    @Test func headerIsBigEndianTypeAndLength() {
        let bytes = ControlFrameEncoder.encode(type: .userState, payload: [0xAA, 0xBB, 0xCC])
        #expect(bytes == [0x00, 0x09, 0x00, 0x00, 0x00, 0x03, 0xAA, 0xBB, 0xCC])
    }

    @Test func largeLengthUsesAllFourBytes() {
        let payload = [UInt8](repeating: 7, count: 0x01_02_03)
        let bytes = ControlFrameEncoder.encode(rawType: 0x0102, payload: payload)
        #expect(Array(bytes.prefix(6)) == [0x01, 0x02, 0x00, 0x01, 0x02, 0x03])
        #expect(bytes.count == 6 + payload.count)
    }

    @Test func emptyPayload() throws {
        var decoder = ControlFrameDecoder()
        let frames = try decoder.feed(ControlFrameEncoder.encode(type: .ping, payload: []))
        #expect(frames == [ControlFrame(type: .ping, payload: [])])
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test func roundTripSeveralFramesInOneChunk() throws {
        let a = ControlFrame(type: .version, payload: [1, 2, 3])
        let b = ControlFrame(type: .serverSync, payload: [])
        let c = ControlFrame(rawType: 999, payload: [9])
        var decoder = ControlFrameDecoder()
        let frames = try decoder.feed(a.encoded() + b.encoded() + c.encoded())
        #expect(frames == [a, b, c])
        #expect(frames[2].type == nil)
    }

    @Test func byteByByteDelivery() throws {
        let a = ControlFrame(type: .textMessage, payload: Array("Hallo DL4STE".utf8))
        let b = ControlFrame(type: .channelState, payload: [0x08, 0x05])
        let stream = a.encoded() + b.encoded()
        var decoder = ControlFrameDecoder()
        var frames: [ControlFrame] = []
        for byte in stream {
            frames += try decoder.feed([byte])
        }
        #expect(frames == [a, b])
        #expect(decoder.bufferedByteCount == 0)
    }

    @Test(arguments: [1, 2, 5, 6, 7, 13, 64])
    func arbitraryChunkSizes(chunk: Int) throws {
        let originals = (0..<20).map { i in
            ControlFrame(rawType: UInt16(i % 27), payload: [UInt8](repeating: UInt8(i), count: i * 11))
        }
        let stream = originals.flatMap { $0.encoded() }
        var decoder = ControlFrameDecoder()
        var frames: [ControlFrame] = []
        var index = 0
        while index < stream.count {
            let end = min(index + chunk, stream.count)
            frames += try decoder.feed(stream[index..<end])
            index = end
        }
        #expect(frames == originals)
    }

    @Test func partialHeaderStaysBuffered() throws {
        var decoder = ControlFrameDecoder()
        let bytes = ControlFrame(type: .ping, payload: [1, 2]).encoded()
        #expect(try decoder.feed(bytes.prefix(4)).isEmpty)
        #expect(decoder.bufferedByteCount == 4)
        #expect(try decoder.feed(bytes.dropFirst(4).prefix(3)).isEmpty)
        #expect(try decoder.feed(bytes.dropFirst(7)).count == 1)
    }

    @Test func oversizedPayloadIsRejected() {
        var decoder = ControlFrameDecoder(maximumPayloadLength: 100)
        decoder.append([0x00, 0x01, 0x00, 0x00, 0x00, 101])
        #expect(throws: ControlFramingError.payloadTooLarge(length: 101, limit: 100)) {
            try decoder.nextFrame()
        }
    }

    @Test func defaultLimitMatchesServer() {
        var decoder = ControlFrameDecoder()
        decoder.append([0x00, 0x01, 0x00, 0x80, 0x00, 0x00])
        #expect(throws: ControlFramingError.self) { try decoder.nextFrame() }
    }
}
