// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Jitter buffer for the packets of one speaker.
///
/// The time unit is a 10 ms frame, as with the frame numbers in the protocol:
/// a 20 ms Opus packet occupies two units, and the number of the next packet
/// is two higher. At the start of a transmission the buffer collects
/// `target` units, then hands out the due packet on each call and reports
/// gaps as lost so that the decoder conceals them.
///
/// Adaptation: if the buffer runs empty during playback, the target grows
/// by one unit; after a longer time without underrun it shrinks again.
/// If the missing packet still arrives during concealment, it is played
/// instead of discarded: the delay grows by the concealed time (like the
/// adaptive delay in the desktop client), and a 20 ms packet arriving
/// 10 ms late only costs 10 ms of concealment instead of 20 ms plus the
/// packet.
public struct JitterBuffer: Sendable {
    public struct Configuration: Sendable, Equatable {
        /// Initial prebuffering in units (10 ms).
        public var initialTarget: Int
        public var minimumTarget: Int
        public var maximumTarget: Int
        /// This many units are concealed with an empty buffer before the
        /// transmission is considered ended.
        public var maximumConcealment: Int
        /// Jump in the frame numbers from which on to resynchronize.
        public var resyncGap: UInt64
        /// Units without underrun after which the target decreases.
        public var shrinkAfter: Int
        /// Maximum number of buffered packets.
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
        /// Duration in 10 ms units (at least 1).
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
        /// Due packet.
        case packet(Entry)
        /// One unit is missing and should be concealed.
        case lost
        /// Nothing to play (before the start or between transmissions).
        case silence
        /// The transmission broke off without an end marker.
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
    /// Next expected frame number during playback.
    public private(set) var nextFrame: UInt64 = 0
    private var concealedInRow = 0
    /// Frame number from which concealment is currently running (empty buffer
    /// or gap); a packet from here on that arrives during concealment is
    /// still played.
    private var concealedFrom: UInt64?
    /// Frame number after the last played packet while no playback is
    /// running. Older packets arrive too late after the end. Only valid for
    /// `resyncGap` units, in case a sender starts counting anew.
    private var finishedFrame: UInt64?
    private var unitsSinceFinish = 0
    private var unitsSinceUnderrun = 0
    /// Frame number after the last played packet.
    private var lastPlayedEnd: UInt64?

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        target = configuration.initialTarget
    }

    /// Buffered duration in units.
    public var bufferedUnits: Int { entries.reduce(0) { $0 + $1.units } }

    public var isEmpty: Bool { entries.isEmpty }

    /// Takes in a received packet.
    /// - Returns: `true` if a late end marker ended the transmission
    ///   immediately (see `endTransmission()`).
    @discardableResult
    public mutating func insert(_ entry: Entry) -> Bool {
        var entry = entry
        statistics.received += 1
        if entry.isTerminator { alignTerminator(&entry) }
        if isPlaying, entry.frameNumber < nextFrame, let concealedFrom, entry.frameNumber >= concealedFrom {
            // Arrived during concealment after all: play it and increase
            // the delay accordingly.
            nextFrame = entry.frameNumber
            self.concealedFrom = nil
        }
        if isPlaying && entry.frameNumber < nextFrame {
            if nextFrame - entry.frameNumber > configuration.resyncGap {
                // The sender has started counting anew.
                entries.removeAll()
                isPlaying = false
            } else {
                statistics.late += 1
                // An end marker that came too late still ends the transmission,
                // instead of concealing it up to the maximum duration.
                return entry.isTerminator ? endTransmission() : false
            }
        }
        if !isPlaying, let finishedFrame, entry.frameNumber < finishedFrame,
           finishedFrame - entry.frameNumber <= configuration.resyncGap {
            // Remainder of the ended transmission: would move the next start
            // forward and trigger concealment there.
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

    /// Moves an end marker behind the previous packet if it overlaps it.
    ///
    /// The sender pads the last packet with silence to the usual length.
    /// MumbleKit (the previous iOS app) does not count this padding, so the
    /// frame number of the end marker is too early by the padded units, in
    /// the middle of the previous packet. Without correction the end marker
    /// would be discarded as late and the end concealed.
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

    /// Returns what should be played in the next unit.
    public mutating func pull() -> Output {
        if !isPlaying {
            if finishedFrame != nil {
                unitsSinceFinish += 1
                if unitsSinceFinish > Int(clamping: configuration.resyncGap) { finishedFrame = nil }
            }
            guard let first = entries.first else { return .silence }
            // At least two packets: one is played, one is in reserve.
            let needed = max(target, 2 * first.units)
            guard bufferedUnits >= needed || entries.contains(where: \.isTerminator) else { return .silence }
            isPlaying = true
            nextFrame = first.frameNumber
            concealedInRow = 0
            concealedFrom = nil
            finishedFrame = nil
        }

        // Discard late packets.
        while let first = entries.first, first.frameNumber < nextFrame {
            entries.removeFirst()
            statistics.late += 1
        }

        // Reduce too much lead (e.g. after congestion in the network).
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
            // Gap: conceal one unit, the packet comes later.
            if concealedFrom == nil { concealedFrom = nextFrame }
            nextFrame += 1
            statistics.concealed += 1
            return .lost
        }

        // Buffer empty: underrun. The target grows once per idle period.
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
            // Without allowed concealment, the idle period ends immediately.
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

    /// End marker without audio data. The last buffered packet becomes the end
    /// of the transmission; if nothing is buffered any more, it ends immediately.
    /// - Returns: `true` if the transmission is thereby ended immediately.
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

    /// Clears the buffer, e.g. when the speaker leaves the server.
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
