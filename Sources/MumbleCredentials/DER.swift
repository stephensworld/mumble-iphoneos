// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Minimaler DER-Kodierer und -Leser (ASN.1), gerade genug für X.509-
/// Zertifikate, PKCS#8 und PKCS#12.
public enum DER {
    // MARK: Tags

    /// Universelle Tags.
    public enum Tag {
        public static let boolean: UInt8 = 0x01
        public static let integer: UInt8 = 0x02
        public static let bitString: UInt8 = 0x03
        public static let octetString: UInt8 = 0x04
        public static let null: UInt8 = 0x05
        public static let objectIdentifier: UInt8 = 0x06
        public static let utf8String: UInt8 = 0x0C
        public static let printableString: UInt8 = 0x13
        public static let ia5String: UInt8 = 0x16
        public static let utcTime: UInt8 = 0x17
        public static let generalizedTime: UInt8 = 0x18
        public static let bmpString: UInt8 = 0x1E
        public static let sequence: UInt8 = 0x30
        public static let set: UInt8 = 0x31
    }

    /// Kontextspezifisches Tag `[number]`, konstruiert oder primitiv.
    public static func contextTag(_ number: UInt8, constructed: Bool = true) -> UInt8 {
        0x80 | (constructed ? 0x20 : 0) | (number & 0x1F)
    }

    // MARK: Kodieren

    /// Tag, Länge und Inhalt.
    public static func encode(tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        [tag] + encodeLength(content.count) + content
    }

    static func encodeLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    public static func sequence(_ elements: [[UInt8]]) -> [UInt8] {
        encode(tag: Tag.sequence, elements.flatMap { $0 })
    }

    /// SET OF; DER verlangt die Elemente nach ihrer Kodierung sortiert.
    public static func set(_ elements: [[UInt8]]) -> [UInt8] {
        let sorted = elements.sorted { $0.lexicographicallyPrecedes($1) }
        return encode(tag: Tag.set, sorted.flatMap { $0 })
    }

    public static func integer(_ value: Int) -> [UInt8] {
        precondition(value >= 0, "nur nicht negative Zahlen")
        var bytes: [UInt8] = []
        var rest = value
        repeat {
            bytes.insert(UInt8(rest & 0xFF), at: 0)
            rest >>= 8
        } while rest > 0
        return unsignedInteger(bytes)
    }

    /// Nicht negative Ganzzahl aus Big-Endian-Bytes (führende Nullen werden
    /// entfernt, bei gesetztem höchsten Bit wird eine Null vorangestellt).
    public static func unsignedInteger(_ bigEndian: [UInt8]) -> [UInt8] {
        var bytes = Array(bigEndian.drop { $0 == 0 })
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return encode(tag: Tag.integer, bytes)
    }

    public static func boolean(_ value: Bool) -> [UInt8] {
        encode(tag: Tag.boolean, [value ? 0xFF : 0x00])
    }

    public static func nullValue() -> [UInt8] { [Tag.null, 0x00] }

    public static func octetString(_ bytes: [UInt8]) -> [UInt8] {
        encode(tag: Tag.octetString, bytes)
    }

    /// BIT STRING ohne ungenutzte Bits.
    public static func bitString(_ bytes: [UInt8]) -> [UInt8] {
        encode(tag: Tag.bitString, [0] + bytes)
    }

    public static func utf8String(_ string: String) -> [UInt8] {
        encode(tag: Tag.utf8String, Array(string.utf8))
    }

    public static func ia5String(_ string: String) -> [UInt8] {
        encode(tag: Tag.ia5String, Array(string.utf8))
    }

    /// BMPString (UTF-16 Big-Endian), etwa für `friendlyName` in PKCS#12.
    public static func bmpString(_ string: String) -> [UInt8] {
        encode(tag: Tag.bmpString, string.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] })
    }

    public static func explicit(_ number: UInt8, _ content: [UInt8]) -> [UInt8] {
        encode(tag: contextTag(number), content)
    }

    public static func oid(_ identifier: ASN1ObjectIdentifier) -> [UInt8] {
        encode(tag: Tag.objectIdentifier, identifier.encodedContent)
    }

    /// UTCTime bis 2049, danach GeneralizedTime (RFC 5280, 4.1.2.5).
    public static func time(_ date: Date) -> [UInt8] {
        let c = utcComponents(date)
        if (1950...2049).contains(c.year) {
            return encode(tag: Tag.utcTime, Array(String(format: "%02d%02d%02d%02d%02d%02dZ",
                                                     c.year % 100, c.month, c.day, c.hour, c.minute, c.second).utf8))
        }
        return encode(tag: Tag.generalizedTime, Array(String(format: "%04d%02d%02d%02d%02d%02dZ",
                                                         c.year, c.month, c.day, c.hour, c.minute, c.second).utf8))
    }

    private static func utcComponents(_ date: Date) -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return (c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    // MARK: Lesen

    /// Größte erlaubte Schachtelungstiefe. Die unterstützten Formate kommen
    /// mit weniger als zehn Ebenen aus; die Grenze schützt rekursive Leser
    /// vor präparierten Daten.
    public static let maximumDepth = 32

    /// Liest genau ein Element; überzählige Bytes sind ein Fehler.
    public static func parse(_ bytes: [UInt8]) throws -> Node {
        var reader = Reader(bytes[...], depth: 0)
        let node = try reader.next()
        guard reader.isAtEnd else { throw DERError.trailingData }
        return node
    }

    public static func parse(_ data: Data) throws -> Node {
        try parse([UInt8](data))
    }

    /// Ein gelesenes Element. Es verweist nur auf die Bytes der Eingabe;
    /// Unterelemente teilen sich denselben Speicher, sodass tiefe
    /// Schachtelung nicht zu wiederholtem Kopieren führt.
    public struct Node: Sendable, Equatable {
        public let tag: UInt8
        /// Vollständige Kodierung mit Tag und Länge.
        let encodedBytes: ArraySlice<UInt8>
        /// Inhalt ohne Tag und Länge.
        let contentBytes: ArraySlice<UInt8>
        /// Schachtelungstiefe (0 für das äußerste Element).
        let depth: Int

        /// Inhalt ohne Tag und Länge.
        public var content: [UInt8] { Array(contentBytes) }
        /// Vollständige Kodierung mit Tag und Länge.
        public var encoded: [UInt8] { Array(encodedBytes) }

        public var isConstructed: Bool { tag & 0x20 != 0 }

        public static func == (lhs: Node, rhs: Node) -> Bool {
            lhs.tag == rhs.tag && lhs.encodedBytes.elementsEqual(rhs.encodedBytes)
        }

        /// Unterelemente eines konstruierten Elements.
        public func children() throws -> [Node] {
            guard isConstructed else { throw DERError.unexpectedTag(tag) }
            guard depth < DER.maximumDepth else { throw DERError.nestingTooDeep }
            var reader = Reader(contentBytes, depth: depth + 1)
            var result: [Node] = []
            while !reader.isAtEnd { result.append(try reader.next()) }
            return result
        }

        /// Unterelemente, wenn das Element das erwartete Tag trägt.
        public func children(expecting expected: UInt8) throws -> [Node] {
            try expect(expected)
            return try children()
        }

        public func expect(_ expected: UInt8) throws {
            guard tag == expected else { throw DERError.unexpectedTag(tag) }
        }

        /// Inhalt eines expliziten Kontext-Tags `[n]` als Element.
        public func explicitContent() throws -> Node {
            let inner = try children()
            guard inner.count == 1 else { throw DERError.malformed }
            return inner[0]
        }

        public func objectIdentifier() throws -> ASN1ObjectIdentifier {
            try expect(DER.Tag.objectIdentifier)
            return try ASN1ObjectIdentifier(encodedContent: content)
        }

        public func octetString() throws -> [UInt8] {
            try expect(DER.Tag.octetString)
            return content
        }

        /// Ganzzahl als Int (für Versionsnummern und Iterationszahlen).
        public func intValue() throws -> Int {
            try expect(DER.Tag.integer)
            let content = self.content
            guard !content.isEmpty, content.count <= 8, content[0] & 0x80 == 0 else { throw DERError.malformed }
            return content.reduce(0) { $0 << 8 | Int($1) }
        }

        /// Ganzzahl als Big-Endian-Bytes ohne führende Nullbytes.
        public func unsignedIntegerBytes() throws -> [UInt8] {
            try expect(DER.Tag.integer)
            let trimmed = Array(content.drop { $0 == 0 })
            return trimmed.isEmpty ? [0] : trimmed
        }

        /// Inhalt eines BIT STRING ohne das Byte mit den ungenutzten Bits.
        public func bitStringBytes() throws -> [UInt8] {
            try expect(DER.Tag.bitString)
            guard let first = content.first, first == 0 else { throw DERError.malformed }
            return Array(content.dropFirst())
        }

        /// Text aus UTF8String, PrintableString, IA5String, BMPString und
        /// verwandten Typen.
        public func string() throws -> String {
            switch tag {
            case DER.Tag.bmpString:
                let content = self.content
                guard content.count % 2 == 0 else { throw DERError.malformed }
                let units = stride(from: 0, to: content.count, by: 2).map { UInt16(content[$0]) << 8 | UInt16(content[$0 + 1]) }
                return String(decoding: units, as: UTF16.self)
            case DER.Tag.utf8String, DER.Tag.printableString, DER.Tag.ia5String, 0x14, 0x1A:
                return String(decoding: content, as: UTF8.self)
            default:
                throw DERError.unexpectedTag(tag)
            }
        }

        /// Zeitpunkt aus UTCTime oder GeneralizedTime (nur mit „Z“).
        public func date() throws -> Date {
            let text = String(decoding: content, as: UTF8.self)
            guard text.hasSuffix("Z") else { throw DERError.malformed }
            let digits = Array(text.dropLast())
            guard digits.allSatisfy(\.isNumber) else { throw DERError.malformed }
            func number(_ start: Int, _ length: Int) -> Int { Int(String(digits[start..<start + length])) ?? 0 }
            var year: Int
            var offset: Int
            switch (tag, digits.count) {
            case (DER.Tag.utcTime, 12):
                year = number(0, 2)
                year += year < 50 ? 2000 : 1900
                offset = 2
            case (DER.Tag.generalizedTime, 14):
                year = number(0, 4)
                offset = 4
            default:
                throw DERError.malformed
            }
            var components = DateComponents()
            components.year = year
            components.month = number(offset, 2)
            components.day = number(offset + 2, 2)
            components.hour = number(offset + 4, 2)
            components.minute = number(offset + 6, 2)
            components.second = number(offset + 8, 2)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            guard let date = calendar.date(from: components) else { throw DERError.malformed }
            return date
        }
    }

    struct Reader {
        private var bytes: ArraySlice<UInt8>
        private let depth: Int

        init(_ bytes: ArraySlice<UInt8>, depth: Int) {
            self.bytes = bytes
            self.depth = depth
        }

        var isAtEnd: Bool { bytes.isEmpty }

        mutating func next() throws -> Node {
            let original = bytes
            let start = bytes.startIndex
            guard let tag = bytes.popFirst() else { throw DERError.truncated }
            // Tags mit Nummer ≥ 31 kommen in den unterstützten Formaten nicht vor.
            guard tag & 0x1F != 0x1F else { throw DERError.unexpectedTag(tag) }
            guard let first = bytes.popFirst() else { throw DERError.truncated }
            var length = 0
            if first & 0x80 == 0 {
                length = Int(first)
            } else {
                let count = Int(first & 0x7F)
                // Unbestimmte Länge (BER) und riesige Längen ablehnen.
                guard count > 0, count <= 4, bytes.count >= count else { throw DERError.malformed }
                for _ in 0..<count { length = length << 8 | Int(bytes.removeFirst()) }
            }
            guard bytes.count >= length else { throw DERError.truncated }
            let content = bytes.prefix(length)
            bytes = bytes.dropFirst(length)
            return Node(tag: tag, encodedBytes: original[start..<bytes.startIndex], contentBytes: content, depth: depth)
        }
    }
}

/// Fehler beim Lesen von DER-Daten.
public enum DERError: Error, Sendable, Equatable {
    case truncated
    case trailingData
    case malformed
    case unexpectedTag(UInt8)
    /// Mehr als `DER.maximumDepth` Ebenen.
    case nestingTooDeep
}

/// Objektkennung (OID) wie „1.2.840.113549.1.1.11“.
public struct ASN1ObjectIdentifier: Sendable, Hashable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let components: [UInt64]

    public init(_ components: [UInt64]) {
        precondition(components.count >= 2, "OID braucht mindestens zwei Bestandteile")
        self.components = components
    }

    public init(stringLiteral value: String) {
        self.init(value.split(separator: ".").map { UInt64($0)! })
    }

    init(encodedContent: [UInt8]) throws {
        guard !encodedContent.isEmpty, encodedContent.last! & 0x80 == 0 else { throw DERError.malformed }
        var values: [UInt64] = []
        var current: UInt64 = 0
        for byte in encodedContent {
            guard current >> 57 == 0 else { throw DERError.malformed }
            current = current << 7 | UInt64(byte & 0x7F)
            if byte & 0x80 == 0 {
                values.append(current)
                current = 0
            }
        }
        let first = values.removeFirst()
        let head: [UInt64] = first < 40 ? [0, first] : first < 80 ? [1, first - 40] : [2, first - 80]
        components = head + values
    }

    var encodedContent: [UInt8] {
        var bytes: [UInt8] = []
        let values = [components[0] * 40 + components[1]] + components.dropFirst(2)
        for value in values {
            var chunk: [UInt8] = [UInt8(value & 0x7F)]
            var rest = value >> 7
            while rest > 0 {
                chunk.insert(UInt8(rest & 0x7F) | 0x80, at: 0)
                rest >>= 7
            }
            bytes += chunk
        }
        return bytes
    }

    public var description: String { components.map(String.init).joined(separator: ".") }
}

extension ASN1ObjectIdentifier {
    // Algorithmen
    static let rsaEncryption: ASN1ObjectIdentifier = "1.2.840.113549.1.1.1"
    static let sha256WithRSAEncryption: ASN1ObjectIdentifier = "1.2.840.113549.1.1.11"
    static let sha1: ASN1ObjectIdentifier = "1.3.14.3.2.26"
    static let sha256: ASN1ObjectIdentifier = "2.16.840.1.101.3.4.2.1"
    static let sha384: ASN1ObjectIdentifier = "2.16.840.1.101.3.4.2.2"
    static let sha512: ASN1ObjectIdentifier = "2.16.840.1.101.3.4.2.3"
    static let hmacWithSHA1: ASN1ObjectIdentifier = "1.2.840.113549.2.7"
    static let hmacWithSHA256: ASN1ObjectIdentifier = "1.2.840.113549.2.9"
    static let hmacWithSHA384: ASN1ObjectIdentifier = "1.2.840.113549.2.10"
    static let hmacWithSHA512: ASN1ObjectIdentifier = "1.2.840.113549.2.11"
    static let pbes2: ASN1ObjectIdentifier = "1.2.840.113549.1.5.13"
    static let pbkdf2: ASN1ObjectIdentifier = "1.2.840.113549.1.5.12"
    static let aes128CBC: ASN1ObjectIdentifier = "2.16.840.1.101.3.4.1.2"
    static let aes192CBC: ASN1ObjectIdentifier = "2.16.840.1.101.3.4.1.22"
    static let aes256CBC: ASN1ObjectIdentifier = "2.16.840.1.101.3.4.1.42"

    // Namen und Erweiterungen
    static let commonName: ASN1ObjectIdentifier = "2.5.4.3"
    static let emailAddress: ASN1ObjectIdentifier = "1.2.840.113549.1.9.1"
    static let basicConstraints: ASN1ObjectIdentifier = "2.5.29.19"
    static let extendedKeyUsage: ASN1ObjectIdentifier = "2.5.29.37"
    static let subjectKeyIdentifier: ASN1ObjectIdentifier = "2.5.29.14"
    static let subjectAltName: ASN1ObjectIdentifier = "2.5.29.17"
    static let clientAuth: ASN1ObjectIdentifier = "1.3.6.1.5.5.7.3.2"

    // PKCS#7 und PKCS#12
    static let pkcs7Data: ASN1ObjectIdentifier = "1.2.840.113549.1.7.1"
    static let pkcs7EncryptedData: ASN1ObjectIdentifier = "1.2.840.113549.1.7.6"
    static let keyBag: ASN1ObjectIdentifier = "1.2.840.113549.1.12.10.1.1"
    static let pkcs8ShroudedKeyBag: ASN1ObjectIdentifier = "1.2.840.113549.1.12.10.1.2"
    static let certBag: ASN1ObjectIdentifier = "1.2.840.113549.1.12.10.1.3"
    static let x509Certificate: ASN1ObjectIdentifier = "1.2.840.113549.1.9.22.1"
    static let friendlyName: ASN1ObjectIdentifier = "1.2.840.113549.1.9.20"
    static let localKeyID: ASN1ObjectIdentifier = "1.2.840.113549.1.9.21"
}
