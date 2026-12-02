//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// NetworkMonitor.swift
//

import Foundation
#if canImport(Network)
import Network
#endif

/// Tracks the machine's network connectivity so internet-dependent tools can
/// fail fast with a clear message instead of waiting for a request timeout.
///
/// On Apple platforms (with the Network framework) detection is interface-level
/// via NWPathMonitor: a satisfied path is treated as online. Everywhere else —
/// Windows, Linux — NWPathMonitor is unavailable, so connectivity is instead
/// detected by a periodic HTTP reachability probe (via the HTTP helper) against a small
/// endpoint, with a short timeout.
///
/// On the probe backend, polling happens on a low-frequency cadence: every five
/// minutes while the machine is online with no recent failure, every ten seconds
/// otherwise — aggressive while offline or flapping, cheap when healthy. A probe
/// flips the state to offline only after two consecutive failures (one success
/// restores it), so a single blip never triggers a spurious "offline" note.
/// Until the first probe completes the monitor fails open and assumes online,
/// so tools are never blocked before monitoring has produced a result.
///
/// Detection is an interface-level path check on Apple platforms and an
/// internet-reachability check on the probe backend: a satisfied path is treated
/// as online, and any completed probe response is treated as online.
public actor NetworkMonitor {
    /// The endpoint used by the non-Apple reachability backend.
    private static let probeURL = URL(string: "https://www.google.com/generate_204")!
    private static let probeTimeout: TimeInterval = 5
    private static let healthyInterval: TimeInterval = 300
    private static let unhealthyInterval: TimeInterval = 10
    private static let failuresBeforeOffline = 2

    /// The reachability probe used on platforms without NWPathMonitor. Any
    /// completed HTTP response counts as online — redirects and error statuses
    /// all prove the path works; only a failed request proves it does not.
    private static let defaultProbe: @Sendable () async -> Bool = {
        do {
            _ = try await HTTP.send(method: "HEAD", url: probeURL, timeout: probeTimeout)
            return true
        } catch {
            return false
        }
    }

    public static let shared = NetworkMonitor()

    #if canImport(Network)
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.terrapin.network-monitor")
    #endif
    /// The reachability probe used when the monitor runs without NWPathMonitor
    /// (Windows, Linux), or when a test injects a stub via the internal init.
    /// Nil on Apple platforms with the public init, which uses NWPathMonitor.
    private let probe: (@Sendable () async -> Bool)?
    private let healthyInterval: TimeInterval
    private let unhealthyInterval: TimeInterval
    private var probeTask: Task<Void, Never>?
    // Fail open: assume online until the first result says otherwise,
    // so tools are never blocked before monitoring has produced a result.
    private var online = true
    private var started = false
    private var consecutiveFailures = 0

    public init() {
        #if canImport(Network)
        self.probe = nil
        #else
        self.probe = Self.defaultProbe
        #endif
        self.healthyInterval = Self.healthyInterval
        self.unhealthyInterval = Self.unhealthyInterval
    }

    /// Test seam: a monitor that probes with the injected closure instead of
    /// the platform default. Exercising the shared probe-loop logic with a stub
    /// makes it testable on any platform.
    internal init(
        probe: @escaping @Sendable () async -> Bool,
        healthyInterval: TimeInterval = NetworkMonitor.healthyInterval,
        unhealthyInterval: TimeInterval = NetworkMonitor.unhealthyInterval
    ) {
        self.probe = probe
        self.healthyInterval = healthyInterval
        self.unhealthyInterval = unhealthyInterval
    }

    /// Starts monitoring. Safe to call multiple times.
    public func start() {
        guard !started else { return }
        started = true
        if let probe {
            startProbeBackend(probe: probe)
            return
        }
        #if canImport(Network)
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            Task { await self.update(online: path.status == .satisfied) }
        }
        monitor.start(queue: queue)
        #endif
    }

    /// Whether the machine currently has a network path (Wi-Fi, Ethernet,
    /// cellular, ...). Fails open (true) until the first path update or probe
    /// completes.
    public var isOnline: Bool { online }

    /// Cancels the probe loop. Never called by the CLI — the shared singleton
    /// runs for the process lifetime — so this is only ever called by tests.
    internal func stop() {
        probeTask?.cancel()
    }

    deinit {
        probeTask?.cancel()
    }

    private func startProbeBackend(probe: @escaping @Sendable () async -> Bool) {
        let healthy = healthyInterval
        let unhealthy = unhealthyInterval
        probeTask = Task { [weak self] in
            while !Task.isCancelled {
                let reachable = await probe()
                guard let self else { return }
                let nanos = await self.record(reachable: reachable, healthy: healthy, unhealthy: unhealthy)
                try? await Task.sleep(nanoseconds: nanos)
            }
        }
    }

    /// Applies a probe result to the state and returns how long to wait before
    /// the next probe: the healthy cadence when online with no recent failure,
    /// the unhealthy cadence otherwise — a recent failure means the next probe
    /// may confirm or clear it, so the monitor re-checks soon rather than
    /// waiting out the healthy interval.
    @discardableResult
    private func record(reachable: Bool, healthy: TimeInterval, unhealthy: TimeInterval) -> UInt64 {
        if reachable {
            consecutiveFailures = 0
            online = true
        } else {
            consecutiveFailures += 1
            if consecutiveFailures >= Self.failuresBeforeOffline {
                online = false
            }
        }
        let healthyNow = online && consecutiveFailures == 0
        let interval = healthyNow ? healthy : unhealthy
        return UInt64(interval * 1_000_000_000)
    }

    private func update(online newValue: Bool) {
        online = newValue
    }

    /// Returns a note to inject into the conversation when the network state
    /// changed since the previous turn, or nil when there is nothing to
    /// report. `previous` is nil on the first turn for a session.
    public static func transitionNote(online: Bool, previous: Bool?) -> String? {
        switch (previous, online) {
        case (nil, false), (true, false):
            return """
            System Note: The machine is currently offline. web_search and web_fetch will fail until the connection is restored. Do not attempt web tools; rely on local files and your existing knowledge, and let the user know the network is down.
            """
        case (false, true):
            return "System Note: The network connection has been restored. web_search and web_fetch are available again."
        default:
            return nil
        }
    }
}
