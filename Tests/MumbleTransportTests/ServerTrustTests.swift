// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation
import Testing
import MumbleTransport

/// Merkt sich die Aufrufe der Rückfrage.
private actor AskRecorder {
    private(set) var calls: [(fingerprint: String?, previous: String?)] = []
    let answer: Bool

    init(answer: Bool) { self.answer = answer }

    func ask(_ chain: ServerCertificateChain, _ previous: String?) -> Bool {
        calls.append((chain.sha256Fingerprint, previous))
        return answer
    }
}

private final class FreshDefaults: @unchecked Sendable {
    let name = "MumbleTransportTests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: name)! }
    deinit { defaults.removePersistentDomain(forName: name) }
}

@Suite("Serverzertifikat: Fingerabdruck und Vertrauensrichtlinie")
struct ServerTrustTests {
    // „abc“ mit den bekannten Testvektoren aus FIPS 180.
    let der = Data("abc".utf8)
    let sha1 = "A9:99:3E:36:47:06:81:6A:BA:3E:25:71:78:50:C2:6C:9C:D0:D8:9D"
    let sha256 = "BA:78:16:BF:8F:01:CF:EA:41:41:40:DE:5D:AE:22:23:B0:03:61:A3:96:17:7A:9C:B4:10:FF:61:F2:00:15:AD"

    func chain(trusted: Bool = false, der: Data? = nil, host: String = "stwo.biz", port: UInt16 = 8085) -> ServerCertificateChain {
        ServerCertificateChain(host: host, port: port, certificates: [der ?? self.der, Data("ca".utf8)],
                               isTrustedBySystem: trusted, systemTrustError: trusted ? nil : "selbstsigniert")
    }

    @Test func fingerprintsOfLeafCertificate() {
        #expect(CertificateFingerprint.sha1(der) == sha1)
        #expect(CertificateFingerprint.sha256(der) == sha256)
        #expect(chain().sha1Fingerprint == sha1)
        #expect(chain().sha256Fingerprint == sha256)
        #expect(ServerCertificateChain(host: "h", port: 1, certificates: [], isTrustedBySystem: false).sha256Fingerprint == nil)
        #expect(CertificateFingerprint.format([0x0A, 0xFF, 0x00]) == "0A:FF:00")
    }

    @Test func fingerprintComparisonIgnoresFormatting() {
        #expect(CertificateFingerprint.matches("ba7816bf 8f01cfea", "BA:78:16:BF:8F:01:CF:EA"))
        #expect(!CertificateFingerprint.matches("BA:78", "BA:79"))
        #expect(!CertificateFingerprint.matches("", ""))
        #expect(chain().matches(anyOf: [sha1.lowercased()]))
        #expect(chain().matches(anyOf: [sha256.replacingOccurrences(of: ":", with: "")]))
        #expect(!chain().matches(anyOf: ["00:11"]))
    }

    @Test func systemPolicyFollowsSystemTrust() async {
        #expect(await ServerTrustPolicy.system.evaluate(chain(trusted: true)))
        #expect(!(await ServerTrustPolicy.system.evaluate(chain())))
        #expect(await ServerTrustPolicy.acceptAny.evaluate(chain()))
    }

    @Test func pinnedPolicyAcceptsMatchingFingerprint() async {
        #expect(await ServerTrustPolicy.pinned([sha256]).evaluate(chain()))
        #expect(await ServerTrustPolicy.pinned([sha1]).evaluate(chain()))
        #expect(!(await ServerTrustPolicy.pinned(["00:11:22"]).evaluate(chain())))
        #expect(await ServerTrustPolicy.pinned([]).evaluate(chain(trusted: true)))
    }

    @Test func askUserOnlyForUntrustedChains() async {
        let recorder = AskRecorder(answer: false)
        let policy = ServerTrustPolicy.askUser { await recorder.ask($0, nil) }
        #expect(await policy.evaluate(chain(trusted: true)))
        #expect(await recorder.calls.isEmpty)
        #expect(!(await policy.evaluate(chain())))
        #expect(await recorder.calls.map(\.fingerprint) == [sha256])
    }

    @Test func trustOnFirstUseRemembersDecisionPerHostAndPort() async {
        let fresh = FreshDefaults()
        let store = UserDefaultsCertificateStore(defaults: fresh.defaults)
        let accept = AskRecorder(answer: true)
        let policy = ServerTrustPolicy.trustOnFirstUse(store: store) { await accept.ask($0, $1) }

        // Erster Kontakt: Rückfrage, Zustimmung wird gespeichert.
        #expect(await policy.evaluate(chain()))
        #expect(store.fingerprint(host: "STWO.biz", port: 8085) == sha256)
        // Zweiter Kontakt: ohne Rückfrage.
        #expect(await policy.evaluate(chain()))
        #expect(await accept.calls.count == 1)
        // Anderer Port: eigene Entscheidung.
        #expect(await policy.evaluate(chain(port: 64738)))
        #expect(await accept.calls.count == 2)

        // Geändertes Zertifikat: Rückfrage mit dem alten Fingerabdruck;
        // Ablehnung lässt den alten Eintrag stehen.
        let reject = AskRecorder(answer: false)
        let strict = ServerTrustPolicy.trustOnFirstUse(store: store) { await reject.ask($0, $1) }
        let other = Data("andere".utf8)
        #expect(!(await strict.evaluate(chain(der: other))))
        #expect(await reject.calls.first?.previous == sha256)
        #expect(await reject.calls.first?.fingerprint == CertificateFingerprint.sha256(other))
        #expect(store.fingerprint(host: "stwo.biz", port: 8085) == sha256)

        // Wird über einen zweiten Zugriff auf dieselben Defaults gelesen.
        #expect(UserDefaultsCertificateStore(defaults: fresh.defaults).fingerprint(host: "stwo.biz", port: 8085) == sha256)
        store.setFingerprint(nil, host: "stwo.biz", port: 8085)
        #expect(store.fingerprint(host: "stwo.biz", port: 8085) == nil)
    }

    @Test func entryKeysBracketIPv6Hosts() {
        #expect(UserDefaultsCertificateStore.entryKey(host: "Mumble.Example.org", port: 64738) == "mumble.example.org:64738")
        #expect(UserDefaultsCertificateStore.entryKey(host: "2001:db8::1", port: 64738) == "[2001:db8::1]:64738")
    }

    @Test func storedEntriesCanBeListedAndRemoved() {
        let fresh = FreshDefaults()
        let store = UserDefaultsCertificateStore(defaults: fresh.defaults)
        #expect(store.allEntries().isEmpty)
        store.setFingerprint("AA:BB", host: "stwo.biz", port: 8085)
        store.setFingerprint("CC:DD", host: "2001:db8::1", port: 64738)
        store.setFingerprint("EE:FF", host: "Alpha.example.org", port: 64738)
        let entries = store.allEntries()
        #expect(entries.map(\.host) == ["2001:db8::1", "alpha.example.org", "stwo.biz"])
        #expect(entries.map(\.port) == [64738, 64738, 8085])
        #expect(entries.first?.fingerprint == "CC:DD")
        #expect(entries.first?.id == "[2001:db8::1]:64738")

        store.setFingerprint(nil, host: entries[2].host, port: entries[2].port)
        #expect(store.allEntries().count == 2)
        store.removeAll()
        #expect(store.allEntries().isEmpty)

        #expect(UserDefaultsCertificateStore.parseEntryKey("host") == nil)
        #expect(UserDefaultsCertificateStore.parseEntryKey(":1") == nil)
        #expect(UserDefaultsCertificateStore.parseEntryKey("h:70000") == nil)
    }

    @Test func rejectionErrorNamesFingerprint() {
        let error = TransportError.serverCertificateRejected(fingerprint: sha256)
        #expect(String(describing: error).contains(sha256))
    }
}
