// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// Empfänger einer Textnachricht.
public enum TextMessageTarget: Sendable, Equatable, Hashable {
    /// Alle im Kanal.
    case channel(UInt32)
    /// Kanal mit allen Unterkanälen.
    case tree(UInt32)
    /// Einzelne Benutzer (privat).
    case users([UInt32])
}

/// Eine Nachricht im Chatverlauf, empfangen oder selbst gesendet.
public struct ChatMessage: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable, Hashable {
        case channel(UInt32)
        case tree(UInt32)
        /// Privat; `peer` ist der Absender (empfangen) bzw. Empfänger (gesendet).
        case privateMessage(peer: UInt32)
        /// Vom Server selbst (ohne Absender), etwa Admin-Meldungen.
        case server
    }

    public let id: UUID
    public let date: Date
    /// Sitzung des Absenders; `nil` beim Server.
    public let senderSession: UInt32?
    public let senderName: String
    /// Klartext für die Anzeige.
    public let text: String
    /// Ursprünglicher Inhalt (HTML).
    public let html: String
    public let kind: Kind
    public let isOwn: Bool
    /// Name des Kanals bzw. Gesprächspartners zum Zeitpunkt der Nachricht.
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

    /// Empfangene Nachricht; Namen werden aus dem aktuellen Zustand gelesen.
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
        let senderName = message.actor.map { state.users[$0]?.name ?? "Sitzung \($0)" } ?? "Server"
        self.init(date: date, senderSession: message.actor, senderName: senderName,
                  text: TextMessageFormatter.plainText(fromHTML: message.message), html: message.message,
                  kind: kind, isOwn: false, targetName: Self.targetName(of: kind, state: state))
    }

    /// Selbst gesendete Nachricht.
    public init(own text: String, html: String, target: TextMessageTarget, state: ServerState, date: Date = Date()) {
        let kind: Kind = switch target {
        case .channel(let id): .channel(id)
        case .tree(let id): .tree(id)
        case .users(let sessions): sessions.first.map { .privateMessage(peer: $0) } ?? .server
        }
        self.init(date: date, senderSession: state.ownSession, senderName: state.ownUser?.name ?? "Ich",
                  text: text, html: html, kind: kind, isOwn: true, targetName: Self.targetName(of: kind, state: state))
    }

    private static func targetName(of kind: Kind, state: ServerState) -> String? {
        switch kind {
        case .channel(let id), .tree(let id): state.channels[id].map { $0.name.isEmpty ? "Kanal \(id)" : $0.name }
        case .privateMessage(let peer): state.users[peer]?.name
        case .server: nil
        }
    }

    /// Gehört die Nachricht in den Verlauf dieses Kanals (Kanal oder Baum,
    /// der ihn enthält)?
    public func belongs(toChannel channelID: UInt32, in state: ServerState) -> Bool {
        switch kind {
        case .channel(let id): id == channelID
        case .tree(let id): state.isDescendant(channelID, of: id)
        case .privateMessage, .server: false
        }
    }
}

/// Umwandlung zwischen dem HTML der Mumble-Textnachrichten und Klartext.
public enum TextMessageFormatter {
    /// Klartext für die Anzeige: Zeilenumbrüche aus `<br>`, `<p>`, `<div>`
    /// und Listen, Links als „Text (Adresse)“, Bilder als „[Bild]“, übrige
    /// Tags entfernt, Entitäten aufgelöst.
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
            // Leerraum im HTML-Quelltext zählt wie ein Leerzeichen.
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
                output.append(tag.attribute("alt").flatMap { $0.isEmpty ? nil : "[\($0)]" } ?? "[Bild]")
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
        // Höchstens eine Leerzeile hintereinander.
        var result: [String] = []
        for line in lines where !(line.isEmpty && (result.last?.isEmpty ?? true)) {
            result.append(line)
        }
        while result.last?.isEmpty == true { result.removeLast() }
        return result.joined(separator: "\n")
    }

    /// HTML für den Versand: Sonderzeichen maskiert, Zeilenumbrüche als
    /// `<br />` (wie der Desktop-Client Klartext verschickt).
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

    /// Löst benannte und numerische Entitäten auf; unbekannte bleiben stehen.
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

    /// Ein Tag mit Namen und Attributen (einfaches Lesen, ohne Prüfung).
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
