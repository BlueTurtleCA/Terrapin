//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// SteerBoxTests.swift
//

import Foundation
import Testing

@testable import Agent

/// A lock-guarded counter plus a completion flag, safe to share across the
/// concurrent test's tasks (Swift 6 region isolation rejects captured vars).
private final class RaceTally: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var writerDone = false

    func add(_ n: Int) { lock.withLock { count += n } }
    func markWriterDone() { lock.withLock { writerDone = true } }
    var total: Int { lock.withLock { count } }
    var done: Bool { lock.withLock { writerDone } }
}

@Suite("SteerBox")
struct SteerBoxTests {
    @Test("steer queues messages and drain takes them once, joined with blank lines")
    func steerAndDrain() async {
        let box = SteerBox()
        #expect(box.steer("first") == true)
        #expect(box.steer("second") == true)
        #expect(box.drain() == "first\n\nsecond")
        #expect(box.drain() == nil)
    }

    @Test("after close, steer returns false")
    func closedBoxRejects() async {
        let box = SteerBox()
        box.close()
        #expect(box.steer("too late") == false)
        #expect(box.drain() == nil)
    }

    @Test("drain after close still recovers messages queued before the close")
    func drainAfterCloseRecovers() async {
        let box = SteerBox()
        #expect(box.steer("raced with turn end") == true)
        box.close()
        #expect(box.drain() == "raced with turn end")
    }

    @Test("concurrent steer and drain neither crash nor lose messages")
    func concurrentSmoke() async {
        let box = SteerBox()
        let writerCount = 4
        let perWriter = 100

        await withTaskGroup(of: Void.self) { group in
            for writer in 0..<writerCount {
                group.addTask {
                    for i in 0..<perWriter {
                        _ = box.steer("writer \(writer) message \(i)")
                    }
                }
            }
        }
        #expect(box.drain()?.components(separatedBy: "\n\n").count == writerCount * perWriter)

        // Steer and drain concurrently: every message is either drained while
        // the box is open or recovered by the final drain — nothing is lost.
        let openBox = SteerBox()
        let total = 500
        let tally = RaceTally()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for i in 0..<total {
                    _ = openBox.steer("message \(i)")
                }
                tally.markWriterDone()
            }
            group.addTask {
                while true {
                    if let drained = openBox.drain() {
                        tally.add(drained.components(separatedBy: "\n\n").count)
                    } else if tally.done {
                        break
                    } else {
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                }
            }
        }
        openBox.close()
        let remaining = openBox.drain()?.components(separatedBy: "\n\n").count ?? 0
        #expect(tally.total + remaining == total)
    }
}