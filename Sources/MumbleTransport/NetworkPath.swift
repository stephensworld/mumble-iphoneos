// Copyright (C) 2026 Stephan Eichmeier, DL4STE
// SPDX-License-Identifier: BSD-3-Clause

import Foundation

/// State of the network path, independent of Network.framework (so that
/// the decision about reconnecting can be tested on Linux too).
public struct NetworkPathSnapshot: Sendable, Equatable {
    public enum Interface: String, Sendable, Equatable {
        case wifi, cellular, wiredEthernet, loopback, other
    }

    /// A path to the network exists.
    public var isSatisfied: Bool
    /// Available interfaces, preferred first.
    public var interfaces: [Interface]
    /// Expensive (cellular, personal hotspot).
    public var isExpensive: Bool
    /// Low Data Mode.
    public var isConstrained: Bool

    public init(isSatisfied: Bool, interfaces: [Interface], isExpensive: Bool = false, isConstrained: Bool = false) {
        self.isSatisfied = isSatisfied
        self.interfaces = interfaces
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    /// Preferred interface.
    public var primary: Interface? { isSatisfied ? interfaces.first : nil }

    /// Does a connection that was established over `previous` have to be
    /// re-established for this path?
    ///
    /// - Network back (none before): yes.
    /// - Previous interface gone (Wi-Fi gone, now cellular): yes.
    /// - From cellular to Wi-Fi or wired: yes; the old connection would keep
    ///   running over cellular, but it costs data volume.
    /// - Otherwise (same interface, only details): no.
    public func requiresReconnect(from previous: NetworkPathSnapshot) -> Bool {
        guard isSatisfied else { return false }
        guard previous.isSatisfied else { return true }
        guard let old = previous.primary, let new = primary, old != new else { return false }
        if !interfaces.contains(old) { return true }
        return old == .cellular && (new == .wifi || new == .wiredEthernet)
    }

    /// Short description for the log and the status line, such as "Wi-Fi" or "no network".
    public var summary: String {
        guard let primary else { return String(localized: "no network", bundle: .module) }
        var text = primary.displayName
        if isExpensive && primary != .cellular { text = String(localized: "\(text) (expensive)", bundle: .module) }
        if isConstrained { text = String(localized: "\(text), Low Data Mode", bundle: .module) }
        return text
    }
}

extension NetworkPathSnapshot.Interface {
    public var displayName: String {
        switch self {
        case .wifi: String(localized: "Wi-Fi", bundle: .module)
        case .cellular: String(localized: "Cellular", bundle: .module)
        case .wiredEthernet: String(localized: "Ethernet", bundle: .module)
        case .loopback: String(localized: "Loopback", bundle: .module)
        case .other: String(localized: "Other (VPN etc.)", bundle: .module)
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

/// Observes the network path with `NWPathMonitor`. The first value arrives
/// shortly after the start; after that every change. `cancel()` ends the stream.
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

    /// Current path (valid after the first update).
    public var current: NetworkPathSnapshot { NetworkPathSnapshot(monitor.currentPath) }

    public func cancel() {
        monitor.cancel()
        continuation.finish()
    }
}
#endif
