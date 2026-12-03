// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import MumbleProtocol
import Testing
@testable import MumbleAudio

@Suite("Empfang pro Sprecher")
struct VoiceReceiverTests {
    private func packets(session: UInt32, count: Int, startFrame: UInt64 = 0, frequency: Double = 440,
                         terminate: Bool = true) throws -> [AudioPacket] {
        let encoder = try OpusEncoder()
        return try (0..<count).map { i in
            let payload = try encoder.encode(sine(frequency: frequency, samples: 960, offset: i * 960))
            return AudioPacket(senderSession: session, frameNumber: startFrame + UInt64(i * 2), payload: payload,
                               isTerminator: terminate && i == count - 1)
        }
    }

    @Test func decodesTwoSpeakersSeparately() async throws {
        let receiver = VoiceReceiver()
        let a = try packets(session: 1, count: 10, frequency: 440)
        let b = try packets(session: 2, count: 10, frequency: 880)
        // Pakete kommen im 20-ms-Takt, wie vom Server.
        for i in 0..<10 {
            await receiver.receive(a[i])
            await receiver.receive(b[i])
            await receiver.tick()
            await receiver.tick()
        }
        for _ in 0..<20 { await receiver.tick() }
        await receiver.finish()

        var samples: [UInt32: Int] = [:]
        var last: Set<UInt32> = []
        for await frame in receiver.frames {
            samples[frame.session, default: 0] += frame.samples.count
            #expect(frame.sampleRate == 48_000)
            #expect(!frame.isConcealed)
            if frame.isLastFrame { last.insert(frame.session) }
        }
        #expect(samples[1] == 9_600)
        #expect(samples[2] == 9_600)
        #expect(last == [1, 2])

        var changes: [TalkStateChange] = []
        for await change in receiver.talkStateChanges { changes.append(change) }
        #expect(changes.filter { $0.session == 1 }.map(\.isTalking) == [true, false])
        #expect(changes.filter { $0.session == 2 }.map(\.isTalking) == [true, false])
    }

    @Test func outputIsPacedByClock() async throws {
        let receiver = VoiceReceiver()
        for packet in try packets(session: 5, count: 10) { await receiver.receive(packet) }
        // 10 Takte = 100 ms: höchstens 100 ms plus ein Paket Vorlauf.
        for _ in 0..<10 { await receiver.tick() }
        await receiver.finish()
        var total = 0
        for await frame in receiver.frames { total += frame.samples.count }
        #expect(total >= 4_800 && total <= 5_760)
    }

    @Test func missingPacketIsConcealed() async throws {
        let receiver = VoiceReceiver()
        var all = try packets(session: 3, count: 6)
        all.remove(at: 2)
        for packet in all { await receiver.receive(packet) }
        for _ in 0..<20 { await receiver.tick() }
        await receiver.finish()
        var concealed = 0
        var total = 0
        for await frame in receiver.frames {
            total += frame.samples.count
            if frame.isConcealed { concealed += frame.samples.count }
        }
        #expect(concealed == 960)
        #expect(total == 6 * 960)
    }

    /// 20-ms-Pakete im 10-ms-Takt; Paket 5 kommt 30 ms zu spät, nach dem
    /// Vorrat. Es wird trotzdem dekodiert, nicht als verspätet verworfen;
    /// verschleiert wird nur die Wartezeit.
    @Test func latePacketDuringUnderrunIsStillDecoded() async throws {
        let receiver = VoiceReceiver()
        let all = try packets(session: 4, count: 10)
        var arrivals = (0..<10).map { $0 * 2 }
        arrivals[5] += 3
        for tick in 0..<60 {
            for (index, at) in arrivals.enumerated() where at == tick { await receiver.receive(all[index]) }
            await receiver.tick()
        }
        let stats = await receiver.statistics(for: 4)
        await receiver.finish()
        var concealed = 0
        var decoded = 0
        for await frame in receiver.frames {
            if frame.isConcealed { concealed += frame.samples.count } else { decoded += frame.samples.count }
        }
        #expect(decoded == 10 * 960)
        #expect(concealed > 0 && concealed <= 960)
        #expect(stats?.late == 0)
    }

    @Test func endsTalkingWithoutTerminator() async throws {
        let receiver = VoiceReceiver()
        for packet in try packets(session: 9, count: 4, terminate: false) { await receiver.receive(packet) }
        for _ in 0..<40 { await receiver.tick() }
        await receiver.finish()
        var changes: [Bool] = []
        for await change in receiver.talkStateChanges { changes.append(change.isTalking) }
        #expect(changes == [true, false])
    }

    @Test func terminatorWithoutAudioEndsTalkingImmediately() async throws {
        let receiver = VoiceReceiver()
        for packet in try packets(session: 5, count: 4, terminate: false) { await receiver.receive(packet) }
        for _ in 0..<8 { await receiver.tick() }
        await receiver.receive(AudioPacket(senderSession: 5, frameNumber: 8, payload: [], isTerminator: true))
        for _ in 0..<20 { await receiver.tick() }
        await receiver.finish()
        var changes: [Bool] = []
        for await change in receiver.talkStateChanges { changes.append(change.isTalking) }
        #expect(changes == [true, false])
        var concealed = 0
        var total = 0
        for await frame in receiver.frames {
            total += frame.samples.count
            if frame.isConcealed { concealed += 1 }
        }
        #expect(total == 4 * 960)
        #expect(concealed == 0)
    }

    @Test func terminatorWithoutAudioEndsAfterBufferedPackets() async throws {
        let receiver = VoiceReceiver()
        for packet in try packets(session: 6, count: 3, terminate: false) { await receiver.receive(packet) }
        await receiver.receive(AudioPacket(senderSession: 6, frameNumber: 6, payload: [], isTerminator: true))
        for _ in 0..<20 { await receiver.tick() }
        await receiver.finish()
        var frames: [DecodedVoiceFrame] = []
        for await frame in receiver.frames { frames.append(frame) }
        #expect(frames.count == 3)
        #expect(frames.allSatisfy { !$0.isConcealed })
        #expect(frames.last?.isLastFrame == true)
        var changes: [Bool] = []
        for await change in receiver.talkStateChanges { changes.append(change.isTalking) }
        #expect(changes == [true, false])
    }

    @Test func volumeAdjustmentIsApplied() async throws {
        let receiver = VoiceReceiver()
        var list = try packets(session: 4, count: 4)
        for i in list.indices { list[i].volumeAdjustment = 0 + 0.25 }
        for packet in list { await receiver.receive(packet) }
        for _ in 0..<10 { await receiver.tick() }
        await receiver.finish()
        var peak: Float = 0
        for await frame in receiver.frames { peak = max(peak, frame.samples.map(abs).max() ?? 0) }
        #expect(peak > 0.05 && peak < 0.25)
    }

    @Test func ignoresNonOpusAndRemovesSpeakers() async throws {
        let receiver = VoiceReceiver()
        await receiver.receive(AudioPacket(codec: .speex, senderSession: 1, frameNumber: 0, payload: [1, 2]))
        #expect(await receiver.activeSessions.isEmpty)
        for packet in try packets(session: 2, count: 2) { await receiver.receive(packet) }
        #expect(await receiver.activeSessions == [2])
        await receiver.removeSpeaker(2)
        #expect(await receiver.activeSessions.isEmpty)
    }

    @Test func realtimeClockDeliversAudio() async throws {
        let receiver = VoiceReceiver()
        await receiver.start()
        for packet in try packets(session: 7, count: 5) { await receiver.receive(packet) }
        var total = 0
        for await frame in receiver.frames {
            total += frame.samples.count
            if frame.isLastFrame { break }
        }
        await receiver.finish()
        #expect(total == 5 * 960)
    }
}
