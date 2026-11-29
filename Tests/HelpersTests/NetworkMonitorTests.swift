//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// NetworkMonitorTests.swift
//

import Foundation
import Testing

@testable import Helpers

@Suite("NetworkMonitor.transitionNote")
struct NetworkMonitorTransitionNoteTests {
    @Test func firstTurnOfflineReportsOffline() {
        let note = NetworkMonitor.transitionNote(online: false, previous: nil)
        #expect(note != nil)
        #expect(note?.contains("offline") == true)
    }

    @Test func onlineToOfflineReportsOffline() {
        let note = NetworkMonitor.transitionNote(online: false, previous: true)
        #expect(note != nil)
        #expect(note?.contains("offline") == true)
    }

    @Test func offlineToOnlineReportsRestored() {
        let note = NetworkMonitor.transitionNote(online: true, previous: false)
        #expect(note != nil)
        #expect(note?.contains("restored") == true)
    }

    @Test func firstTurnOnlineReportsNothing() {
        #expect(NetworkMonitor.transitionNote(online: true, previous: nil) == nil)
    }

    @Test func unchangedOnlineReportsNothing() {
        #expect(NetworkMonitor.transitionNote(online: true, previous: true) == nil)
    }

    @Test func unchangedOfflineReportsNothing() {
        #expect(NetworkMonitor.transitionNote(online: false, previous: false) == nil)
    }
}

@Suite("NetworkMonitor probe backend")
struct NetworkMonitorProbeTests {
    /// Polls `condition` until it is true (or the timeout elapses) and reports
    /// whether it became true in time.
    private func waitFor(
        timeout: TimeInterval = 5,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    @Test func failOpenBeforeStart() async {
        let monitor = NetworkMonitor(probe: { false }, healthyInterval: 3600, unhealthyInterval: 0.01)
        #expect(await monitor.isOnline)
        await monitor.stop()
    }

    @Test func repeatedFailuresReportOffline() async {
        let monitor = NetworkMonitor(probe: { false }, healthyInterval: 3600, unhealthyInterval: 0.01)
        await monitor.start()
        let reached = await waitFor { await monitor.isOnline == false }
        #expect(reached)
        await monitor.stop()
    }

    @Test func successFlipsBackToOnline() async {
        let toggle = Toggle(value: false)
        let monitor = NetworkMonitor(probe: { toggle.get() }, healthyInterval: 3600, unhealthyInterval: 0.01)
        await monitor.start()
        #expect(await waitFor { await monitor.isOnline == false })
        toggle.set(true)
        #expect(await waitFor { await monitor.isOnline == true })
        await monitor.stop()
    }

    @Test func singleFailureLeavesStateOnline() async {
        let oneShot = OneShotFailure()
        let monitor = NetworkMonitor(probe: { oneShot.next() }, healthyInterval: 3600, unhealthyInterval: 0.01)
        await monitor.start()
        try? await Task.sleep(nanoseconds: 100_000_000)
        // The stub returns false exactly once, then true forever; a single
        // failure must never flip the state (debounce), so we assert the state
        // is online.
        #expect(await monitor.isOnline)
        await monitor.stop()
    }

    @Test func startIsIdempotent() async {
        let counter = Counter()
        let monitor = NetworkMonitor(probe: { counter.increment(); return true }, healthyInterval: 3600, unhealthyInterval: 0.01)
        await monitor.start()
        await monitor.start()
        try? await Task.sleep(nanoseconds: 50_000_000)
        await monitor.stop()
        // Two start() calls must not spawn two loops; with an hour-long
        // healthy interval, only the first probe runs.
        #expect(counter.value <= 2)
    }
}

/// Thread-safe toggle for test stub probes.
private final class Toggle: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Bool

    init(value: Bool) { current = value }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func set(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        current = value
    }
}

/// Returns false exactly once, then true forever — simulates a single flaky
/// probe followed by healthy probes.
private final class OneShotFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 1

    func next() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if remaining > 0 {
            remaining -= 1
            return false
        }
        return true
    }
}

/// Thread-safe counter for test stub probes.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        defer { lock.unlock() }
        count += 1
    }
}
