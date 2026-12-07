//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// AgentCommandsTests.swift
//

import Foundation
import Helpers
import Stores
import Testing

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

// MARK: - /compact

@Suite("Agent /compact")
struct CompactCommandTests {
    @Test("/compact with no history reports nothing to compact")
    func compactNoHistory() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        let recorder = Recorder()
        await harness.run(prompt: "/compact", recorder: recorder)

        #expect(recorder.chunks == ["ℹ️ /compact: no conversation to compact yet."])
        #expect(harness.llm.callCount == 0)
    }

    @Test("/compact with a short history reports nothing to compact")
    func compactShortHistory() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        await harness.store.saveHistory(bigHistory(count: 3), for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "/compact", recorder: recorder)

        #expect(recorder.chunks == ["ℹ️ /compact: only 3 messages in the conversation; nothing to compact."])
        #expect(harness.llm.callCount == 0)
    }

    @Test("/compact reports when nothing was dropped")
    func compactNothingDropped() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: []),
            contextWindow: 1000
        )
        // 5 messages × 100 tokens fit the 500-token keep budget exactly.
        await harness.store.saveHistory(bigHistory(count: 5), for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "/compact", recorder: recorder)

        #expect(recorder.chunks.first?.contains("already fits within the keep budget") == true)
        #expect((await harness.store.history(for: harness.sessionId))?.count == 5)
    }

    @Test("/compact compacts and reports structured updates")
    func compactSuccess() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: []),
            contextWindow: 1000
        )
        let history = bigHistory(count: 8)
        await harness.store.saveHistory(history, for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "/compact", supportsCompaction: true, recorder: recorder)

        let expected = ContextManager.compactHistory(history, maxTokens: 1000, force: true)
        #expect(expected.compacted)
        // The first user message survives in the head block.
        #expect(expected.messagesRemoved == 2)
        #expect(expected.messagesKept == 5)

        let compactions = recorder.updates("compaction_update")
        #expect(compactions.count == 1)
        #expect(compactions[0]["status"] as? String == "completed")
        #expect((compactions[0]["compactionId"] as? String)?.hasPrefix("cmp_") == true)
        let meta = compactions[0]["_meta"] as? [String: Any]
        #expect(meta?["messagesRemoved"] as? Int == expected.messagesRemoved)
        #expect(meta?["messagesKept"] as? Int == expected.messagesKept)
        #expect(meta?["tokensBefore"] as? Int == expected.tokensBefore)
        #expect(meta?["tokensAfter"] as? Int == expected.tokensAfter)

        let usages = recorder.updates("usage_update")
        #expect(usages.count == 1)
        #expect(usages[0]["used"] as? Int == expected.tokensAfter)
        #expect(usages[0]["size"] as? Int == 1000)

        // The compacted history was saved and the LLM was never called.
        let saved = await harness.store.history(for: harness.sessionId) ?? []
        #expect(saved.count == expected.messages.count)
        #expect(harness.llm.callCount == 0)
    }

    @Test("/compact without compaction support reports a plain message")
    func compactFallback() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: []),
            contextWindow: 1000
        )
        await harness.store.saveHistory(bigHistory(count: 8), for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "/compact", supportsCompaction: false, recorder: recorder)

        #expect(recorder.updates("compaction_update").isEmpty)
        #expect(recorder.updates("usage_update").isEmpty)
        let chunk = recorder.chunks.first ?? ""
        #expect(chunk.hasPrefix("ℹ️ Compacted conversation:"))
        #expect(chunk.contains("removed 2 older messages"))
        #expect(chunk.contains("kept the most recent 5 messages"))
        // No token counts in the user-facing message, and a trailing
        // newline so inline-rendering clients start the model's next
        // message on its own line.
        #expect(!chunk.contains("tokens"))
        #expect(chunk.hasSuffix("\n"))
    }

    @Test("/compact evicts stale tool results without dropping messages")
    func compactEvictionOnly() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: []),
            contextWindow: 1000
        )
        // Two oversized tool results dominate the history; evicting them
        // brings the estimate under the limit while keeping every message.
        let history: [ChatMessage] = [
            ChatMessage(role: "system", content: String(repeating: "x", count: 700)),
            ChatMessage(role: "user", content: String(repeating: "x", count: 350)),
            ChatMessage(
                role: "tool",
                content: String(repeating: "x", count: 2450),
                toolCallId: "c1",
                name: "read_file"
            ),
            ChatMessage(
                role: "tool",
                content: String(repeating: "x", count: 2450),
                toolCallId: "c2",
                name: "read_file"
            ),
            ChatMessage(
                role: "tool",
                content: String(repeating: "x", count: 350),
                toolCallId: "c3",
                name: "grep"
            ),
        ]
        await harness.store.saveHistory(history, for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "/compact", supportsCompaction: true, recorder: recorder)

        // No messages were dropped, so there is no compaction event; the
        // usage update alone reports the trim.
        #expect(recorder.updates("compaction_update").isEmpty)
        let usages = recorder.updates("usage_update")
        #expect(usages.count == 1)
        #expect(usages[0]["size"] as? Int == 1000)

        let saved = await harness.store.history(for: harness.sessionId) ?? []
        #expect(saved.count == 5)
        #expect(saved[2].content == ContextManager.evictionMarker(for: "read_file"))
        #expect(saved[2].toolCallId == "c1")
        #expect(saved[3].content == ContextManager.evictionMarker(for: "read_file"))
        // The tool result inside the keep window is untouched.
        #expect(saved[4].content == history[4].content)
        #expect(harness.llm.callCount == 0)
    }

    @Test("/compact on the last line of a multi-line prompt compacts")
    func compactMultiLine() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: []),
            contextWindow: 1000
        )
        await harness.store.saveHistory(bigHistory(count: 8), for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "some context\n/compact", supportsCompaction: true, recorder: recorder)

        #expect(recorder.updates("compaction_update").count == 1)
        #expect(harness.llm.callCount == 0)
    }

    @Test("/compact with a trailing argument is not the command")
    func compactNotACommand() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))])
        )
        let recorder = Recorder()
        await harness.run(prompt: "/compact please", recorder: recorder)

        #expect(harness.llm.callCount == 1)
        #expect(recorder.chunks.joined() == "ok")
    }

    // MARK: - Automatic Compaction

    @Test("an oversized history is compacted before the LLM call")
    func automaticCompaction() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))]),
            contextWindow: 1000
        )
        // 10 × 100 tokens + the new prompt exceeds the 900-token limit.
        await harness.store.saveHistory(bigHistory(count: 10), for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "new prompt", supportsCompaction: true, recorder: recorder)

        #expect(recorder.updates("compaction_update").count == 1)
        // The turn-start reading plus the post-compaction update.
        let usages = recorder.updates("usage_update")
        #expect(usages.count == 2)
        #expect(usages.allSatisfy { $0["size"] as? Int == 1000 })

        // The model sees the original request, then the compaction notice
        // pair — not the old history.
        let firstCall = harness.llm.calls[0].messages
        #expect(firstCall[0].role == "user")
        #expect(firstCall[0].content?.hasPrefix("xxx") == true)
        #expect(firstCall[1].content?.contains("compacted") == true)
        #expect(firstCall[2].role == "assistant")
        #expect(firstCall.last?.content == "new prompt")
    }

    // MARK: - Usage-Driven Compaction

    @Test("a low server-reported usage prevents estimated compaction")
    func lowUsagePreventsCompaction() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [
                .response(
                    LLMResponse(
                        content: "Done.",
                        usage: LLMUsage(promptTokens: 250, completionTokens: 10)
                    )
                )
            ]),
            contextWindow: 1000
        )
        // The estimate says 1000 tokens (over the 900 limit), but the last
        // server measurement said the history is only 200 tokens.
        await harness.store.saveHistory(bigHistory(count: 10), for: harness.sessionId)
        await harness.store.setLastUsageTokens(200, for: harness.sessionId)
        let recorder = Recorder()
        await harness.run(prompt: "new prompt", recorder: recorder)

        #expect(recorder.updates("compaction_update").isEmpty)
        #expect(harness.llm.callCount == 1)
        // The full (uncompacted) history was sent.
        #expect(harness.llm.calls[0].messages.last?.content == "new prompt")

        // 250 + 10, plus the estimated final assistant message ("Done." = 1).
        #expect(await harness.store.lastUsageTokens(for: harness.sessionId) == 261)
    }

    @Test("server-reported usage triggers compaction the estimate would miss")
    func usageTriggersCompaction() async {
        let toolA = testToolDefinition("tool_a")
        let toolB = testToolDefinition("tool_b")
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [
                .response(
                    LLMResponse(
                        content: nil,
                        toolCalls: [
                            ToolCall(id: "call_a", function: FunctionCall(name: "tool_a", arguments: "{}")),
                            ToolCall(id: "call_b", function: FunctionCall(name: "tool_b", arguments: "{}")),
                        ],
                        usage: LLMUsage(promptTokens: 900, completionTokens: 30)
                    )
                ),
                .response(LLMResponse(content: "done")),
            ]),
            tools: [toolA, toolB],
            results: [
                "tool_a": String(repeating: "a", count: 350),
                "tool_b": String(repeating: "b", count: 350),
            ],
            contextWindow: 1000
        )
        let recorder = Recorder()
        await harness.run(prompt: "go", supportsCompaction: true, tools: [toolA, toolB], recorder: recorder)

        // The history estimates at a few hundred tokens (under the limit),
        // but the server measured 930 after the first call, so the second
        // check compacts.
        #expect(harness.llm.callCount == 2)
        #expect(recorder.updates("compaction_update").count == 1)

        let secondCall = harness.llm.calls[1].messages
        // The head block keeps the system prompt and the original request,
        // then the compaction notice pair.
        #expect(secondCall[0].role == "system")
        #expect(secondCall[1].content == "go")
        #expect(secondCall[2].content?.contains("compacted") == true)
    }
}

// MARK: - /debug

@Suite("Agent /debug")
struct DebugCommandTests {
    @Test("/debug replays JSON objects from a file")
    func debugReplay() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        harness.temp.writeFile(
            "replay.json",
            contents: """
            {"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"[SessionId]","update":{"sessionUpdate":"agent_message","content":{"type":"text","text":"hello [UUID]"}}}}
            ---
            {"jsonrpc":"2.0","id":1,"result":{}}
            """
        )
        let recorder = Recorder()
        await harness.run(prompt: "/debug replay.json", recorder: recorder)

        #expect(recorder.jsons.count == 2)
        let params = recorder.jsons[0]["params"] as? [String: Any]
        #expect(params?["sessionId"] as? String == harness.sessionId)
        let update = params?["update"] as? [String: Any]
        let content = update?["content"] as? [String: Any]
        let text = content?["text"] as? String ?? ""
        #expect(text.hasPrefix("hello "))
        #expect(text.count == "hello ".count + 36) // [UUID] became a UUID

        #expect(recorder.chunks.last?.contains("sent 2 of 2 JSON object(s)") == true)
        #expect(harness.llm.callCount == 0)
        #expect(await harness.store.history(for: harness.sessionId) == nil)
    }

    @Test("/debug accepts absolute paths")
    func debugAbsolutePath() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        let file = harness.temp.writeFile("abs.json", contents: #"{"a":1}"#)
        let recorder = Recorder()
        await harness.run(prompt: "/debug \(file.path)", recorder: recorder)

        #expect(recorder.jsons.count == 1)
    }

    @Test("/debug with a missing file warns")
    func debugMissingFile() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        let recorder = Recorder()
        await harness.run(prompt: "/debug missing.json", recorder: recorder)

        #expect(recorder.chunks == ["⚠️ /debug: could not read file: \(harness.cwd)/missing.json"])
        #expect(recorder.jsons.isEmpty)
    }

    @Test("/debug skips invalid JSON objects")
    func debugInvalidJSON() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        harness.temp.writeFile(
            "mixed.json",
            contents: """
            {"a":1}
            ---
            not json
            ---
            {"b":2}
            """
        )
        let recorder = Recorder()
        await harness.run(prompt: "/debug mixed.json", recorder: recorder)

        #expect(recorder.jsons.count == 2)
        #expect(recorder.chunks.contains("⚠️ /debug: skipping invalid JSON at object #2"))
        #expect(recorder.chunks.last?.contains("sent 2 of 3 JSON object(s)") == true)
    }

    @Test("/debug with an empty file warns")
    func debugEmptyFile() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        harness.temp.writeFile("empty.json", contents: "")
        let recorder = Recorder()
        await harness.run(prompt: "/debug empty.json", recorder: recorder)

        #expect(recorder.chunks.contains { $0.hasPrefix("⚠️ /debug: no JSON objects found in") })
        #expect(recorder.jsons.isEmpty)
    }
}
