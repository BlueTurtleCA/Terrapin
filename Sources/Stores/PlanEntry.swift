//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// PlanEntry.swift
//

import Foundation

/// One entry of the agent's working plan, in the ACP plan format clients
/// render (`session/update` with `sessionUpdate: "plan"`). The agent
/// maintains the current plan through the `update_plan` tool; the plan is
/// persisted with the session and re-injected into the history on
/// compaction, so the model can keep working from it even after older turns
/// have been dropped.
public struct PlanEntry: Codable, Sendable, Equatable {
    /// The statuses the ACP plan format defines.
    public static let pending = "pending"
    public static let inProgress = "in_progress"
    public static let completed = "completed"

    /// What the task is, in one line.
    public let content: String
    /// One of `pending`, `in_progress`, or `completed`.
    public let status: String

    public init(content: String, status: String) {
        self.content = content
        self.status = status
    }
}