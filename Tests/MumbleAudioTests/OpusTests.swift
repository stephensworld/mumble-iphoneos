// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import MumbleAudio

/// Sinuston bei 48 kHz.
func sine(frequency: Double, samples: Int, offset: Int = 0, amplitude: Float = 0.5) -> [Float] {
    (0..<samples).map { i in
        amplitude * Float(sin(2 * Double.pi * frequency * Double(i + offset) / Double(MumbleAudioFormat.sampleRate)))
    }
}

func rms(_ samples: some Collection<Float>) -> Float {
    guard !samples.isEmpty else { return 0 }
    return (samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
}

@Suite("Opus")
struct OpusTests {
    @Test func roundTripPreservesSignal() throws {
        let encoder = try OpusEncoder()
        encoder.bitrate = 40_000
        try encoder.setSignalVoice()
        let decoder = try OpusDecoder()

        var output: [Float] = []
        var input: [Float] = []
        for frame in 0..<50 {
            let pcm = sine(frequency: 440, samples: 960, offset: frame * 960)
            input += pcm
            let packet = try encoder.encode(pcm)
            #expect(!packet.isEmpty && packet.count < 400)
            #expect(OpusDecoder.sampleCount(of: packet) == 960)
            output += try decoder.decode(packet)
        }
        #expect(output.count == input.count)
        #expect(encoder.bitrate == 40_000)

        // Opus hat eine Verzögerung von einigen Millisekunden; die Energie
        // des eingeschwungenen Teils muss aber erhalten bleiben.
        let steadyIn = rms(input[9600...])
        let steadyOut = rms(output[9600...])
        #expect(abs(steadyOut - steadyIn) / steadyIn < 0.2)

        // Und der Ton ist derselbe: Korrelation bei bester Verschiebung.
        var best: Float = 0
        for lag in 0..<480 {
            var sum: Float = 0
            for i in 9600..<(input.count - 480) { sum += input[i] * output[i + lag] }
            best = max(best, sum)
        }
        let energy = input[9600..<(input.count - 480)].reduce(0) { $0 + $1 * $1 }
        #expect(best / energy > 0.9)
    }

    @Test func lossConcealmentProducesRequestedLength() throws {
        let encoder = try OpusEncoder()
        let decoder = try OpusDecoder()
        _ = try decoder.decode(try encoder.encode(sine(frequency: 300, samples: 960)))
        #expect(try decoder.decodeLoss().count == 480)
        #expect(try decoder.decodeLoss(samples: 960).count == 960)
    }

    @Test func invalidInputThrows() throws {
        let encoder = try OpusEncoder()
        #expect(throws: OpusError.self) { try encoder.encode([Float](repeating: 0, count: 100)) }
        let decoder = try OpusDecoder()
        #expect(throws: OpusError.self) { try decoder.decode([0xFF, 0xFF, 0xFF]) }
        #expect(OpusError(code: -1).description.isEmpty == false)
    }
}
