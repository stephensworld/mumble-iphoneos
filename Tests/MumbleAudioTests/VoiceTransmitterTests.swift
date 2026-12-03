// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol
import Testing
@testable import MumbleAudio

private func silence(_ samples: Int) -> [Float] { [Float](repeating: 0, count: samples) }

private func packets(_ events: [VoiceEncoder.Event]) -> [AudioPacket] {
    events.compactMap { if case .packet(let p) = $0 { p } else { nil } }
}

private func states(_ events: [VoiceEncoder.Event]) -> [Bool] {
    events.compactMap { if case .transmitting(let t) = $0 { t } else { nil } }
}

@Suite("Sprachaktivierung")
struct VoiceActivityDetectorTests {
    @Test func levelOfFullScaleSineIsAboutMinus3dB() {
        #expect(abs(AudioLevel.dbfs(of: sine(frequency: 1000, samples: 480, amplitude: 1)) + 3.01) < 0.1)
        #expect(AudioLevel.dbfs(of: silence(480)) == AudioLevel.floor)
    }

    @Test func detectsSpeechAndHoldsAfterIt() {
        var vad = VoiceActivityDetector(configuration: .init(threshold: -40, minimumSNR: 10, holdFrames: 5))
        for _ in 0..<50 { let r1 = vad.process(sine(frequency: 300, samples: 480, amplitude: 0.001)); #expect(!r1) }
        let r2 = vad.process(sine(frequency: 300, samples: 480, amplitude: 0.3)); #expect(r2)
        // Haltezeit: noch 5 Frames aktiv, dann aus.
        for _ in 0..<5 { let r3 = vad.process(silence(480)); #expect(r3) }
        let r4 = vad.process(silence(480)); #expect(!r4)
    }

    @Test func requiresDistanceToNoiseFloor() {
        // Lautes Rauschen knapp über der Schwelle: nach Anpassung des
        // Grundrauschens zählt nur, was deutlich darüber liegt.
        var vad = VoiceActivityDetector(configuration: .init(threshold: -50, minimumSNR: 10, holdFrames: 0))
        let noise = sine(frequency: 50, samples: 480, amplitude: 0.005)   // ≈ -49 dBFS
        var detected = 0
        for i in 0..<3_000 where vad.process(noise) && i >= 1_000 { detected += 1 }
        #expect(detected == 0)
        #expect(vad.noiseFloor > -60)
        let quiet = vad.process(sine(frequency: 300, samples: 480, amplitude: 0.01))   // ≈ -43 dBFS
        #expect(!quiet)
        let loud = vad.process(sine(frequency: 300, samples: 480, amplitude: 0.1))     // ≈ -23 dBFS
        #expect(loud)
    }

    @Test func steadyLoudNoiseEventuallyStopsTransmission() {
        var vad = VoiceActivityDetector(configuration: .init(threshold: -40, minimumSNR: 10, holdFrames: 10))
        let hum = sine(frequency: 100, samples: 480, amplitude: 0.1)
        let r5 = vad.process(hum); #expect(r5)
        var last = true
        for _ in 0..<12_000 { last = vad.process(hum) }   // 2 Minuten
        #expect(!last)
    }

    @Test func snrCheckCanBeDisabled() {
        var vad = VoiceActivityDetector(configuration: .init(threshold: -30, minimumSNR: 0, holdFrames: 0))
        let r6 = vad.process(sine(frequency: 300, samples: 480, amplitude: 0.01)); #expect(!r6)
        let r7 = vad.process(sine(frequency: 300, samples: 480, amplitude: 0.1)); #expect(r7)
    }
}

@Suite("Senden: Kodieren und Paketieren")
struct VoiceEncoderTests {
    @Test func pushToTalkProducesNumberedPacketsAndTerminator() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .pushToTalk, framesPerPacket: 2))
        // Ohne Taste nichts.
        #expect(encoder.process(sine(frequency: 440, samples: 4_800)).isEmpty)
        encoder.pushToTalk = true
        var events = encoder.process(sine(frequency: 440, samples: 9_600, offset: 4_800))   // 200 ms
        encoder.pushToTalk = false
        events += encoder.process(sine(frequency: 440, samples: 480))

        #expect(states(events) == [true, false])
        let sent = packets(events)
        #expect(sent.count == 11)
        // Frame-Nummern in 10-ms-Schritten, je Paket zwei weiter.
        let numbers = sent.map(\.frameNumber)
        #expect(numbers == Array(stride(from: numbers[0], to: numbers[0] + 22, by: 2)))
        #expect(numbers[0] == 10)
        #expect(sent.dropLast().allSatisfy { !$0.isTerminator })
        #expect(sent.last?.isTerminator == true)
        #expect(sent.allSatisfy { $0.codec == .opus && $0.targetOrContext == 0 })
        for packet in sent {
            #expect(OpusDecoder.sampleCount(of: packet.payload) == 960)
        }
        #expect(!encoder.isTransmitting)
    }

    @Test(arguments: [1, 2, 4, 6])
    func framesPerPacket(_ frames: Int) throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .continuous, framesPerPacket: frames))
        let sent = packets(encoder.process(sine(frequency: 440, samples: 480 * 12 * frames)))
        #expect(sent.count == 12)
        for (index, packet) in sent.enumerated() {
            #expect(packet.frameNumber == UInt64(index * frames))
            #expect(OpusDecoder.sampleCount(of: packet.payload) == 480 * frames)
        }
    }

    @Test func terminatorIsPaddedAndCountedLikeDesktop() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .pushToTalk, framesPerPacket: 4))
        encoder.pushToTalk = true
        var events = encoder.process(sine(frequency: 440, samples: 480 * 5))   // 1 Paket + 1 Frame
        encoder.pushToTalk = false
        events += encoder.process(sine(frequency: 440, samples: 480))
        let sent = packets(events)
        #expect(sent.map(\.frameNumber) == [0, 4])
        #expect(sent[1].isTerminator)
        #expect(OpusDecoder.sampleCount(of: sent[1].payload) == 1_920)
        // Die Auffüllung zählt mit: nächster Beginn ohne Überlappung.
        encoder.pushToTalk = true
        let next = packets(encoder.process(sine(frequency: 440, samples: 480 * 4)))
        #expect(next.first?.frameNumber == 8)
    }

    @Test func voiceActivationSendsOnlyDuringSpeechPlusHold() throws {
        let settings = TransmitSettings(mode: .voiceActivation, framesPerPacket: 2,
                                        voiceActivation: .init(threshold: -40, minimumSNR: 10, holdFrames: 10))
        let encoder = try VoiceEncoder(settings: settings)
        var events = encoder.process(silence(480 * 50))
        #expect(events.isEmpty)
        events = encoder.process(sine(frequency: 440, samples: 480 * 20, amplitude: 0.3))
        events += encoder.process(silence(480 * 30))
        #expect(states(events) == [true, false])
        let sent = packets(events)
        // 20 Frames Sprache + 10 Haltezeit + 1 Endframe (aufgefüllt auf 2).
        #expect(sent.count == 16)
        #expect(sent.last?.isTerminator == true)
    }

    @Test func continuousModeSendsSilenceToo() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .continuous))
        let events = encoder.process(silence(480 * 10))
        #expect(states(events) == [true])
        #expect(packets(events).count == 5)
    }

    @Test func muteStopsTransmissionWithTerminator() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .continuous))
        _ = encoder.process(sine(frequency: 440, samples: 480 * 4))
        encoder.isMuted = true
        let events = encoder.process(sine(frequency: 440, samples: 480 * 10))
        #expect(states(events) == [false])
        #expect(packets(events).count == 1)
        #expect(packets(events).first?.isTerminator == true)
    }

    @Test func finishEndsRunningTransmission() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .pushToTalk, framesPerPacket: 2))
        encoder.pushToTalk = true
        _ = encoder.process(sine(frequency: 440, samples: 480 * 3))
        let events = encoder.finish()
        #expect(states(events) == [false])
        #expect(packets(events).map(\.frameNumber) == [2])
        #expect(packets(events).first?.isTerminator == true)
        #expect(encoder.finish().isEmpty)
        #expect(encoder.pushToTalk)
    }

    @Test func frameCounterRestartsAfterLongSilence() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .pushToTalk))
        encoder.pushToTalk = true
        _ = encoder.process(sine(frequency: 440, samples: 480 * 4))
        encoder.pushToTalk = false
        _ = encoder.process(silence(480 * 600))
        encoder.pushToTalk = true
        let next = packets(encoder.process(sine(frequency: 440, samples: 480 * 2)))
        #expect(next.first?.frameNumber ?? 999 < 100)
    }

    @Test func oddChunkSizesAreReassembled() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .continuous, framesPerPacket: 2))
        let signal = sine(frequency: 440, samples: 480 * 20)
        var events: [VoiceEncoder.Event] = []
        var index = 0
        for size in [1, 333, 1_024, 47, 960, 2_000, 4_000].cycled(until: signal.count) {
            let end = min(signal.count, index + size)
            events += encoder.process(signal[index..<end])
            index = end
        }
        #expect(packets(events).map(\.frameNumber) == Array(stride(from: 0, to: 20, by: 2)))
    }

    @Test func settingsAreNormalized() throws {
        let normalized = TransmitSettings(bitrate: 900_000, framesPerPacket: 5, target: 99).normalized
        #expect(normalized.framesPerPacket == 4 || normalized.framesPerPacket == 6)
        #expect(normalized.bitrate <= 510_000)
        #expect(normalized.bitrate * normalized.framesPerPacket / 800 <= TransmitSettings.maxPayloadBytes)
        #expect(normalized.target == 31)
        #expect(TransmitSettings(bitrate: 100).normalized.bitrate == 6_000)

        let encoder = try VoiceEncoder(settings: .init(mode: .continuous, bitrate: 510_000, framesPerPacket: 6))
        let sent = packets(encoder.process(sine(frequency: 440, samples: 480 * 60)))
        #expect(sent.allSatisfy { $0.payload.count <= TransmitSettings.maxPayloadBytes })
    }

    @Test func networkBandwidthMatchesDesktopFormula() {
        // 40 kbit/s, 20 ms: (20+8+4+1+2+2) Byte * 50 Pakete * 8 Bit.
        #expect(TransmitSettings.networkBandwidth(bitrate: 40_000, framesPerPacket: 2, tunnel: false) == 54_800)
        #expect(TransmitSettings.networkBandwidth(bitrate: 40_000, framesPerPacket: 2, tunnel: true) == 59_600)
        #expect(TransmitSettings.networkBandwidth(bitrate: 24_000, framesPerPacket: 4, tunnel: false) == 31_800)
    }

    @Test func bandwidthLimitLowersBitrateAndLengthensPackets() {
        let settings = TransmitSettings(bitrate: 40_000, framesPerPacket: 2)
        // Ohne oder mit großzügiger Grenze unverändert.
        #expect(settings.limited(toBandwidth: nil, tunnel: false) == settings.normalized)
        #expect(settings.limited(toBandwidth: 0, tunnel: true) == settings.normalized)
        #expect(settings.limited(toBandwidth: 72_000, tunnel: true) == settings.normalized)

        // 32 kbit/s: 40-ms-Pakete, Bitrate auf 24 kbit/s (UDP) bzw. 21 kbit/s (Tunnel).
        let udp = settings.limited(toBandwidth: 32_000, tunnel: false)
        #expect(udp.framesPerPacket == 4)
        #expect(udp.bitrate == 24_000)
        let tcp = settings.limited(toBandwidth: 32_000, tunnel: true)
        #expect(tcp.framesPerPacket == 4)
        #expect(tcp.bitrate == 21_000)
        for (limited, tunnel) in [(udp, false), (tcp, true)] {
            #expect(TransmitSettings.networkBandwidth(bitrate: limited.bitrate, framesPerPacket: limited.framesPerPacket,
                                                      tunnel: tunnel) <= 32_000)
        }

        // 10 ms bei 64 kbit/s: erst 20 ms, dann Bitrate senken.
        let short = TransmitSettings(bitrate: 64_000, framesPerPacket: 1).limited(toBandwidth: 64_000, tunnel: false)
        #expect(short.framesPerPacket == 2)
        #expect(short.bitrate == 49_000)

        // Nie unter 8 kbit/s, auch wenn die Grenze dann überschritten wird.
        let tiny = settings.limited(toBandwidth: 10_000, tunnel: false)
        #expect(tiny.bitrate == TransmitSettings.minimumLimitedBitrate)
        #expect(tiny.framesPerPacket == 4)
        // Eine eingestellte kleinere Bitrate bleibt.
        #expect(TransmitSettings(bitrate: 6_000).limited(toBandwidth: 10_000, tunnel: false).bitrate == 6_000)
    }

    @Test func encoderAppliesBandwidthLimitAndTunnel() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .continuous, bitrate: 40_000, framesPerPacket: 2))
        #expect(encoder.effectiveSettings.bitrate == 40_000)
        encoder.setBandwidthLimit(32_000)
        #expect(encoder.effectiveSettings.bitrate == 24_000)
        #expect(encoder.effectiveSettings.framesPerPacket == 4)
        #expect(encoder.settings.bitrate == 40_000)
        encoder.setUsesTunnel(true)
        #expect(encoder.effectiveSettings.bitrate == 21_000)

        let sent = packets(encoder.process(sine(frequency: 440, samples: 480 * 40)))
        #expect(sent.count == 10)
        #expect(sent.allSatisfy { OpusDecoder.sampleCount(of: $0.payload) == 1_920 })
        // Die Nutzlast folgt der gesenkten Bitrate (400 ms Audio, VBR-Spielraum).
        let payloadBytes = sent.reduce(0) { $0 + $1.payload.count }
        #expect(payloadBytes * 8 * 10 / 4 <= 21_000 * 13 / 10)

        // Neue Einstellungen werden wieder begrenzt; ohne Grenze gilt die eingestellte Rate.
        encoder.update(.init(mode: .continuous, bitrate: 64_000, framesPerPacket: 2))
        #expect(encoder.effectiveSettings.bitrate == 21_000)
        encoder.setBandwidthLimit(nil)
        #expect(encoder.effectiveSettings == encoder.settings)
        #expect(encoder.effectiveSettings.bitrate == 64_000)
    }

    @Test func encodedAudioDecodesToTheSignal() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .continuous, bitrate: 64_000))
        let decoder = try OpusDecoder()
        var out: [Float] = []
        for packet in packets(encoder.process(sine(frequency: 440, samples: 48_000))) {
            out += try decoder.decode(packet.payload)
        }
        #expect(out.count == 48_000)
        // Nach dem Einschwingen nahe am Original (Effektivwert 0,354).
        let rms = (out[4_800...].reduce(0) { $0 + $1 * $1 } / Float(out.count - 4_800)).squareRoot()
        #expect(abs(rms - 0.354) < 0.05)
    }

    @Test func packetsEncodeInBothFormats() throws {
        let encoder = try VoiceEncoder(settings: .init(mode: .pushToTalk))
        encoder.pushToTalk = true
        var sent = packets(encoder.process(sine(frequency: 440, samples: 480 * 4)))
        encoder.pushToTalk = false
        sent += packets(encoder.process(silence(480)))
        #expect(sent.count == 3)
        for format in [UDPPacketFormat.legacy, .protobuf] {
            let client = UDPPacketCodec(format: format, role: .client)
            let server = UDPPacketCodec(format: format, role: .server)
            for packet in sent {
                let bytes = try client.encode(packet)
                if format == .legacy {
                    #expect(bytes[0] == AudioCodec.opus.rawValue << 5)
                }
                guard case .audio(let decoded)? = server.decode(bytes) else {
                    Issue.record("\(format): nicht dekodierbar")
                    continue
                }
                #expect(decoded.frameNumber == packet.frameNumber)
                #expect(decoded.payload == packet.payload)
                #expect(decoded.isTerminator == packet.isTerminator)
                #expect(decoded.targetOrContext == 0)
            }
        }
    }
}

@Suite("Senden: threadsichere Hülle")
struct VoiceTransmitterTests {
    @Test func deliversPacketsAndStatesThroughStreams() async throws {
        let transmitter = try VoiceTransmitter(settings: .init(mode: .pushToTalk))
        transmitter.setPushToTalk(true)
        transmitter.process(sine(frequency: 440, samples: 480 * 6))
        #expect(transmitter.isTransmitting)
        #expect(transmitter.level > -10)
        transmitter.setPushToTalk(false)
        transmitter.process(silence(480))
        transmitter.close()

        var received: [AudioPacket] = []
        for await packet in transmitter.packets { received.append(packet) }
        var changes: [Bool] = []
        for await state in transmitter.transmitStates { changes.append(state) }
        #expect(received.count == 4)
        #expect(received.last?.isTerminator == true)
        #expect(changes == [true, false])
    }

    @Test func muteAndSettingsFromAnotherThread() async throws {
        let transmitter = try VoiceTransmitter(settings: .init(mode: .continuous))
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for _ in 0..<100 { transmitter.process(sine(frequency: 440, samples: 480)) }
            }
            group.addTask {
                for i in 0..<100 {
                    transmitter.setMuted(i % 2 == 0)
                    transmitter.settings.bitrate = 20_000 + i * 100
                }
            }
        }
        transmitter.setMuted(true)
        transmitter.process(silence(480))
        #expect(!transmitter.isTransmitting)
        #expect(transmitter.settings.bitrate == 29_900)
    }
}

private extension Array where Element == Int {
    /// Wiederholt die Größen, bis zusammen `total` erreicht ist.
    func cycled(until total: Int) -> [Int] {
        var result: [Int] = []
        var sum = 0
        var index = 0
        while sum < total {
            result.append(self[index % count])
            sum += self[index % count]
            index += 1
        }
        return result
    }
}
