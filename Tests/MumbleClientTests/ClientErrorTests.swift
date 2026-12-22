// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
@testable import MumbleClient

@Suite("Client error texts")
struct ClientErrorTests {
    @Test func readableDescriptions() {
        #expect(matchesLocalized(ClientError.notSynchronized.localizedDescription,
                                 en: "not connected to the server yet", de: "noch nicht mit dem Server verbunden"))
        #expect(matchesLocalized(ClientError.messageTooLong(limit: 50).localizedDescription,
                                 en: "the message is longer than 50 characters",
                                 de: "die Nachricht ist länger als 50 Zeichen"))
        #expect(matchesLocalized(String(describing: ClientError.disconnected("Server full")),
                                 en: "disconnected: Server full", de: "getrennt: Server full"))
    }
}
