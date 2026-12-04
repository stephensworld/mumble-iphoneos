// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import MumbleCredentials

@Suite("DER-Kodierung")
struct DERTests {
    @Test func objectIdentifierEncoding() throws {
        let oid: ASN1ObjectIdentifier = "1.2.840.113549.1.1.11"
        let bytes = DER.oid(oid)
        #expect(bytes == [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])
        #expect(try DER.parse(bytes).objectIdentifier() == oid)
        #expect(oid.description == "1.2.840.113549.1.1.11")
        let joint: ASN1ObjectIdentifier = "2.16.840.1.101.3.4.1.42"
        #expect(try DER.parse(DER.oid(joint)).objectIdentifier() == joint)
    }

    @Test func integersAndLengths() throws {
        #expect(DER.integer(0) == [0x02, 0x01, 0x00])
        #expect(DER.integer(127) == [0x02, 0x01, 0x7F])
        #expect(DER.integer(128) == [0x02, 0x02, 0x00, 0x80])
        #expect(DER.integer(2048) == [0x02, 0x02, 0x08, 0x00])
        #expect(DER.unsignedInteger([0x00, 0x00, 0xFF]) == [0x02, 0x02, 0x00, 0xFF])
        #expect(try DER.parse(DER.integer(70_000)).intValue() == 70_000)

        let long = DER.octetString([UInt8](repeating: 7, count: 200))
        #expect(Array(long.prefix(3)) == [0x04, 0x81, 0xC8])
        let longer = DER.octetString([UInt8](repeating: 7, count: 300))
        #expect(Array(longer.prefix(4)) == [0x04, 0x82, 0x01, 0x2C])
        #expect(try DER.parse(longer).octetString().count == 300)
    }

    @Test func nestedStructures() throws {
        let encoded = DER.sequence([DER.integer(3), DER.explicit(0, DER.utf8String("Grüße")), DER.boolean(true)])
        let node = try DER.parse(encoded)
        #expect(node.encoded == encoded)
        let children = try node.children(expecting: DER.Tag.sequence)
        #expect(children.count == 3)
        #expect(try children[0].intValue() == 3)
        #expect(try children[1].explicitContent().string() == "Grüße")
        #expect(children[2].content == [0xFF])
        #expect(try DER.parse(DER.bmpString("Ab")).string() == "Ab")
    }

    @Test func setOfIsSorted() {
        #expect(DER.set([DER.integer(5), DER.integer(1)]) == [0x31, 0x06, 0x02, 0x01, 0x01, 0x02, 0x01, 0x05])
    }

    @Test func timesBeforeAndAfter2050() throws {
        let date = Date(timeIntervalSince1970: 1_796_000_000)   // 2026-11-29
        let utc = DER.time(date)
        #expect(utc[0] == DER.Tag.utcTime)
        #expect(try DER.parse(utc).date() == date)

        let late = Date(timeIntervalSince1970: 2_600_000_000)   // 2052
        let generalized = DER.time(late)
        #expect(generalized[0] == DER.Tag.generalizedTime)
        #expect(try DER.parse(generalized).date() == late)
    }

    @Test func malformedInputIsRejected() {
        #expect(throws: DERError.truncated) { try DER.parse([0x30, 0x05, 0x02, 0x01]) }
        #expect(throws: DERError.trailingData) { try DER.parse([0x05, 0x00, 0x00]) }
        #expect(throws: DERError.malformed) { try DER.parse([0x30, 0x80, 0x00, 0x00]) }
        #expect(throws: DERError.unexpectedTag(DER.Tag.integer)) { try DER.parse(DER.integer(1)).octetString() }
    }

    /// Verschachtelt `depth` konstruierte Elemente um `inner`, ohne dabei
    /// selbst quadratisch zu kopieren.
    static func nested(tag: UInt8, depth: Int, around inner: [UInt8]) -> [UInt8] {
        var headers: [[UInt8]] = []
        var length = inner.count
        for _ in 0..<depth {
            let header = [tag] + DER.encodeLength(length)
            headers.append(header)
            length += header.count
        }
        return headers.reversed().flatMap { $0 } + inner
    }

    @Test func nestingDepthIsLimited() throws {
        func walk(_ bytes: [UInt8]) throws -> Int {
            var node = try DER.parse(bytes)
            var levels = 0
            while node.isConstructed {
                node = try #require(try node.children().first)
                levels += 1
            }
            return levels
        }
        let allowed = Self.nested(tag: DER.Tag.sequence, depth: DER.maximumDepth, around: DER.nullValue())
        #expect(try walk(allowed) == DER.maximumDepth)
        let tooDeep = Self.nested(tag: DER.Tag.sequence, depth: DER.maximumDepth + 1, around: DER.nullValue())
        #expect(throws: DERError.nestingTooDeep) { try walk(tooDeep) }
    }

    /// Prüfer-Fuzzfall: 200 000 Ebenen (rund 1 MB) dürfen weder den Stapel
    /// sprengen noch durch Kopieren je Ebene quadratisch lange dauern.
    @Test func deepInputIsCheap() throws {
        let bytes = Self.nested(tag: DER.Tag.octetString | 0x20, depth: 200_000, around: [0x04, 0x00])
        let start = ContinuousClock.now
        var node = try DER.parse(bytes)
        var error: (any Error)?
        do {
            while true { node = try #require(try node.children().first) }
        } catch let caught {
            error = caught
        }
        #expect(error as? DERError == .nestingTooDeep)
        #expect(node.encoded.count > 900_000)
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}
