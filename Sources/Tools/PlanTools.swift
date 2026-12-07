//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// PlanTools.swift
//

import Foundation
import Stores

/// Exposes the `update_plan` tool: the model reports its current working
/// plan — entries with a content and a pending/in_progress/completed status
/// — and the tool stores it for the session, notifies the client with a
/// `session/update` plan, and keeps it for compaction. The stored plan is
/// re-inserted into the compacted history, so the model can keep working
/// from it even after the turns it was written in are gone.
public struct PlanTools: ToolProvider {
    /// The maximum number of entries accepted, so a runaway loop of plan
    /// updates can't bloat the session file or the re-injected history.
    static let maxEntries = 50

    private let store: SessionStore

    public init(store: SessionStore) {
        self.store = store
    }

    // MARK: - Tool Definitions for OpenAI / AI Server Schema

    public static let definitions: [ToolDefinition] = [
        ToolDefinition(
            function: FunctionDefinition(
                name: "update_plan",
                description: "Reports your current working plan: the full list of tasks for the current request, each with a status. Call it when you start a multi-step task, and again whenever a task's status changes. The new plan replaces the previous one.",
                parameters: [
                    "type": AnySendable("object"),
                    "properties": AnySendable([
                        "entries": AnySendable([
                            "type": AnySendable("array"),
                            "description": AnySendable("The full plan, in execution order"),
                            "items": AnySendable([
                                "type": AnySendable("object"),
                                "properties": AnySendable([
                                    "content": AnySendable([
                                        "type": AnySendable("string"),
                                        "description": AnySendable("What the task is, in one line")
                                    ]),
                                    "status": AnySendable([
                                        "type": AnySendable("string"),
                                        "enum": AnySendable(["pending", "in_progress", "completed"])
                                    ])
                                ]),
                                "required": AnySendable([AnySendable("content"), AnySendable("status")])
                            ])
                        ])
                    ]),
                    "required": AnySendable([AnySendable("entries")])
                ]
            )
        )
    ]

    // MARK: - ToolProvider Conformance

    public func definitions() async -> [ToolDefinition] { Self.definitions }

    public func execute(
        name: String,
        argsJSON: String,
        cwd: String,
        sessionId: String,
        sendJSON: @escaping @Sendable ([String: Any]) -> Void
    ) async -> ToolResult {
        guard
            let data = argsJSON.data(using: .utf8),
            let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let rawEntries = args["entries"] as? [Any]
        else {
            return ToolResult(
                "Error: Invalid parameters for \(name); expected {\"entries\": [{\"content\": ..., \"status\": ...}, ...]}"
            )
        }

        var entries: [PlanEntry] = []
        for raw in rawEntries {
            guard
                let object = raw as? [String: Any],
                let content = object["content"] as? String,
                !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                let status = object["status"] as? String,
                [PlanEntry.pending, PlanEntry.inProgress, PlanEntry.completed].contains(status)
            else {
                return ToolResult(
                    "Error: Each plan entry needs a non-empty 'content' and a 'status' of pending, in_progress, or completed."
                )
            }
            entries.append(PlanEntry(content: content, status: status))
        }

        guard !entries.isEmpty else {
            return ToolResult("Error: The plan needs at least one entry.")
        }
        guard entries.count <= Self.maxEntries else {
            return ToolResult("Error: A plan may have at most \(Self.maxEntries) entries.")
        }

        await store.setPlan(entries, for: sessionId)

        sendJSON([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionId,
                "update": [
                    "sessionUpdate": "plan",
                    "entries": entries.map { entry in
                        ["content": entry.content, "status": entry.status] as [String: Any]
                    },
                ],
            ],
        ])

        return ToolResult("Plan updated: \(entries.count) entries.")
    }
}