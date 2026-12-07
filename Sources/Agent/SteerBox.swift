//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// SteerBox.swift
//

import Foundation

/// Mailbox for mid-turn steering (`_session/steering`): messages the client
/// injects while a turn is running, drained by `Agent.run` at safe points.
public final class SteerBox: @unchecked Sendable {
    public init() {}

    private let lock = NSLock()
    private var pending: [String] = []
    private var closed = false

    /// Queues a message for the running turn. Returns `false` once the box is
    /// closed (the turn ended): the message was NOT consumed and the caller
    /// must answer `promptRequired`.
    public func steer(_ message: String) -> Bool {
        lock.withLock {
            guard !closed else { return false }
            pending.append(message)
            return true
        }
    }

    /// Closes the box: no further messages are accepted.
    public func close() {
        lock.withLock { closed = true }
    }

    /// Takes every queued message (joined with blank lines) in arrival order,
    /// or `nil` when none are queued. Works after `close()` — that is how a
    /// message that raced with turn end is still recovered.
    public func drain() -> String? {
        lock.withLock {
            guard !pending.isEmpty else { return nil }
            let joined = pending.joined(separator: "\n\n")
            pending.removeAll()
            return joined
        }
    }
}