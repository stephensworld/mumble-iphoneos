// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

#if canImport(AVFoundation)
import Testing
@testable import MumbleAudio

@Suite("Capture ring buffer")
struct CapturePipelineTests {
    private func makePipeline() throws -> CapturePipeline {
        try CapturePipeline(inputSampleRate: 48_000, handler: { _ in })
    }

    @Test func interleavedInputKeepsChannelZero() throws {
        let pipeline = try makePipeline()
        let interleaved: [Float] = [1, -1, 2, -2, 3, -3]
        interleaved.withUnsafeBufferPointer { pipeline.write($0.baseAddress!, frames: 3, stride: 2) }
        #expect(pipeline.takeSamples() == [1, 2, 3])
        #expect(pipeline.takeSamples().isEmpty)
    }

    @Test func readsAcrossTheEndOfTheRing() throws {
        let pipeline = try makePipeline()
        let filler = [Float](repeating: 0.5, count: 47_998)
        filler.withUnsafeBufferPointer { pipeline.write($0.baseAddress!, frames: $0.count) }
        #expect(pipeline.takeSamples().count == 47_998)
        let block: [Float] = [1, 2, 3, 4]
        block.withUnsafeBufferPointer { pipeline.write($0.baseAddress!, frames: 4) }
        #expect(pipeline.takeSamples() == block)
        #expect(pipeline.dropped == 0)
    }

    @Test func countsOverflow() throws {
        let pipeline = try makePipeline()
        let tooMuch = [Float](repeating: 0.1, count: 48_001)
        tooMuch.withUnsafeBufferPointer { pipeline.write($0.baseAddress!, frames: $0.count) }
        #expect(pipeline.takeSamples().count == 48_000)
        #expect(pipeline.dropped == 1)
    }
}
#endif
