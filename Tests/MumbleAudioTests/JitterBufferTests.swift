// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleAudio

private func entry(_ frame: UInt64, units: Int = 2, terminator: Bool = false) -> JitterBuffer.Entry {
    JitterBuffer.Entry(frameNumber: frame, payload: [UInt8(truncatingIfNeeded: frame)], units: units,
                       isTerminator: terminator)
}

/// Zieht `count` Einheiten; ein Paket mit 2 Einheiten deckt zwei Abrufe ab,
/// wie im Takt des `VoiceReceiver`.
private func play(_ buffer: inout JitterBuffer, units count: Int) -> [JitterBuffer.Output] {
    var outputs: [JitterBuffer.Output] = []
    var ahead = 0
    for _ in 0..<count {
        ahead = max(0, ahead - 1)
        while ahead < 1 {
            let output = buffer.pull()
            outputs.append(output)
            switch output {
            case .packet(let e): ahead += e.units
            case .lost: ahead += 1
            case .silence, .ended: ahead = 1
            }
        }
    }
    return outputs
}

@Suite("Jitterpuffer")
struct JitterBufferTests {
    @Test func waitsForTargetThenPlaysInOrder() {
        var buffer = JitterBuffer()   // Ziel 4 Einheiten = zwei 20-ms-Pakete
        buffer.insert(entry(10))
        #expect(buffer.pull() == .silence)
        buffer.insert(entry(12))
        #expect(buffer.pull() == .packet(entry(10)))
        #expect(buffer.pull() == .packet(entry(12)))
        #expect(buffer.isPlaying)
    }

    @Test func reordersPackets() {
        var buffer = JitterBuffer()
        buffer.insert(entry(4))
        buffer.insert(entry(2))
        buffer.insert(entry(0))
        #expect(buffer.pull() == .packet(entry(0)))
        #expect(buffer.pull() == .packet(entry(2)))
        #expect(buffer.pull() == .packet(entry(4)))
    }

    @Test func gapIsConcealedUnitByUnit() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        buffer.insert(entry(4))       // 2 fehlt
        #expect(buffer.pull() == .packet(entry(0)))
        #expect(buffer.pull() == .lost)
        #expect(buffer.pull() == .lost)
        #expect(buffer.pull() == .packet(entry(4)))
        #expect(buffer.statistics.concealed == 2)
    }

    @Test func latePacketsAreDropped() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        buffer.insert(entry(4))
        _ = buffer.pull()
        _ = buffer.pull()
        _ = buffer.pull()
        _ = buffer.pull()             // 4 gespielt, nächstes ist 6
        buffer.insert(entry(2))
        #expect(buffer.statistics.late == 1)
        #expect(buffer.isEmpty)
    }

    @Test func duplicatesAreIgnored() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        buffer.insert(entry(0))
        #expect(buffer.entries.count == 1)
        #expect(buffer.statistics.duplicates == 1)
    }

    @Test func terminatorEndsTransmissionWithoutWaitingForTarget() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0, terminator: true))
        #expect(buffer.pull() == .packet(entry(0, terminator: true)))
        #expect(!buffer.isPlaying)
        #expect(buffer.pull() == .silence)
    }

    @Test func stalePacketsAfterTerminatorAreDropped() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        buffer.insert(entry(2, terminator: true))
        #expect(play(&buffer, units: 4) == [.packet(entry(0)), .packet(entry(2, terminator: true))])
        #expect(!buffer.isPlaying)
        // Nachzügler der beendeten Übertragung (etwa doppelt über UDP und Tunnel).
        buffer.insert(entry(0))
        buffer.insert(entry(2))
        #expect(buffer.isEmpty)
        #expect(buffer.statistics.late == 2)
        // Die nächste Übertragung beginnt ohne Verschleierung.
        for frame in stride(from: UInt64(10), through: 16, by: 2) { buffer.insert(entry(frame)) }
        let outputs = play(&buffer, units: 8)
        #expect(outputs.first == .packet(entry(10)))
        #expect(!outputs.contains(.lost))
        #expect(buffer.statistics.concealed == 0)
    }

    @Test func staleWindowAfterTerminatorExpires() {
        var config = JitterBuffer.Configuration()
        config.resyncGap = 10
        var buffer = JitterBuffer(configuration: config)
        buffer.insert(entry(6, terminator: true))
        #expect(buffer.pull() == .packet(entry(6, terminator: true)))
        for _ in 0..<11 { #expect(buffer.pull() == .silence) }
        // Ein Sender, der neu zu zählen beginnt, wird wieder angenommen.
        buffer.insert(entry(0, terminator: true))
        #expect(buffer.pull() == .packet(entry(0, terminator: true)))
    }

    @Test func endWithoutAudioStopsImmediatelyWhenEmpty() {
        var buffer = JitterBuffer()
        for frame in stride(from: UInt64(0), through: 6, by: 2) { buffer.insert(entry(frame)) }
        _ = play(&buffer, units: 8)
        #expect(buffer.isPlaying)
        let endedNow = buffer.endTransmission()
        #expect(endedNow)
        #expect(!buffer.isPlaying)
        #expect(buffer.pull() == .silence)
        #expect(buffer.statistics.concealed == 0)
    }

    @Test func endWithoutAudioMarksLastBufferedPacket() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        let endedNow = buffer.endTransmission()
        #expect(!endedNow)
        // Mit Endmarke startet die Wiedergabe ohne Vorpufferung.
        #expect(buffer.pull() == .packet(entry(0, terminator: true)))
        #expect(!buffer.isPlaying)
    }

    @Test func underrunConcealsThenEndsAndGrowsTarget() {
        var config = JitterBuffer.Configuration()
        config.maximumConcealment = 3
        var buffer = JitterBuffer(configuration: config)
        buffer.insert(entry(0))
        buffer.insert(entry(2))
        #expect(play(&buffer, units: 4).count == 2)
        #expect(buffer.pull() == .lost)
        #expect(buffer.pull() == .lost)
        #expect(buffer.pull() == .lost)
        #expect(buffer.pull() == .ended)
        #expect(buffer.target == 5)
        #expect(buffer.statistics.underruns == 1)
        // Neue Pakete werden wieder vorgepuffert.
        buffer.insert(entry(20))
        buffer.insert(entry(22))
        #expect(buffer.pull() == .silence)
        buffer.insert(entry(24))
        #expect(buffer.pull() == .packet(entry(20)))
    }

    @Test func largeJumpResynchronizes() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        buffer.insert(entry(2))
        _ = buffer.pull()
        _ = buffer.pull()
        buffer.insert(entry(5_000))
        #expect(buffer.pull() == .packet(entry(5_000)))
        // Neu beginnende Zählung (deutlich kleinere Nummer).
        buffer.insert(entry(0))
        buffer.insert(entry(2))
        #expect(buffer.pull() == .packet(entry(0)))
    }

    @Test func excessBacklogIsTrimmed() {
        var buffer = JitterBuffer()
        for i in 0..<30 { buffer.insert(entry(UInt64(i * 2))) }   // 60 Einheiten
        guard case .packet(let first) = buffer.pull() else {
            Issue.record("kein Paket")
            return
        }
        #expect(first.frameNumber > 0)
        #expect(buffer.bufferedUnits <= 2 * buffer.target + 10)
    }

    @Test func targetShrinksAfterStablePlayback() {
        var config = JitterBuffer.Configuration(initialTarget: 6, shrinkAfter: 20)
        config.minimumTarget = 2
        var buffer = JitterBuffer(configuration: config)
        var frame: UInt64 = 0
        for _ in 0..<3 { buffer.insert(entry(frame)); frame += 2 }
        for _ in 0..<20 {
            _ = buffer.pull()
            buffer.insert(entry(frame)); frame += 2
        }
        #expect(buffer.target < 6)
    }

    @Test func steadyStreamWithJitterHasNoLosses() {
        // 20-ms-Pakete, Ankunft um bis zu 30 ms verschoben, Abruf alle 10 ms.
        var buffer = JitterBuffer()
        let delays = [0, 3, 1, 2, 0, 3, 3, 0, 1, 2]   // in Einheiten
        var arrivals: [(at: Int, frame: UInt64)] = []
        for i in 0..<100 {
            arrivals.append((at: i * 2 + delays[i % delays.count], frame: UInt64(i * 2)))
        }
        arrivals.sort { $0.at < $1.at }
        var outputs: [JitterBuffer.Output] = []
        var ahead = 0
        var index = 0
        for now in 0..<260 {
            while index < arrivals.count, arrivals[index].at <= now {
                buffer.insert(entry(arrivals[index].frame))
                index += 1
            }
            ahead = max(0, ahead - 1)
            while ahead < 1 {
                let output = buffer.pull()
                if case .packet(let e) = output { ahead += e.units } else if output == .lost { ahead += 1 } else { break }
                outputs.append(output)
            }
        }
        let played = outputs.filter { if case .packet = $0 { true } else { false } }.count
        #expect(played == 100)
        #expect(buffer.statistics.late == 0)
    }
    /// Simuliert 20-ms-Pakete mit Laufzeitschwankung (`jitter`, ms) und
    /// einen Abruf alle 10 ms, der selbst um `tickDelay` ms zu spät laufen
    /// kann und dann nachholt (wie der Takt des `VoiceReceiver`).
    private func simulate(_ buffer: inout JitterBuffer, packets: Int,
                          jitter: () -> Int, tickDelay: () -> Int) -> [JitterBuffer.Output] {
        var arrivals: [(at: Int, frame: UInt64, last: Bool)] = (0..<packets).map {
            (at: $0 * 20 + jitter(), frame: UInt64($0 * 2), last: $0 == packets - 1)
        }
        arrivals.sort { $0.at < $1.at }
        var outputs: [JitterBuffer.Output] = []
        var ahead = 0
        var index = 0
        var lastRun = Int.min
        for tick in 0..<(packets * 2 + 40) {
            let runAt = max(lastRun, tick * 10 + tickDelay())
            lastRun = runAt
            while index < arrivals.count, arrivals[index].at <= runAt {
                buffer.insert(entry(arrivals[index].frame, terminator: arrivals[index].last))
                index += 1
            }
            ahead = max(0, ahead - 1)
            while ahead < 1 {
                let output = buffer.pull()
                outputs.append(output)
                if case .packet(let e) = output { ahead += e.units } else if output == .lost { ahead += 1 } else { break }
            }
        }
        return outputs
    }

    /// Echo-Test am echten Server: 5 s mit 20-ms-Paketen, Laufzeit ±10 ms,
    /// Takt bis 12 ms verspätet, kein Paket verloren. Kein Paket darf als
    /// verspätet verworfen werden; nach einer kurzen Verschleierung puffert
    /// der Empfang tiefer, statt immer wieder leerzulaufen.
    @Test(arguments: Array(0..<20))
    func twentyMillisecondPacketsWithJitterAreAllPlayed(run: Int) {
        var buffer = JitterBuffer()
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15 &+ UInt64(run) &* 7_919
        func random(_ range: ClosedRange<Int>) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return range.lowerBound + Int((seed >> 33) % UInt64(range.count))
        }
        let outputs = simulate(&buffer, packets: 250, jitter: { random(-10...10) }, tickDelay: { random(0...12) })
        let played = outputs.filter { if case .packet = $0 { true } else { false } }.count
        #expect(played == 250)
        #expect(buffer.statistics.late == 0)
        #expect(!outputs.contains(.ended))
        #expect(buffer.statistics.concealed <= 3)
    }

    /// Ein einzelnes verspätetes 20-ms-Paket kostet eine Einheit
    /// Verschleierung, wird aber noch gespielt; die Frame-Nummern bleiben
    /// danach im Raster der Pakete.
    @Test func latePacketAfterUnderrunIsStillPlayed() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        buffer.insert(entry(2))
        #expect(play(&buffer, units: 4) == [.packet(entry(0)), .packet(entry(2))])
        #expect(buffer.pull() == .lost)          // 4 fehlt noch
        buffer.insert(entry(4))                  // kommt 10 ms zu spät
        buffer.insert(entry(6))
        #expect(buffer.pull() == .packet(entry(4)))
        #expect(buffer.pull() == .packet(entry(6)))
        #expect(buffer.statistics.late == 0)
        #expect(buffer.statistics.concealed == 1)
        // Leerlauf zählt als Unterlauf: nächste Übertragung puffert tiefer.
        #expect(buffer.target == 5)
    }

    /// MumbleKit zählt die Auffüllung des letzten Pakets nicht mit: Bei
    /// 20-ms-Paketen trägt die Endmarke die Nummer des vorigen Pakets plus
    /// eins. Sie darf weder verworfen noch das Ende verschleiert werden.
    @Test func overlappingTerminatorFromMumbleKitEndsCleanly() {
        var buffer = JitterBuffer()
        for frame in stride(from: UInt64(100), to: 110, by: 2) { buffer.insert(entry(frame)) }
        buffer.insert(entry(109, terminator: true))
        let outputs = play(&buffer, units: 30)
        let packets = outputs.compactMap { output -> JitterBuffer.Entry? in
            if case .packet(let e) = output { return e }
            return nil
        }
        #expect(packets.count == 6)
        #expect(packets.last?.isTerminator == true)
        #expect(packets.last?.frameNumber == 110)
        #expect(!outputs.contains(.lost))
        #expect(!outputs.contains(.ended))
        #expect(buffer.statistics.concealed == 0)
        #expect(!buffer.isPlaying)
    }

    /// Kommt die überlappende Endmarke erst, wenn das vorige Paket schon
    /// gespielt ist, endet die Übertragung ebenfalls sofort.
    @Test func lateOverlappingTerminatorEndsImmediately() {
        var buffer = JitterBuffer()
        buffer.insert(entry(0))
        buffer.insert(entry(2))
        _ = play(&buffer, units: 4)
        #expect(buffer.isPlaying)
        let endedAt3 = buffer.insert(entry(3, terminator: true))
        #expect(!endedAt3)
        // Die Endmarke wurde auf 4 gelegt und wird als Ende gespielt.
        guard case .packet(let last) = buffer.pull() else {
            Issue.record("Endmarke nicht gespielt")
            return
        }
        #expect(last.frameNumber == 4 && last.isTerminator)
        #expect(!buffer.isPlaying)

        var other = JitterBuffer()
        other.insert(entry(0))
        other.insert(entry(2))
        _ = play(&other, units: 5)
        // Eine Einheit verschleiert, nun liegt die Endmarke ganz zurück.
        let ended = other.insert(entry(3, terminator: true))
        #expect(ended)
        #expect(!other.isPlaying)
        #expect(other.pull() == .silence)
    }
}

