//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// AgentPlanTests.swift
//

import Foundation
import Helpers
import Stores
import Testing
import Tools

@testable import Agent
@testable import Helpers

/// A history of `count` 350-char messages (100 estimated tokens each).
private func bigHistory(count: Int) -> [ChatMessage] {
    (0..<count).map { i in
        ChatMessage(
            role: i.isMultiple(of: 2) ? "user" : "assistant",
            content: String(repeating: "x", count: 350)
        )
    }
}

private let planEntriesArgs = """
    {"entries": [
        {"content": "Write the tests", "status": "in_progress"},
        {"content": "Run the suite", "status": "pending"}
    ]}
    """

// MARK: - update_plan

@Suite("Agent update_plan")
struct AgentPlanTests {
    @Test("update_plan stores the plan, notifies the client, and answers the tool call")
    func updatePlanStoresPlanAndNotifiesClient() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [
                .response(
                    LLMResponse(
                        content: nil,
                        toolCalls: [
                            ToolCall(
                                id: "call_plan",
                                function: FunctionCall(
                                    name: "update_plan",
                                    arguments: planEntriesArgs
                                )
                            )
                        ]
                    )
                ),
                .response(LLMResponse(content: "done")),
            ]),
            planTools: true
        )
        let recorder = Recorder()
        await harness.run(
            prompt: "start",
            client: .snail,
            tools: PlanTools.definitions,
            recorder: recorder
        )

        // The real plan reached the client and the store.
        let plans = recorder.updates("plan")
        #expect(plans.count == 1)
        let entries = plans[0]["entries"] as? [[String: Any]]
        #expect(entries?.count == 2)
        #expect(entries?[0]["content"] as? String == "Write the tests")
        #expect(entries?[0]["status"] as? String == "in_progress")
        #expect(await harness.store.currentPlan(for: harness.sessionId) == [
            PlanEntry(content: "Write the tests", status: PlanEntry.inProgress),
            PlanEntry(content: "Run the suite", status: PlanEntry.pending),
        ])

        // No Xcode placeholder for a non-Xcode client.
        #expect(recorder.updates("plan").allSatisfy { update in
            let items = update["entries"] as? [[String: Any]] ?? []
            return !items.contains { $0["content"] as? String == "Enable artifacts" }
        })

        // The second call saw the tool result confirming the update.
        #expect(harness.llm.callCount == 2)
        let secondCall = harness.llm.calls[1].messages
        #expect(
            secondCall.contains {
                $0.role == "tool" && $0.content == "Plan updated: 2 entries."
            }
        )
    }

    @Test("Xcode clients keep the placeholder plan and never see update_plan")
    func xcodeClientsKeepThePlaceholderPlan() async {
        let toolA = testToolDefinition("tool_a")
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [
                .response(
                    LLMResponse(
                        content: nil,
                        toolCalls: [
                            ToolCall(
                                id: "call_a",
                                function: FunctionCall(name: "tool_a", arguments: "{}")
                            )
                        ]
                    )
                ),
                .response(LLMResponse(content: "done")),
            ]),
            tools: [toolA],
            planTools: true
        )
        let recorder = Recorder()
        // The harness run defaults to the Xcode client.
        await harness.run(
            prompt: "go",
            tools: [toolA] + PlanTools.definitions,
            recorder: recorder
        )

        // update_plan is not advertised to Xcode.
        #expect(
            harness.llm.calls[0].tools.allSatisfy { $0.function.name != "update_plan" }
        )

        // The placeholder plan updates still fire around the tool call.
        let placeholders = recorder.updates("plan").flatMap { update in
            (update["entries"] as? [[String: Any]] ?? []).compactMap {
                $0["content"] as? String
            }
        }
        #expect(placeholders.contains("Enable artifacts"))

        // Nothing was stored as a real plan.
        #expect(await harness.store.currentPlan(for: harness.sessionId) == nil)
    }

    @Test("compaction re-injects the stored plan for the model")
    func compactionReinjectsTheStoredPlan() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))]),
            contextWindow: 1000
        )
        await harness.store.setPlan(
            [PlanEntry(content: "Fix the bug", status: PlanEntry.inProgress)],
            for: harness.sessionId
        )
        // 10 × 100 tokens + the new prompt exceeds the 900-token limit.
        await harness.store.saveHistory(bigHistory(count: 10), for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "continue", supportsCompaction: true, recorder: recorder)

        let firstCall = harness.llm.calls[0].messages
        let planMessages = firstCall.filter {
            $0.content?.hasPrefix(ContextManager.planMessageHeader) == true
        }
        #expect(planMessages.count == 1)
        #expect(planMessages[0].content?.contains("Fix the bug") == true)
        #expect(planMessages[0].content?.contains("- [in_progress]") == true)
    }
}