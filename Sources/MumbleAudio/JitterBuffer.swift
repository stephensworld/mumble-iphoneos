// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Jitterpuffer für die Pakete eines Sprechers.
///
/// Zeiteinheit ist ein 10-ms-Frame, wie bei den Frame-Nummern im Protokoll:
/// ein 20-ms-Opus-Paket belegt zwei Einheiten, die Nummer des nächsten
/// Pakets ist um zwei höher. Der Puffer sammelt zu Beginn einer Übertragung
/// `target` Einheiten, gibt dann je Abruf das fällige Paket heraus und
/// meldet Lücken als verloren, damit der Decoder sie verschleiert.
///
/// Anpassung: Läuft der Puffer während der Wiedergabe leer, wächst das Ziel
/// um eine Einheit; nach längerer Zeit ohne Unterlauf schrumpft es wieder.
/// Kommt das fehlende Paket während der Verschleierung doch noch, wird es
/// gespielt statt verworfen: Die Verzögerung wächst um die verschleierte
/// Zeit (wie die adaptive Verzögerung im Desktop-Client), und ein 20-ms-
/// Paket, das 10 ms zu spät kommt, kostet nur 10 ms Verschleierung statt
/// 20 ms plus das Paket.
public struct JitterBuffer: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Anfängliche Vorpufferung in Einheiten (10 ms).
        public var initialTarget: Int
        public var minimumTarget: Int
        public var maximumTarget: Int
        /// So viele Einheiten werden bei leerem Puffer verschleiert, bevor
        /// die Übertragung als beendet gilt.
        public var maximumConcealment: Int
        /// Sprung in den Frame-Nummern, ab dem neu synchronisiert wird.
        public var resyncGap: UInt64
        /// Einheiten ohne Unterlauf, nach denen das Ziel sinkt.
        public var shrinkAfter: Int
        /// Höchstzahl gepufferter Pakete.
        public var capacity: Int

        public init(initialTarget: Int = 4, minimumTarget: Int = 2, maximumTarget: Int = 20,
                    maximumConcealment: Int = 6, resyncGap: UInt64 = 100, shrinkAfter: Int = 1_000,
                    capacity: Int = 100) {
            self.initialTarget = initialTarget
            self.minimumTarget = minimumTarget
            self.maximumTarget = maximumTarget
            self.maximumConcealment = maximumConcealment
            self.resyncGap = resyncGap
            self.shrinkAfter = shrinkAfter
            self.capacity = capacity
        }
    }

    public struct Entry: Sendable, Equatable {
        public var frameNumber: UInt64
        public var payload: [UInt8]
        /// Dauer in 10-ms-Einheiten (mindestens 1).
        public var units: Int
        public var isTerminator: Bool

        public init(frameNumber: UInt64, payload: [UInt8], units: Int, isTerminator: Bool = false) {
            self.frameNumber = frameNumber
            self.payload = payload
            self.units = max(1, units)
            self.isTerminator = isTerminator
        }
    }

    public enum Output: Sendable, Equatable {
        /// Fälliges Paket.
        case packet(Entry)
        /// Eine Einheit fehlt und soll verschleiert werden.
        case lost
        /// Nichts abzuspielen (vor dem Start oder zwischen Übertragungen).
        case silence
        /// Die Übertragung ist ohne Endmarke abgerissen.
        case ended
    }

    public struct Statistics: Sendable, Equatable {
        public var received = 0
        public var played = 0
        public var concealed = 0
        public var late = 0
        public var duplicates = 0
        public var underruns = 0
        public var dropped = 0
    }

    public let configuration: Configuration
    public private(set) var entries: [Entry] = []
    public private(set) var isPlaying = false
    public private(set) var target: Int
    public private(set) var statistics = Statistics()
    /// Nächste erwartete Frame-Nummer während der Wiedergabe.
    public private(set) var nextFrame: UInt64 = 0
    private var concealedInRow = 0
    /// Frame-Nummer, ab der gerade verschleiert wird (leerer Puffer oder
    /// Lücke); ein Paket ab hier, das während der Verschleierung kommt,
    /// wird noch gespielt.
    private var concealedFrom: UInt64?
    /// Frame-Nummer hinter dem zuletzt abgespielten Paket, solange keine
    /// Wiedergabe läuft. Ältere Pakete kommen nach dem Ende zu spät. Gilt
    /// nur `resyncGap` Einheiten lang, falls ein Sender neu zu zählen beginnt.
    private var finishedFrame: UInt64?
    private var unitsSinceFinish = 0
    private var unitsSinceUnderrun = 0
    /// Frame-Nummer hinter dem zuletzt abgespielten Paket.
    private var lastPlayedEnd: UInt64?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        target = configuration.initialTarget
    }

    /// Gepufferte Dauer in Einheiten.
    public var bufferedUnits: Int { entries.reduce(0) { $0 + $1.units } }

    public var isEmpty: Bool { entries.isEmpty }

    /// Nimmt ein empfangenes Paket auf.
    /// - Returns: `true`, wenn eine verspätete Endmarke die Übertragung
    ///   sofort beendet hat (siehe `endTransmission()`).
    @discardableResult
    public mutating func insert(_ entry: Entry) -> Bool {
        var entry = entry
        statistics.received += 1
        if entry.isTerminator { alignTerminator(&entry) }
        if isPlaying, entry.frameNumber < nextFrame, let concealedFrom, entry.frameNumber >= concealedFrom {
            // Während der Verschleierung doch noch eingetroffen: abspielen
            // und die Verzögerung entsprechend vergrößern.
            nextFrame = entry.frameNumber
            self.concealedFrom = nil
        }
        if isPlaying && entry.frameNumber < nextFrame {
            if nextFrame - entry.frameNumber > configuration.resyncGap {
                // Der Sender hat neu zu zählen begonnen.
                entries.removeAll()
                isPlaying = false
            } else {
                statistics.late += 1
                // Eine zu spät gekommene Endmarke beendet die Übertragung
                // trotzdem, statt sie bis zur Höchstdauer zu verschleiern.
                return entry.isTerminator ? endTransmission() : false
            }
        }
        if !isPlaying, let finishedFrame, entry.frameNumber < finishedFrame,
           finishedFrame - entry.frameNumber <= configuration.resyncGap {
            // Rest der beendeten Übertragung: würde den nächsten Beginn
            // vorverlegen und dort Verschleierung auslösen.
            statistics.late += 1
            return false
        }
        if entries.contains(where: { $0.frameNumber == entry.frameNumber }) {
            statistics.duplicates += 1
            return false
        }
        let index = entries.firstIndex { $0.frameNumber > entry.frameNumber } ?? entries.endIndex
        entries.insert(entry, at: index)
        if entries.count > configuration.capacity {
            entries.removeFirst(entries.count - configuration.capacity)
            statistics.dropped += 1
            if isPlaying, let first = entries.first { nextFrame = max(nextFrame, first.frameNumber) }
        }
        return false
    }

    /// Rückt eine Endmarke hinter das vorige Paket, wenn sie es überlappt.
    ///
    /// Der Sender füllt das letzte Paket mit Stille auf die übliche Länge
    /// auf. MumbleKit (die bisherige iOS-App) zählt diese Auffüllung nicht
    /// mit, die Frame-Nummer der Endmarke liegt dann um die aufgefüllten
    /// Einheiten zu früh, mitten im vorigen Paket. Ohne Korrektur würde die
    /// Endmarke als verspätet verworfen und das Ende verschleiert.
    private func alignTerminator(_ entry: inout Entry) {
        let expected: UInt64?
        if let last = entries.last {
            expected = last.frameNumber + UInt64(last.units)
        } else if isPlaying {
            expected = nextFrame
        } else {
            expected = nil
        }
        guard let expected, entry.frameNumber < expected,
              expected - entry.frameNumber < UInt64(entry.units) else { return }
        entry.frameNumber = expected
    }

    /// Liefert, was in der nächsten Einheit abgespielt werden soll.
    public mutating func pull() -> Output {
        if !isPlaying {
            if finishedFrame != nil {
                unitsSinceFinish += 1
                if unitsSinceFinish > Int(clamping: configuration.resyncGap) { finishedFrame = nil }
            }
            guard let first = entries.first else { return .silence }
            // Mindestens zwei Pakete: eines wird gespielt, eines ist Reserve.
            let needed = max(target, 2 * first.units)
            guard bufferedUnits >= needed || entries.contains(where: \.isTerminator) else { return .silence }
            isPlaying = true
            nextFrame = first.frameNumber
            concealedInRow = 0
            concealedFrom = nil
            finishedFrame = nil
        }

        // Verspätete Pakete verwerfen.
        while let first = entries.first, first.frameNumber < nextFrame {
            entries.removeFirst()
            statistics.late += 1
        }

        // Zu viel Vorlauf (etwa nach einem Stau im Netz) abbauen.
        let excess = bufferedUnits - (2 * target + 10)
        if excess > 0, entries.count > 1 {
            var dropped = 0
            while dropped < excess, entries.count > 1 {
                dropped += entries.removeFirst().units
                statistics.dropped += 1
            }
            nextFrame = entries[0].frameNumber
        }

        if let first = entries.first {
            if first.frameNumber == nextFrame {
                entries.removeFirst()
                nextFrame = first.frameNumber + UInt64(first.units)
                lastPlayedEnd = nextFrame
                concealedInRow = 0
                concealedFrom = nil
                statistics.played += 1
                noteGoodUnits(first.units)
                if first.isTerminator {
                    isPlaying = false
                    finishedFrame = nextFrame
                    unitsSinceFinish = 0
                }
                return .packet(first)
            }
            let gap = first.frameNumber - nextFrame
            if gap > configuration.resyncGap {
                nextFrame = first.frameNumber
                return pull()
            }
            // Lücke: eine Einheit verschleiern, das Paket kommt später dran.
            if concealedFrom == nil { concealedFrom = nextFrame }
            nextFrame += 1
            statistics.concealed += 1
            return .lost
        }

        // Puffer leer: Unterlauf. Das Ziel wächst einmal je Leerlauf.
        if concealedInRow < configuration.maximumConcealment {
            if concealedInRow == 0 {
                concealedFrom = nextFrame
                statistics.underruns += 1
                target = min(configuration.maximumTarget, target + 1)
                unitsSinceUnderrun = 0
            }
            concealedInRow += 1
            nextFrame += 1
            statistics.concealed += 1
            return .lost
        }
        if concealedInRow == 0 {
            // Ohne erlaubte Verschleierung endet der Leerlauf sofort.
            statistics.underruns += 1
            target = min(configuration.maximumTarget, target + 1)
            unitsSinceUnderrun = 0
        }
        isPlaying = false
        concealedFrom = nil
        finishedFrame = lastPlayedEnd
        unitsSinceFinish = 0
        return .ended
    }

    /// Endmarke ohne Audiodaten. Das letzte gepufferte Paket wird zum Ende
    /// der Übertragung; ist nichts mehr gepuffert, endet sie sofort.
    /// - Returns: `true`, wenn die Übertragung damit sofort beendet ist.
    @discardableResult
    public mutating func endTransmission() -> Bool {
        if let last = entries.indices.last {
            entries[last].isTerminator = true
            return false
        }
        if isPlaying {
            isPlaying = false
            concealedInRow = 0
            concealedFrom = nil
            finishedFrame = lastPlayedEnd ?? nextFrame
            unitsSinceFinish = 0
        }
        return true
    }

    /// Leert den Puffer, etwa wenn der Sprecher den Server verlässt.
    public mutating func reset() {
        entries.removeAll()
        isPlaying = false
        concealedInRow = 0
        concealedFrom = nil
        finishedFrame = nil
        lastPlayedEnd = nil
    }

    private mutating func noteGoodUnits(_ units: Int) {
        unitsSinceUnderrun += units
        if unitsSinceUnderrun >= configuration.shrinkAfter {
            unitsSinceUnderrun = 0
            target = max(configuration.minimumTarget, target - 1)
        }
    }
}
