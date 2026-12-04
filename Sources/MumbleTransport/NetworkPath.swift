// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

/// Zustand des Netzwegs, unabhängig von Network.framework (damit die
/// Entscheidung über einen Neuaufbau auch unter Linux getestet werden kann).
public struct NetworkPathSnapshot: Sendable, Equatable {
    public enum Interface: String, Sendable, Equatable {
        case wifi, cellular, wiredEthernet, loopback, other
    }

    /// Ein Weg ins Netz besteht.
    public var isSatisfied: Bool
    /// Verfügbare Schnittstellen, bevorzugte zuerst.
    public var interfaces: [Interface]
    /// Teuer (Mobilfunk, persönlicher Hotspot).
    public var isExpensive: Bool
    /// Datensparmodus.
    public var isConstrained: Bool

    public init(isSatisfied: Bool, interfaces: [Interface], isExpensive: Bool = false, isConstrained: Bool = false) {
        self.isSatisfied = isSatisfied
        self.interfaces = interfaces
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    /// Bevorzugte Schnittstelle.
    public var primary: Interface? { isSatisfied ? interfaces.first : nil }

    /// Muss eine Verbindung, die über `previous` aufgebaut wurde, für
    /// diesen Weg neu aufgebaut werden?
    ///
    /// - Netz wieder da (vorher keins): ja.
    /// - Bisherige Schnittstelle verschwunden (WLAN weg, jetzt Mobilfunk): ja.
    /// - Von Mobilfunk zu WLAN oder Kabel: ja; die alte Verbindung liefe
    ///   zwar über Mobilfunk weiter, kostet aber Datenvolumen.
    /// - Sonst (gleiche Schnittstelle, nur Details): nein.
    public func requiresReconnect(from previous: NetworkPathSnapshot) -> Bool {
        guard isSatisfied else { return false }
        guard previous.isSatisfied else { return true }
        guard let old = previous.primary, let new = primary, old != new else { return false }
        if !interfaces.contains(old) { return true }
        return old == .cellular && (new == .wifi || new == .wiredEthernet)
    }

    /// Kurzbeschreibung für das Protokoll, etwa „WLAN“ oder „kein Netz“.
    public var summary: String {
        guard let primary else { return "kein Netz" }
        var text = primary.displayName
        if isExpensive && primary != .cellular { text += " (teuer)" }
        if isConstrained { text += ", Datensparmodus" }
        return text
    }
}

extension NetworkPathSnapshot.Interface {
    public var displayName: String {
        switch self {
        case .wifi: "WLAN"
        case .cellular: "Mobilfunk"
        case .wiredEthernet: "Ethernet"
        case .loopback: "Loopback"
        case .other: "Andere (VPN o. ä.)"
        }
    }
}

#if canImport(Network)
import Foundation
import Network

extension NetworkPathSnapshot {
    public init(_ path: NWPath) {
        self.init(
            isSatisfied: path.status == .satisfied,
            interfaces: path.availableInterfaces.map { Interface($0.type) },
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
    }
}

extension NetworkPathSnapshot.Interface {
    init(_ type: NWInterface.InterfaceType) {
        switch type {
        case .wifi: self = .wifi
        case .cellular: self = .cellular
        case .wiredEthernet: self = .wiredEthernet
        case .loopback: self = .loopback
        case .other: self = .other
        @unknown default: self = .other
        }
    }
}

/// Beobachtet den Netzweg mit `NWPathMonitor`. Der erste Wert kommt kurz
/// nach dem Start; danach jede Änderung. `cancel()` beendet den Strom.
public final class NetworkPathMonitor: @unchecked Sendable {
    public let updates: AsyncStream<NetworkPathSnapshot>

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "MumbleTransport.NetworkPathMonitor")
    private let continuation: AsyncStream<NetworkPathSnapshot>.Continuation

    public init() {
        (updates, continuation) = AsyncStream.makeStream(of: NetworkPathSnapshot.self,
                                                         bufferingPolicy: .bufferingNewest(4))
        let continuation = self.continuation
        monitor.pathUpdateHandler = { path in
            continuation.yield(NetworkPathSnapshot(path))
        }
        monitor.start(queue: queue)
    }

    deinit {
        cancel()
    }

    /// Aktueller Weg (nach dem ersten Update gültig).
    public var current: NetworkPathSnapshot { NetworkPathSnapshot(monitor.currentPath) }

    public func cancel() {
        monitor.cancel()
        continuation.finish()
    }
}
#endif
