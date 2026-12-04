// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Testing
@testable import MumbleTransport

@Suite("Network path: reconnecting after a change")
struct NetworkPathTests {
    private let wifi = NetworkPathSnapshot(isSatisfied: true, interfaces: [.wifi, .cellular])
    private let wifiOnly = NetworkPathSnapshot(isSatisfied: true, interfaces: [.wifi])
    private let cellular = NetworkPathSnapshot(isSatisfied: true, interfaces: [.cellular], isExpensive: true)
    private let none = NetworkPathSnapshot(isSatisfied: false, interfaces: [])

    @Test func wifiLostToCellularRequiresReconnect() {
        #expect(cellular.requiresReconnect(from: wifi))
        #expect(cellular.requiresReconnect(from: wifiOnly))
    }

    @Test func cellularToWifiRequiresReconnect() {
        // Cellular stays available, but Wi-Fi is better and cheaper.
        #expect(wifi.requiresReconnect(from: cellular))
        let wired = NetworkPathSnapshot(isSatisfied: true, interfaces: [.wiredEthernet, .cellular])
        #expect(wired.requiresReconnect(from: cellular))
    }

    @Test func networkBackRequiresReconnect() {
        #expect(wifi.requiresReconnect(from: none))
        #expect(cellular.requiresReconnect(from: none))
    }

    @Test func noNetworkNeverRequiresReconnect() {
        #expect(!none.requiresReconnect(from: wifi))
        #expect(!none.requiresReconnect(from: none))
    }

    @Test func sameInterfaceKeepsConnection() {
        #expect(!wifiOnly.requiresReconnect(from: wifi))
        #expect(!wifi.requiresReconnect(from: wifiOnly))
        var constrained = cellular
        constrained.isConstrained = true
        #expect(!constrained.requiresReconnect(from: cellular))
    }

    @Test func vpnOnTopOfOldInterfaceKeepsConnection() {
        // VPN is added, Wi-Fi stays available: no need to reconnect.
        let vpn = NetworkPathSnapshot(isSatisfied: true, interfaces: [.other, .wifi])
        #expect(!vpn.requiresReconnect(from: wifi))
        // VPN instead of Wi-Fi, Wi-Fi gone: reconnect.
        let vpnOverCellular = NetworkPathSnapshot(isSatisfied: true, interfaces: [.other, .cellular])
        #expect(vpnOverCellular.requiresReconnect(from: wifi))
    }

    @Test func summaries() {
        #expect(matchesLocalized(wifi.summary, en: "Wi-Fi", de: "WLAN"))
        #expect(matchesLocalized(cellular.summary, en: "Cellular", de: "Mobilfunk"))
        #expect(matchesLocalized(none.summary, en: "no network", de: "kein Netz"))
        let hotspot = NetworkPathSnapshot(isSatisfied: true, interfaces: [.wifi], isExpensive: true, isConstrained: true)
        #expect(matchesLocalized(hotspot.summary, en: "Wi-Fi (expensive), Low Data Mode", de: "WLAN (teuer), Datensparmodus"))
        #expect(none.primary == nil)
    }
}
