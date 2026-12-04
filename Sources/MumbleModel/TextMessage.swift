// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Recipient of a text message.
public enum TextMessageTarget: Sendable, Equatable, Hashable {
    /// Everyone in the channel.
    case channel(UInt32)
    /// Channel with all subchannels.
    case tree(UInt32)
    /// Individual users (private).
    case users([UInt32])
}

/// A message in the chat history, received or sent by oneself.
public struct ChatMessage: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable, Hashable {
        case channel(UInt32)
        case tree(UInt32)
        /// Private; `peer` is the sender (received) or recipient (sent).
        case privateMessage(peer: UInt32)
        /// From the server itself (without sender), such as admin notices.
        case server
    }

    public let id: UUID
    public let date: Date
    /// Session of the sender; `nil` for the server.
    public let senderSession: UInt32?
    public let senderName: String
    /// Plain text for display.
    public let text: String
    /// Original content (HTML).
    public let html: String
    public let kind: Kind
    public let isOwn: Bool
    /// Name of the channel or conversation partner at the time of the message.
    public let targetName: String?

    public init(id: UUID = UUID(), date: Date = Date(), senderSession: UInt32?, senderName: String,
                text: String, html: String, kind: Kind, isOwn: Bool, targetName: String? = nil) {
        self.id = id
        self.date = date
        self.senderSession = senderSession
        self.senderName = senderName
        self.text = text
        self.html = html
        self.kind = kind
        self.isOwn = isOwn
        self.targetName = targetName
    }

    /// Received message; names are read from the current state.
    public init(received message: ReceivedTextMessage, state: ServerState, date: Date = Date()) {
        let kind: Kind
        if let sender = message.actor, !message.targetSessions.isEmpty {
            kind = .privateMessage(peer: sender)
        } else if let channel = message.targetChannels.first {
            kind = .channel(channel)
        } else if let tree = message.targetTrees.first {
            kind = .tree(tree)
        } else if let sender = message.actor {
            kind = .privateMessage(peer: sender)
        } else {
            kind = .server
        }
        let senderName = message.actor.map { state.users[$0]?.name ?? String(localized: "Session \(String($0))", bundle: .module) } ?? "Server"
        self.init(date: date, senderSession: message.actor, senderName: senderName,
                  text: TextMessageFormatter.plainText(fromHTML: message.message), html: message.message,
                  kind: kind, isOwn: false, targetName: Self.targetName(of: kind, state: state))
    }

    /// Message sent by oneself.
    public init(own text: String, html: String, target: TextMessageTarget, state: ServerState, date: Date = Date()) {
        let kind: Kind = switch target {
        case .channel(let id): .channel(id)
        case .tree(let id): .tree(id)
        case .users(let sessions): sessions.first.map { .privateMessage(peer: $0) } ?? .server
        }
        self.init(date: date, senderSession: state.ownSession, senderName: state.ownUser?.name ?? String(localized: "Me", bundle: .module),
                  text: text, html: html, kind: kind, isOwn: true, targetName: Self.targetName(of: kind, state: state))
    }

    private static func targetName(of kind: Kind, state: ServerState) -> String? {
        switch kind {
        case .channel(let id), .tree(let id): state.channels[id].map { $0.name.isEmpty ? String(localized: "Channel \(String(id))", bundle: .module) : $0.name }
        case .privateMessage(let peer): state.users[peer]?.name
        case .server: nil
        }
    }

    /// Does the message belong in the history of this channel (channel, or a
    /// tree that contains it)?
    public func belongs(toChannel channelID: UInt32, in state: ServerState) -> Bool {
        switch kind {
        case .channel(let id): id == channelID
        case .tree(let id): state.isDescendant(channelID, of: id)
        case .privateMessage, .server: false
        }
    }
}

/// Conversion between the HTML of Mumble text messages and plain text.
public enum TextMessageFormatter {
    /// Plain text for display: line breaks from `<br>`, `<p>`, `<div>`
    /// and lists, links as "text (address)", images as "[Image]", other
    /// tags removed, entities resolved.
    public static func plainText(fromHTML html: String) -> String {
        guard html.contains("<") || html.contains("&") else {
            return html.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var output = ""
        var skipDepth = 0
        var linkHref: String?
        var linkTextStart: String.Index?
        var index = html.startIndex

        func appendText(_ text: Substring) {
            // Whitespace in the HTML source counts as a single space.
            for character in text {
                if character.isWhitespace {
                    if let last = output.last, !last.isWhitespace { output.append(" ") }
                } else {
                    output.append(character)
                }
            }
        }
        func newline() {
            while output.last == " " { output.removeLast() }
            output.append("\n")
        }

        while index < html.endIndex {
            guard html[index] == "<" else {
                let next = html[index...].firstIndex(of: "<") ?? html.endIndex
                if skipDepth == 0 { appendText(html[index..<next]) }
                index = next
                continue
            }
            guard let close = html[index...].firstIndex(of: ">") else {
                if skipDepth == 0 { appendText(html[index...]) }
                break
            }
            let tag = Tag(html[html.index(after: index)..<close])
            index = html.index(after: close)

            switch tag.name {
            case "style", "script", "head", "title":
                if tag.isClosing { skipDepth = max(0, skipDepth - 1) } else if !tag.isSelfClosing { skipDepth += 1 }
                continue
            default:
                break
            }
            guard skipDepth == 0 else { continue }

            switch tag.name {
            case "br":
                newline()
            case "p", "div", "tr", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "table", "blockquote", "pre":
                if !output.isEmpty && output.last != "\n" { newline() }
            case "li":
                if !tag.isClosing {
                    if !output.isEmpty && output.last != "\n" { newline() }
                    output.append("• ")
                }
            case "td", "th":
                if !tag.isClosing, let last = output.last, last != "\n", last != " " { output.append(" ") }
            case "img":
                output.append(tag.attribute("alt").flatMap { $0.isEmpty ? nil : "[\($0)]" } ?? String(localized: "[Image]", bundle: .module))
            case "a":
                if tag.isClosing {
                    if let href = linkHref, let start = linkTextStart {
                        let text = output[start...].trimmingCharacters(in: .whitespaces)
                        let target = decodeEntities(href)
                        if !target.isEmpty && text != target && !target.hasPrefix("javascript:") {
                            output.append(text.isEmpty ? target : " (\(target))")
                        }
                    }
                    linkHref = nil
                    linkTextStart = nil
                } else {
                    linkHref = tag.attribute("href")
                    linkTextStart = output.endIndex
                }
            default:
                break
            }
        }

        let lines = decodeEntities(output)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        // At most one empty line in a row.
        var result: [String] = []
        for line in lines where !(line.isEmpty && (result.last?.isEmpty ?? true)) {
            result.append(line)
        }
        while result.last?.isEmpty == true { result.removeLast() }
        return result.joined(separator: "\n")
    }

    /// HTML for sending: special characters escaped, line breaks as
    /// `<br />` (the way the desktop client sends plain text).
    public static func html(fromPlainText text: String) -> String {
        var result = ""
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines) {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "\n", "\r\n": result += "<br />"
            default: result.append(character)
            }
        }
        return result
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "auml": "ä", "ouml": "ö", "uuml": "ü", "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß",
        "euro": "€", "copy": "©", "reg": "®", "deg": "°", "hellip": "…", "ndash": "–", "mdash": "—",
    ]

    /// Resolves named and numeric entities; unknown ones are left as they are.
    public static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "&", let semicolon = text[index...].prefix(12).firstIndex(of: ";") else {
                result.append(text[index])
                index = text.index(after: index)
                continue
            }
            let name = text[text.index(after: index)..<semicolon]
            var replacement: String?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                replacement = UInt32(name.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else if name.hasPrefix("#") {
                replacement = UInt32(name.dropFirst()).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
            } else {
                replacement = namedEntities[String(name)]
            }
            if let replacement {
                result += replacement
                index = text.index(after: semicolon)
            } else {
                result.append("&")
                index = text.index(after: index)
            }
        }
        return result
    }

    /// A tag with name and attributes (simple reading, without validation).
    private struct Tag {
        let name: String
        let isClosing: Bool
        let isSelfClosing: Bool
        private let attributes: [String: String]

        init(_ source: Substring) {
            var body = source.trimmingCharacters(in: .whitespacesAndNewlines)
            isClosing = body.hasPrefix("/")
            if isClosing { body.removeFirst() }
            isSelfClosing = body.hasSuffix("/")
            if isSelfClosing { body.removeLast() }
            let nameEnd = body.firstIndex { $0.isWhitespace } ?? body.endIndex
            name = body[..<nameEnd].lowercased()
            attributes = Self.parseAttributes(body[nameEnd...])
        }

        func attribute(_ name: String) -> String? { attributes[name] }

        private static func parseAttributes(_ text: Substring) -> [String: String] {
            var result: [String: String] = [:]
            var rest = text[...]
            while true {
                rest = rest.drop { $0.isWhitespace }
                guard !rest.isEmpty else { break }
                let nameEnd = rest.firstIndex { $0 == "=" || $0.isWhitespace } ?? rest.endIndex
                let name = rest[..<nameEnd].lowercased()
                rest = rest[nameEnd...].drop { $0.isWhitespace }
                guard rest.first == "=" else {
                    if !name.isEmpty { result[name] = "" }
                    continue
                }
                rest = rest.dropFirst().drop { $0.isWhitespace }
                var value: Substring
                if let quote = rest.first, quote == "\"" || quote == "'" {
                    let afterQuote = rest.dropFirst()
                    let end = afterQuote.firstIndex(of: quote) ?? afterQuote.endIndex
                    value = afterQuote[..<end]
                    rest = end < afterQuote.endIndex ? afterQuote[afterQuote.index(after: end)...] : afterQuote[end...]
                } else {
                    let end = rest.firstIndex { $0.isWhitespace } ?? rest.endIndex
                    value = rest[..<end]
                    rest = rest[end...]
                }
                if !name.isEmpty { result[name] = String(value) }
            }
            return result
        }
    }
}
