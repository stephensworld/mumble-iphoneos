// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import MumbleProto
import Testing
@testable import MumbleModel

@Suite("Text messages")
struct TextMessageTests {
    typealias F = TextMessageFormatter

    @Test func plainTextPassesThrough() {
        #expect(F.plainText(fromHTML: "  Hallo Welt ") == "Hallo Welt")
    }

    @Test func desktopStyleHTML() {
        #expect(F.plainText(fromHTML: "Erste Zeile<br />Zweite &amp; dritte") == "Erste Zeile\nZweite & dritte")
        #expect(F.plainText(fromHTML: "<p>Absatz 1</p><p>Absatz 2</p>") == "Absatz 1\nAbsatz 2")
        #expect(F.plainText(fromHTML: "a&lt;b&gt;c &quot;d&quot; &#39;e&#39; &#x263A; &uuml;") == "a<b>c \"d\" 'e' ☺ ü")
        #expect(F.plainText(fromHTML: "<span>Text  mit\n\n  viel   Leerraum</span>") == "Text mit viel Leerraum")
        #expect(F.plainText(fromHTML: "<b>fett</b> und <i>kursiv</i>") == "fett und kursiv")
    }

    @Test func richTextDocumentFromQt() {
        let html = """
        <!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.0//EN"><html><head><meta name="qrichtext" content="1" />\
        <style type="text/css">p, li { white-space: pre-wrap; }</style></head>\
        <body style=" font-family:'Sans';"><p style="margin:0px;">Hallo <span style=" font-weight:600;">Funk</span></p>\
        <ul><li>eins</li><li>zwei</li></ul></body></html>
        """
        #expect(F.plainText(fromHTML: html) == "Hallo Funk\n• eins\n• zwei")
    }

    @Test func linksAndImages() {
        #expect(F.plainText(fromHTML: "<a href=\"https://dl4ste.de\">Seite</a>") == "Seite (https://dl4ste.de)")
        #expect(F.plainText(fromHTML: "<a href='https://dl4ste.de'>https://dl4ste.de</a>") == "https://dl4ste.de")
        #expect(F.plainText(fromHTML: "<a href=https://a.b/?x=1&amp;y=2></a>") == "https://a.b/?x=1&y=2")
        #expect(matchesLocalized(F.plainText(fromHTML: "Image: <img src=\"data:image/png;base64,AAAA\" />"),
                                en: "Image: [Image]", de: "Image: [Bild]"))
        #expect(F.plainText(fromHTML: "<img alt=\"Logo\" src=\"x\">") == "[Logo]")
    }

    @Test func brokenMarkupDoesNotCrash() {
        #expect(F.plainText(fromHTML: "a < b") == "a < b")
        #expect(F.plainText(fromHTML: "<<>>") == ">")
        #expect(F.plainText(fromHTML: "&unbekannt; &") == "&unbekannt; &")
        #expect(F.plainText(fromHTML: "<a href=\"x\">offen") == "offen")
    }

    @Test func plainTextToHTML() {
        #expect(F.html(fromPlainText: "a < b & c > \"d\"") == "a &lt; b &amp; c &gt; &quot;d&quot;")
        #expect(F.html(fromPlainText: "Zeile 1\nZeile 2\n") == "Zeile 1<br />Zeile 2")
        let text = "Umlaute äöü <&>\nzweite Zeile"
        #expect(F.plainText(fromHTML: F.html(fromPlainText: text)) == text)
    }

    private func state() -> ServerState {
        var state = ServerState()
        state.apply(basicLogin)
        return state
    }

    @Test func receivedChannelMessage() {
        let message = ReceivedTextMessage(actor: 7, targetSessions: [], targetChannels: [1], targetTrees: [],
                                          message: "Hallo<br/>Relais")
        let chat = ChatMessage(received: message, state: state())
        #expect(chat.senderName == "DB0XYZ")
        #expect(chat.senderSession == 7)
        #expect(chat.text == "Hallo\nRelais")
        #expect(chat.kind == .channel(1))
        #expect(chat.targetName == "Relais")
        #expect(!chat.isOwn)
        #expect(chat.belongs(toChannel: 1, in: state()))
        #expect(!chat.belongs(toChannel: 3, in: state()))
    }

    @Test func receivedPrivateTreeAndServerMessages() {
        let privateMessage = ChatMessage(received: ReceivedTextMessage(actor: 7, targetSessions: [5], targetChannels: [],
                                                                       targetTrees: [], message: "psst"), state: state())
        #expect(privateMessage.kind == .privateMessage(peer: 7))
        #expect(privateMessage.targetName == "DB0XYZ")

        let tree = ChatMessage(received: ReceivedTextMessage(actor: 5, targetSessions: [], targetChannels: [],
                                                             targetTrees: [1], message: "alle"), state: state())
        #expect(tree.kind == .tree(1))
        #expect(tree.belongs(toChannel: 3, in: state()))
        #expect(!tree.belongs(toChannel: 2, in: state()))

        let server = ChatMessage(received: ReceivedTextMessage(actor: nil, targetSessions: [5], targetChannels: [],
                                                               targetTrees: [], message: "Wartung"), state: state())
        #expect(server.kind == .server)
        #expect(server.senderName == "Server")

        let unknown = ChatMessage(received: ReceivedTextMessage(actor: 99, targetSessions: [], targetChannels: [2],
                                                                targetTrees: [], message: "x"), state: state())
        #expect(matchesLocalized(unknown.senderName, en: "Session 99", de: "Sitzung 99"))
    }

    @Test func ownMessage() {
        let chat = ChatMessage(own: "Hi", html: "Hi", target: .users([7]), state: state())
        #expect(chat.isOwn)
        #expect(chat.senderName == "DL4STE")
        #expect(chat.kind == .privateMessage(peer: 7))
        #expect(chat.targetName == "DB0XYZ")
        let channel = ChatMessage(own: "Hi", html: "Hi", target: .channel(2), state: state())
        #expect(channel.kind == .channel(2))
        #expect(channel.targetName == "Ortsverband")
    }

    @Test func serverStateReportsTextMessage() {
        var state = state()
        var m = MumbleProto_TextMessage()
        m.actor = 7
        m.channelID = [0]
        m.message = "Moin"
        let events = state.apply(.textMessage(m))
        guard case .textMessage(let received)? = events.first else {
            Issue.record("no event")
            return
        }
        #expect(ChatMessage(received: received, state: state).text == "Moin")
    }
}
