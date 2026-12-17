//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ContextManagerTests.swift
//

import Foundation
import Testing
import Stores

@testable import Helpers

// MARK: - Shared helpers

/// Builds a message whose content is exactly `chars` characters long.
/// At the 3.5 chars/token rate: 350 chars = 100 tokens, 700 = 200,
/// 1050 = 300, 1750 = 500, 2450 = 700, 3500 = 1000.
private func message(_ role: String, chars: Int) -> ChatMessage {
    ChatMessage(role: role, content: String(repeating: "x", count: chars))
}

/// Builds a tool-result message whose content is exactly `chars` characters
/// long, with the call identity fields an evicted result must preserve.
private func toolMessage(
    _ chars: Int,
    name: String = "read_file",
    callId: String = "call_1"
) -> ChatMessage {
    ChatMessage(
        role: "tool",
        content: String(repeating: "x", count: chars),
        toolCallId: callId,
        name: name
    )
}

/// Compares two message lists field by field (ChatMessage is not Equatable).
private func expectSameMessages(
    _ lhs: [ChatMessage],
    _ rhs: [ChatMessage]
) {
    #expect(lhs.count == rhs.count)
    for (index, (a, b)) in zip(lhs, rhs).enumerated() {
        #expect(a.role == b.role, "role mismatch at index \(index)")
        #expect(a.content == b.content, "content mismatch at index \(index)")
        #expect(a.reasoning == b.reasoning, "reasoning mismatch at index \(index)")
        #expect(a.toolCallId == b.toolCallId, "toolCallId mismatch at index \(index)")
        #expect(a.name == b.name, "name mismatch at index \(index)")
        #expect(
            a.toolCalls?.count == b.toolCalls?.count,
            "toolCalls count mismatch at index \(index)"
        )
    }
}

// MARK: - estimateTokenCount

@Suite("estimateTokenCount")
struct EstimateTokenCountTests {
    @Test func emptyHistoryIsZero() {
        #expect(ContextManager.estimateTokenCount([]) == 0)
    }

    @Test func contentIsCountedAtThreePointFiveCharsPerToken() {
        let msg = ChatMessage(role: "user", content: String(repeating: "a", count: 35))
        #expect(ContextManager.estimateTokenCount([msg]) == 10)
    }

    @Test func reasoningIsCounted() {
        let msg = ChatMessage(
            role: "assistant",
            content: String(repeating: "a", count: 35),
            reasoning: String(repeating: "b", count: 35)
        )
        #expect(ContextManager.estimateTokenCount([msg]) == 20)
    }

    @Test func toolCallNamesAndArgumentsAreCounted() {
        let call = ToolCall(
            id: "call_1",
            function: FunctionCall(
                name: String(repeating: "n", count: 10),
                arguments: String(repeating: "a", count: 25)
            )
        )
        let msg = ChatMessage(role: "assistant", toolCalls: [call])
        #expect(ContextManager.estimateTokenCount([msg]) == 10)
    }

    @Test func nilFieldsContributeNothing() {
        let msg = ChatMessage(role: "user")
        #expect(ContextManager.estimateTokenCount([msg]) == 0)
    }

    @Test func multipleMessagesAreSummed() {
        let a = ChatMessage(role: "user", content: String(repeating: "a", count: 35))
        let b = ChatMessage(role: "assistant", content: String(repeating: "b", count: 70))
        #expect(ContextManager.estimateTokenCount([a, b]) == 30)
    }

    @Test func attachedImagesAreCountedAtTheFixedEstimate() {
        let textOnly = ChatMessage(role: "tool", content: "ok")
        let withOneImage = ChatMessage(
            role: "tool",
            content: "ok",
            images: [ImageAttachment(mimeType: "image/png", base64: "QQ==")]
        )
        let withTwoImages = ChatMessage(
            role: "tool",
            content: "ok",
            images: [
                ImageAttachment(mimeType: "image/png", base64: "QQ=="),
                ImageAttachment(mimeType: "image/jpeg", base64: "QQ=="),
            ]
        )
        #expect(
            ContextManager.estimateTokenCount([withOneImage])
                - ContextManager.estimateTokenCount([textOnly]) == ContextManager.imageTokenEstimate
        )
        #expect(
            ContextManager.estimateTokenCount([withTwoImages])
                - ContextManager.estimateTokenCount([textOnly]) == 2 * ContextManager.imageTokenEstimate
        )
    }
}

// MARK: - compactHistory

@Suite("compactHistory")
struct CompactHistoryTests {
    @Test func emptyHistoryStaysEmpty() {
        #expect(ContextManager.compactHistory([], maxTokens: 1000).messages.isEmpty)
    }

    @Test func withinBudgetReturnsHistoryUnchanged() {
        let history = [
            message("system", chars: 350),
            message("user", chars: 350),
            message("assistant", chars: 350),
            message("user", chars: 350),
            message("assistant", chars: 350),
        ]
        // 500 tokens total, under the 900-token limit (1000 × 0.90)
        let result = ContextManager.compactHistory(history, maxTokens: 1000)
        #expect(!result.compacted)
        #expect(result.messagesRemoved == 0)
        #expect(result.tokensBefore == result.tokensAfter)
        expectSameMessages(result.messages, history)
    }

    @Test func fourOrFewerMessagesAreNeverCompacted() {
        let history = (0..<4).map { _ in message("user", chars: 3500) }
        // 4000 tokens, far over the limit, but the count guard (<= 4) wins
        let result = ContextManager.compactHistory(history, maxTokens: 1000)
        #expect(!result.compacted)
        expectSameMessages(result.messages, history)
    }

    @Test func forceCompactsBelowThreshold() {
        let history = (0..<8).map { i in
            message(i.isMultiple(of: 2) ? "user" : "assistant", chars: 350) // 100 tokens each
        }
        // 800 tokens, under the 900 limit, but force bypasses the threshold
        let result = ContextManager.compactHistory(history, maxTokens: 1000, force: true)

        #expect(result.compacted)
        #expect(result.tokensBefore == 800)
        // keepBudget is 500 tokens, so the five most recent messages fit
        #expect(result.messagesKept == 5)
        // The first user message survives in the head block, so only the
        // two middle messages between it and the window are dropped.
        #expect(result.messagesRemoved == 2)
    }

    @Test func forceStillRequiresMoreThanFourMessages() {
        let history = (0..<4).map { _ in message("user", chars: 3500) }
        let result = ContextManager.compactHistory(history, maxTokens: 1000, force: true)
        #expect(!result.compacted)
        expectSameMessages(result.messages, history)
    }

    @Test func knownTokensBelowThresholdSkipsCompaction() {
        let history = (0..<10).map { i in
            message(i.isMultiple(of: 2) ? "user" : "assistant", chars: 350) // 100 each = 1000
        }
        // 1000 estimated tokens is over the 900 limit, but the server-measured
        // count of 500 is not, so nothing is compacted.
        let result = ContextManager.compactHistory(history, maxTokens: 1000, knownTokens: 500)
        #expect(!result.compacted)
        #expect(result.tokensBefore == 500)
        #expect(result.tokensAfter == 500)
        expectSameMessages(result.messages, history)
    }

    @Test func knownTokensAboveThresholdTriggersCompaction() {
        let history = (0..<8).map { i in
            message(i.isMultiple(of: 2) ? "user" : "assistant", chars: 350) // 100 each = 800
        }
        // 800 estimated tokens is under the 900 limit, but the server-measured
        // count of 950 is over it, so compaction fires.
        let result = ContextManager.compactHistory(history, maxTokens: 1000, knownTokens: 950)
        #expect(result.compacted)
        #expect(result.tokensBefore == 950)
    }

    @Test func compactionKeepsSystemMessageFirstUserMessageAndNoticePair() {
        let history = [
            message("system", chars: 350),     // 100 tokens
            message("user", chars: 1750),      // 500 — the original request
            message("assistant", chars: 1750), // 500
            message("user", chars: 1750),      // 500
            message("assistant", chars: 1750), // 500
            message("user", chars: 1750),      // 500
        ]
        // 2600 tokens > 900 limit, 6 messages > 4
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        #expect(result.messages.count == 5)
        #expect(result.messages[0].role == "system")
        #expect(result.messages[0].content == history[0].content)
        // The first user message survives before the notice pair, so the
        // original request stays visible to the model.
        #expect(result.messages[1].role == "user")
        #expect(result.messages[1].content == history[1].content)
        #expect(result.messages[2].role == "user")
        #expect(result.messages[2].content == ContextManager.compactionNotice)
        #expect(result.messages[3].role == "assistant")
        #expect(
            result.messages[3].content == ContextManager.compactionAcknowledgement
        )
        // keepBudget is 500 tokens, so only the final 500-token message fits
        #expect(result.messages[4].role == "user")
        #expect(result.messages[4].content == history[5].content)
        // Stats: the 3 middle messages were dropped; the system message, the
        // first user message, and the final message survived.
        #expect(result.messagesRemoved == 3)
        #expect(result.messagesKept == 1)
        #expect(result.tokensBefore == 2600)
        #expect(result.tokensAfter < result.tokensBefore)
    }

    @Test func compactionWithoutSystemMessageKeepsFirstUserThenNotice() {
        let history = (0..<5).map { i in
            message(i.isMultiple(of: 2) ? "user" : "assistant", chars: 1750)
        }
        // 2500 tokens > 900 limit
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        #expect(result.messages.count == 4)
        #expect(result.messages[0].content == history[0].content)
        #expect(result.messages[1].content == ContextManager.compactionNotice)
        #expect(result.messages[2].content == ContextManager.compactionAcknowledgement)
        #expect(result.messages[3].content == history[4].content)
        #expect(result.messagesRemoved == 3)
        #expect(result.messagesKept == 1)
    }

    @Test func secondCompactionInsertsNoticeAfterThePreviousOne() {
        // A history that was already compacted once: the head block keeps the
        // original request and the prior notice pair, and the new notice is
        // inserted after them.
        let history = [
            message("system", chars: 350),   // 100 tokens
            message("user", chars: 350),     // 100 — the original request
            ChatMessage(role: "user", content: ContextManager.compactionNotice),
            ChatMessage(role: "assistant", content: ContextManager.compactionAcknowledgement),
            message("assistant", chars: 1750), // 500
            message("user", chars: 1750),      // 500
            message("assistant", chars: 1750), // 500
        ]
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        // system + original request + prior notice pair + new notice pair
        // + the recent window.
        #expect(result.messages.count == 7)
        #expect(result.messages[1].content == history[1].content)
        #expect(result.messages[2].content == ContextManager.compactionNotice)
        #expect(result.messages[3].content == ContextManager.compactionAcknowledgement)
        #expect(result.messages[4].content == ContextManager.compactionNotice)
        #expect(result.messages[5].content == ContextManager.compactionAcknowledgement)
        #expect(result.messages[6].content == history[6].content)
    }

    @Test func firstUserMessageIsNotDuplicatedWhenItIsInsideTheKeepWindow() {
        let history = (0..<5).map { i in
            message(i.isMultiple(of: 2) ? "user" : "assistant", chars: 350) // 100 each
        }
        // 500 tokens fit the 500-token keep budget exactly, so the window
        // covers the whole history; the head block must not duplicate it.
        let result = ContextManager.compactHistory(history, maxTokens: 1000, force: true)

        #expect(result.compacted)
        #expect(result.messages.count == 7)
        #expect(result.messages[0].content == history[0].content)
        #expect(result.messages[1].content == ContextManager.compactionNotice)
        #expect(result.messages[2].content == ContextManager.compactionAcknowledgement)
        #expect(result.messages[3].content == history[1].content)
        #expect(result.messagesRemoved == 0)
        #expect(result.messagesKept == 4)
    }

    @Test func multipleRecentMessagesAreKeptWhileBudgetAllows() {
        let history = [
            message("system", chars: 700),     // 200 tokens
            message("user", chars: 700),       // 200
            message("assistant", chars: 700),  // 200
            message("user", chars: 700),       // 200
            message("assistant", chars: 700),  // 200
            message("user", chars: 700),       // 200
        ]
        // 1200 tokens > 900 limit; keepBudget is 500
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        // head block (system + first user) + notice pair + two window messages
        #expect(result.messages.count == 6)
        #expect(result.messages[1].content == history[1].content)
        #expect(result.messages[4].content == history[4].content)
        #expect(result.messages[5].content == history[5].content)
        #expect(result.messagesRemoved == 2)
        #expect(result.messagesKept == 2)
    }

    @Test func oversizedMostRecentMessageIsAlwaysKept() {
        let history = [
            message("system", chars: 350),      // 100 tokens
            message("user", chars: 1750),       // 500
            message("assistant", chars: 1750),  // 500
            message("user", chars: 1750),       // 500
            message("assistant", chars: 3500),  // 1000 — alone exceeds the 500 keepBudget
        ]
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        #expect(result.messages.count == 5)
        #expect(result.messages[4].role == "assistant")
        #expect(result.messages[4].content?.count == 3500)
        #expect(result.messagesRemoved == 2)
        #expect(result.messagesKept == 1)
    }

    @Test func orphanedLeadingToolMessageIsStripped() {
        let history = [
            message("system", chars: 700),      // 200 tokens
            message("user", chars: 700),        // 200
            message("assistant", chars: 700),   // 200
            toolMessage(700),                   // 200
            toolMessage(700, callId: "call_2"), // 200
            message("assistant", chars: 700),   // 200
        ]
        // keepBudget 500 keeps [tool, assistant]; the leading tool is stripped
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        // The pass-1 eviction replaced the first old tool result with a
        // marker; the structural pass then dropped it along with the window's
        // orphaned tool messages.
        #expect(result.toolResultsEvicted == 1)
        #expect(result.messages.count == 5)
        #expect(result.messages[0].role == "system")
        #expect(result.messages[1].content == history[1].content)
        #expect(result.messages[4].role == "assistant")
        #expect(result.messages[4].content == history[5].content)
        #expect(result.messagesRemoved == 3)
        #expect(result.messagesKept == 1)
    }

    @Test func multipleOrphanedToolMessagesAreStripped() {
        let history = [
            message("system", chars: 1050),     // 300 tokens
            message("user", chars: 1050),       // 300
            message("assistant", chars: 1050),  // 300
            toolMessage(350),                   // 100
            toolMessage(350, callId: "call_2"), // 100
            message("assistant", chars: 350),   // 100
        ]
        // keepBudget 500 keeps [tool, tool, assistant]; both tools are stripped
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        // The tool results sit inside the keep window, so pass 1 leaves them
        // alone; the structural pass strips both orphans.
        #expect(result.toolResultsEvicted == 0)
        #expect(result.messages.count == 5)
        #expect(result.messages[0].role == "system")
        #expect(result.messages[1].content == history[1].content)
        #expect(result.messages[4].role == "assistant")
        #expect(result.messages[4].content == history[5].content)
        #expect(result.messagesRemoved == 3)
        #expect(result.messagesKept == 1)
    }

    @Test func midHistorySystemMessageIsOnlyKeptViaTheWindow() {
        // The head block only preserves a *leading* system message. A system
        // message elsewhere survives only if it lands inside the keep window.
        let history = [
            message("user", chars: 700),        // 200 tokens
            message("assistant", chars: 700),   // 200
            message("user", chars: 700),        // 200
            message("system", chars: 700),      // 200
            message("assistant", chars: 700),   // 200
        ]
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        #expect(result.messages.count == 5)
        #expect(result.messages[0].content == history[0].content)
        #expect(result.messages[3].role == "system")
        // The first user message and the two window messages survived.
        #expect(result.messagesRemoved == 2)
        #expect(result.messagesKept == 2)
    }
}

// MARK: - Tool-result eviction

@Suite("Tool-result eviction")
struct ToolResultEvictionTests {
    @Test func evictionAloneAvoidsStructuralCompaction() {
        let history = [
            message("system", chars: 700),        // 200 tokens
            toolMessage(2450),                    // 700
            toolMessage(2450, callId: "call_2"),  // 700
            message("assistant", chars: 700),     // 200
            message("user", chars: 700),          // 200
        ]
        // 2000 estimated tokens > the 900-token limit; evicting the two old
        // tool results brings it under, so no message is dropped.
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        #expect(result.evictionOnly)
        #expect(result.messagesRemoved == 0)
        #expect(result.messagesKept == 5)
        #expect(result.toolResultsEvicted == 2)
        #expect(result.messages.count == 5)
        // The call identity survives; only the stale output is replaced.
        #expect(result.messages[1].content == ContextManager.evictionMarker(for: "read_file"))
        #expect(result.messages[1].toolCallId == "call_1")
        #expect(result.messages[1].name == "read_file")
        #expect(result.messages[2].content == ContextManager.evictionMarker(for: "read_file"))
        #expect(result.messages[2].toolCallId == "call_2")
        #expect(result.messages[3].content == history[3].content)
        #expect(result.messages[4].content == history[4].content)
        #expect(result.tokensAfter < result.tokensBefore)
    }

    @Test func toolResultsInsideKeepWindowAreNotEvicted() {
        let history = [
            message("system", chars: 700),        // 200 tokens
            toolMessage(2450),                    // 700
            message("assistant", chars: 700),     // 200
            toolMessage(700, callId: "call_2"),   // 200 — inside the keep window
            message("user", chars: 700),          // 200
        ]
        // 1500 estimated tokens > the 900 limit; evicting the one old tool
        // result is enough, and the window's tool result is left intact.
        let result = ContextManager.compactHistory(history, maxTokens: 1000)

        #expect(result.compacted)
        #expect(result.messagesRemoved == 0)
        #expect(result.toolResultsEvicted == 1)
        #expect(result.messages[1].content == ContextManager.evictionMarker(for: "read_file"))
        #expect(result.messages[3].content == history[3].content)
    }

    @Test func alreadyEvictedToolResultsAreNotCountedAgain() {
        let history = [
            message("system", chars: 700),        // 200 tokens
            toolMessage(2450),                    // 700
            toolMessage(2450, callId: "call_2"),  // 700
            message("assistant", chars: 700),     // 200
            message("user", chars: 700),          // 200
        ]
        let first = ContextManager.compactHistory(history, maxTokens: 1000)
        #expect(first.toolResultsEvicted == 2)

        // A second check that is over the threshold even though the markers
        // keep the estimate low: the markers must not be "evicted" again.
        let second = ContextManager.compactHistory(
            first.messages,
            maxTokens: 1000,
            knownTokens: 950
        )
        #expect(second.toolResultsEvicted == 0)
        #expect(second.compacted)
    }

    @Test func forcedCompactionPrefersEvictionWhenItSuffices() {
        let history = [
            message("system", chars: 700),        // 200 tokens
            toolMessage(2450),                    // 700
            message("assistant", chars: 700),     // 200
            message("user", chars: 700),          // 200
            message("assistant", chars: 700),     // 200
        ]
        // 1500 estimated tokens; even a forced compaction stops at the
        // eviction pass when it is enough to get back under the limit.
        let result = ContextManager.compactHistory(history, maxTokens: 1000, force: true)

        #expect(result.compacted)
        #expect(result.evictionOnly)
        #expect(result.toolResultsEvicted == 1)
        #expect(result.messagesRemoved == 0)
        #expect(result.messagesKept == 5)
    }
}

// MARK: - Plan re-injection

@Suite("Plan re-injection")
struct PlanReinjectionTests {
    private let plan = [
        PlanEntry(content: "Write the tests", status: PlanEntry.completed),
        PlanEntry(content: "Fix the bug", status: PlanEntry.inProgress),
        PlanEntry(content: "Run the suite", status: PlanEntry.pending),
    ]

    @Test func compactionInjectsTheCurrentPlanAfterTheNoticePair() {
        let history = [
            message("system", chars: 350),     // 100 tokens
            message("user", chars: 1750),      // 500 — the original request
            message("assistant", chars: 1750), // 500
            message("user", chars: 1750),      // 500
            message("assistant", chars: 1750), // 500
            message("user", chars: 1750),      // 500
        ]
        let result = ContextManager.compactHistory(
            history,
            maxTokens: 1000,
            planEntries: plan
        )

        #expect(result.compacted)
        // system + first user + notice pair + plan + the recent window
        #expect(result.messages.count == 6)
        #expect(result.messages[4].content?.hasPrefix(ContextManager.planMessageHeader) == true)
        #expect(result.messages[4].content?.contains("- [in_progress] Fix the bug") == true)
        #expect(result.messages[5].content == history[5].content)
    }

    @Test func staleRenderedPlanInTheWindowIsReplacedNotDuplicated() {
        // A history that already carries a rendered plan from an earlier
        // compaction, inside the new keep window: the current plan replaces
        // it instead of appearing twice.
        let history = [
            message("system", chars: 350),      // 100 tokens
            message("user", chars: 350),        // 100 — the original request
            ChatMessage(role: "user", content: ContextManager.compactionNotice),
            ChatMessage(role: "assistant", content: ContextManager.compactionAcknowledgement),
            message("assistant", chars: 1750),  // 500
            message("assistant", chars: 1750),  // 500
            ContextManager.renderedPlanMessage(
                [PlanEntry(content: "old task", status: PlanEntry.completed)]
            ),
            message("user", chars: 350),        // 100
        ]
        let newPlan = [PlanEntry(content: "new task", status: PlanEntry.inProgress)]
        let result = ContextManager.compactHistory(
            history,
            maxTokens: 1000,
            planEntries: newPlan
        )

        #expect(result.compacted)
        let planMessages = result.messages.filter {
            $0.content?.hasPrefix(ContextManager.planMessageHeader) == true
        }
        #expect(planMessages.count == 1)
        #expect(planMessages[0].content?.contains("new task") == true)
        #expect(result.messages.allSatisfy { $0.content?.contains("old task") != true })
    }

    @Test func evictionOnlyDoesNotInjectThePlan() {
        let history = [
            message("system", chars: 700),        // 200 tokens
            toolMessage(2450),                    // 700
            toolMessage(2450, callId: "call_2"),  // 700
            message("assistant", chars: 700),     // 200
            message("user", chars: 700),          // 200
        ]
        // Eviction alone is enough here, so no notice pair is inserted and
        // the plan is left where it is.
        let result = ContextManager.compactHistory(
            history,
            maxTokens: 1000,
            planEntries: plan
        )

        #expect(result.evictionOnly)
        #expect(result.toolResultsEvicted == 2)
        #expect(
            result.messages.allSatisfy {
                $0.content?.hasPrefix(ContextManager.planMessageHeader) != true
            }
        )
    }

    @Test func emptyPlanEntriesInjectNothing() {
        let history = [
            message("system", chars: 350),     // 100 tokens
            message("user", chars: 1750),      // 500
            message("assistant", chars: 1750), // 500
            message("user", chars: 1750),      // 500
            message("assistant", chars: 1750), // 500
            message("user", chars: 1750),      // 500
        ]
        let result = ContextManager.compactHistory(
            history,
            maxTokens: 1000,
            planEntries: []
        )

        #expect(result.compacted)
        #expect(
            result.messages.allSatisfy {
                $0.content?.hasPrefix(ContextManager.planMessageHeader) != true
            }
        )
    }
}

// MARK: - resolveContextWindow

@Suite("resolveContextWindow")
struct ResolveContextWindowTests {
    private let endpoint = "http://localhost:8080"

    private func modelsResponse(_ models: [[String: Any]]) -> Data {
        let object: [String: Any] = ["data": models]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    /// Stub fetcher: `apiV1` answers `/api/v1/models`, `v1` answers `/v1/models`;
    /// a `nil` payload makes that request fail.
    private func fetchStub(
        apiV1: Data?,
        v1: Data?
    ) -> @Sendable (URL) async throws -> Data {
        { url in
            if url.absoluteString.hasSuffix("/api/v1/models") {
                guard let apiV1 else { throw URLError(.cannotConnectToHost) }
                return apiV1
            }
            if url.absoluteString.hasSuffix("/v1/models") {
                guard let v1 else { throw URLError(.cannotConnectToHost) }
                return v1
            }
            throw URLError(.badURL)
        }
    }

    @Test func llamaCppNewFormatMetaNctx() async {
        let response = modelsResponse([
            ["id": "model", "state": "loaded", "meta": ["n_ctx": 32768]],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 32768)
    }

    @Test func llamaCppOldFormatMetaModelInfo() async {
        let response = modelsResponse([
            ["id": "model", "meta": ["model_info": ["context_length": 8192]]],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 8192)
    }

    @Test func metaContextLength() async {
        let response = modelsResponse([
            ["id": "model", "meta": ["context_length": 4096]],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 4096)
    }

    @Test func topLevelMaxContextLength() async {
        let response = modelsResponse([
            ["id": "model", "max_context_length": 100000],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 100000)
    }

    @Test func contextLengthBeatsMaxContextLength() async {
        let response = modelsResponse([
            [
                "id": "model",
                "context_length": 145000,
                "max_context_length": 1048576,
                "native_context_length": 1048576,
            ],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 145000)
    }

    @Test func topLevelModelInfo() async {
        let response = modelsResponse([
            ["id": "model", "model_info": ["context_length": 20000]],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 20000)
    }

    @Test func loadedInstancesConfig() async {
        let response = modelsResponse([
            ["id": "model", "loaded_instances": [["config": ["context_length": 12288]]]],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 12288)
    }

    @Test func topLevelContextLength() async {
        let response = modelsResponse([
            ["id": "model", "context_length": 5000],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 5000)
    }

    @Test func prefersLoadedModelOverFirst() async {
        let response = modelsResponse([
            ["id": "first", "context_length": 1000],
            ["id": "second", "state": "loaded", "context_length": 2000],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 2000)
    }

    @Test func fallsBackToSecondURLWhenFirstFails() async {
        let response = modelsResponse([
            ["id": "model", "context_length": 7777],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: nil, v1: response)
        )
        #expect(result == 7777)
    }

    @Test func fallsBackToDefaultWhenBothURLsFail() async {
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: nil, v1: nil)
        )
        #expect(result == 16384)
    }

    @Test func fallsBackToDefaultOnMalformedJSON() async {
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: Data("not json".utf8), v1: nil)
        )
        #expect(result == 16384)
    }

    @Test func fallsBackToDefaultWhenModelHasNoContextInfo() async {
        let response = modelsResponse([
            ["id": "model", "state": "loaded"],
        ])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 16384)
    }

    @Test func fallsBackToDefaultWhenModelsArrayIsEmpty() async {
        let response = modelsResponse([])
        let result = await ContextManager.resolveContextWindow(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(result == 16384)
    }
}

// MARK: - resolveModelInfo

@Suite("resolveModelInfo")
struct ResolveModelInfoTests {
    private let endpoint = "http://localhost:8080"

    private func modelsResponse(_ models: [[String: Any]]) -> Data {
        let object: [String: Any] = ["data": models]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    /// Stub fetcher: `apiV1` answers `/api/v1/models`, `v1` answers `/v1/models`;
    /// a `nil` payload makes that request fail.
    private func fetchStub(
        apiV1: Data?,
        v1: Data?
    ) -> @Sendable (URL) async throws -> Data {
        { url in
            if url.absoluteString.hasSuffix("/api/v1/models") {
                guard let apiV1 else { throw URLError(.cannotConnectToHost) }
                return apiV1
            }
            if url.absoluteString.hasSuffix("/v1/models") {
                guard let v1 else { throw URLError(.cannotConnectToHost) }
                return v1
            }
            throw URLError(.badURL)
        }
    }

    @Test func splashVisionFalseIsReported() async {
        let response = modelsResponse([
            [
                "id": "local/qwen",
                "context_length": 139257,
                "vision": false,
                "input_modalities": ["text"],
            ],
        ])
        let info = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(info.contextWindow == 139257)
        #expect(info.supportsVision == false)
    }

    @Test func splashVisionTrueIsReported() async {
        let response = modelsResponse([
            [
                "id": "local/qwen-vl",
                "context_length": 8192,
                "vision": true,
                "input_modalities": ["text", "image"],
            ],
        ])
        let info = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: nil, v1: response)
        )
        #expect(info.contextWindow == 8192)
        #expect(info.supportsVision == true)
    }

    @Test func inputModalitiesAloneDecideVision() async {
        let withImage = modelsResponse([
            ["id": "model", "input_modalities": ["text", "image"]],
        ])
        let textOnly = modelsResponse([
            ["id": "model", "input_modalities": ["text"]],
        ])
        let vision = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: withImage, v1: nil)
        )
        let noVision = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: textOnly, v1: nil)
        )
        #expect(vision.supportsVision == true)
        #expect(noVision.supportsVision == false)
    }

    @Test func visionFlagTakesPrecedenceOverModalities() async {
        let response = modelsResponse([
            ["id": "model", "vision": false, "input_modalities": ["text", "image"]],
        ])
        let info = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(info.supportsVision == false)
    }

    @Test func serversWithoutVisionInfoReportNil() async {
        // llama.cpp-style entry: no vision field at all.
        let response = modelsResponse([
            ["id": "model", "state": "loaded", "meta": ["n_ctx": 32768]],
        ])
        let info = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(info.contextWindow == 32768)
        #expect(info.supportsVision == nil)
    }

    @Test func splashReasoningEffortsAreReported() async {
        let response = modelsResponse([
            [
                "id": "local/qwen",
                "context_length": 139257,
                "reasoning": [
                    "thinks": true,
                    "efforts": ["low", "high", "xhigh"],
                    "default": "low",
                ],
            ],
        ])
        let info = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(info.reasoningEfforts == ["low", "high", "xhigh"])
    }

    @Test func serversWithoutReasoningInfoReportNilEfforts() async {
        // llama.cpp-style entry: no reasoning object at all.
        let response = modelsResponse([
            ["id": "model", "state": "loaded", "meta": ["n_ctx": 32768]],
        ])
        let info = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: response, v1: nil)
        )
        #expect(info.reasoningEfforts == nil)
    }

    @Test func unreachableServerYieldsNilInfo() async {
        let info = await ContextManager.resolveModelInfo(
            endpoint,
            fetch: fetchStub(apiV1: nil, v1: nil)
        )
        #expect(info.contextWindow == nil)
        #expect(info.supportsVision == nil)
    }
}
