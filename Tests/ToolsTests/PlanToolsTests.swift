//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// PlanToolsTests.swift
//

import Foundation
import Logger
import Stores
import Testing

@testable import Tools

/// A logger that swallows all messages.
private struct NoOpLogger: Loggable {
    func debug(_ message: String) {}
}

/// A per-test session store backed by a temporary directory.
private func makeStore() -> (SessionStore, URL) {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("terrapin-plantools-tests-\(UUID().uuidString)")
    return (
        SessionStore(logger: NoOpLogger(), sessionsDirectory: url.appendingPathComponent("sessions")),
        url
    )
}

/// The `session/update` payloads a run of execute() emitted, in order.
private final class JSONRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _objects: [[String: Any]] = []

    var objects: [[String: Any]] { lock.withLock { _objects } }

    func record(_ object: [String: Any]) { lock.withLock { _objects.append(object) } }

    /// The `update` payloads whose `sessionUpdate` field is `type`.
    func updates(_ type: String) -> [[String: Any]] {
        objects.compactMap { object in
            guard object["method"] as? String == "session/update",
                  let params = object["params"] as? [String: Any],
                  let update = params["update"] as? [String: Any],
                  update["sessionUpdate"] as? String == type
            else { return nil }
            return update
        }
    }
}

@Suite("PlanTools")
struct PlanToolsTests {
    private let validArgs = """
        {"entries": [
            {"content": "Write the tests", "status": "completed"},
            {"content": "Fix the bug", "status": "in_progress"},
            {"content": "Run the suite", "status": "pending"}
        ]}
        """

    @Test("a valid update stores the plan and notifies the client")
    func validUpdateStoresAndNotifies() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)
        let recorder = JSONRecorder()

        let result = await tools.execute(
            name: "update_plan",
            argsJSON: validArgs,
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { recorder.record($0) }
        )

        #expect(result.text == "Plan updated: 3 entries.")
        #expect(await store.currentPlan(for: "s1") == [
            PlanEntry(content: "Write the tests", status: "completed"),
            PlanEntry(content: "Fix the bug", status: "in_progress"),
            PlanEntry(content: "Run the suite", status: "pending"),
        ])

        let plans = recorder.updates("plan")
        #expect(plans.count == 1)
        let entries = plans[0]["entries"] as? [[String: Any]]
        #expect(entries?.count == 3)
        #expect(entries?[1]["content"] as? String == "Fix the bug")
        #expect(entries?[1]["status"] as? String == "in_progress")
    }

    @Test("a new update replaces the stored plan")
    func newUpdateReplacesThePlan() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        _ = await tools.execute(
            name: "update_plan",
            argsJSON: validArgs,
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )
        _ = await tools.execute(
            name: "update_plan",
            argsJSON: #"{"entries": [{"content": "Only task", "status": "pending"}]}"#,
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )

        #expect(await store.currentPlan(for: "s1") == [
            PlanEntry(content: "Only task", status: "pending")
        ])
    }

    @Test("the plan is persisted with the session")
    func planIsPersisted() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        _ = await tools.execute(
            name: "update_plan",
            argsJSON: validArgs,
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )

        // A fresh store over the same directory restores the plan via
        // session/load, the way a restarted process would.
        let reloaded = SessionStore(
            logger: NoOpLogger(),
            sessionsDirectory: temp.appendingPathComponent("sessions")
        )
        #expect(await reloaded.loadSession(for: "s1"))
        #expect(await reloaded.currentPlan(for: "s1")?.count == 3)
    }

    @Test("invalid JSON is rejected without storing anything")
    func invalidJSONIsRejected() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        let result = await tools.execute(
            name: "update_plan",
            argsJSON: "not json",
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )

        #expect(result.text.hasPrefix("Error:"))
        #expect(await store.currentPlan(for: "s1") == nil)
    }

    @Test("an invalid status is rejected")
    func invalidStatusIsRejected() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        let result = await tools.execute(
            name: "update_plan",
            argsJSON: #"{"entries": [{"content": "Task", "status": "doing"}]}"#,
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )

        #expect(result.text.hasPrefix("Error:"))
        #expect(await store.currentPlan(for: "s1") == nil)
    }

    @Test("empty content is rejected")
    func emptyContentIsRejected() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        let result = await tools.execute(
            name: "update_plan",
            argsJSON: #"{"entries": [{"content": "  ", "status": "pending"}]}"#,
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )

        #expect(result.text.hasPrefix("Error:"))
    }

    @Test("an empty plan is rejected")
    func emptyPlanIsRejected() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        let result = await tools.execute(
            name: "update_plan",
            argsJSON: #"{"entries": []}"#,
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )

        #expect(result.text.hasPrefix("Error:"))
    }

    @Test("an oversized plan is rejected")
    func oversizedPlanIsRejected() async throws {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        let entries = (0..<(PlanTools.maxEntries + 1)).map { index in
            "{\"content\": \"Task \(index)\", \"status\": \"pending\"}"
        }
        .joined(separator: ",")
        let result = await tools.execute(
            name: "update_plan",
            argsJSON: "{\"entries\": [\(entries)]}",
            cwd: "/tmp",
            sessionId: "s1",
            sendJSON: { _ in }
        )

        #expect(result.text.hasPrefix("Error:"))
        #expect(await store.currentPlan(for: "s1") == nil)
    }

    @Test("the tool definition advertises the entries schema")
    func definitionAdvertisesSchema() async {
        let (store, temp) = makeStore()
        defer { try? FileManager.default.removeItem(at: temp) }
        let tools = PlanTools(store: store)

        let definitions = await tools.definitions()
        #expect(definitions.map { $0.function.name } == ["update_plan"])
        let properties = definitions[0].function.parameters["properties"]
        #expect(properties != nil)
    }
}