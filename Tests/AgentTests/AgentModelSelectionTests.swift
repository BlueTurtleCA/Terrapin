//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// AgentModelSelectionTests.swift
//

import Foundation
import Stores
import Testing

@testable import Agent

/// The session's model and reasoning-level selections (set via ACP
/// session/set_config_option) reach every model call of the turn.
@Suite("Agent model selection")
struct AgentModelSelectionTests {
    @Test("selected model and reasoning level are passed to the LLM call")
    func selectionsApplied() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))])
        )
        await harness.store.setSelectedModel("other-model", for: harness.sessionId)
        await harness.store.setSelectedReasoningLevel("high", for: harness.sessionId)

        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        let call = try! #require(harness.llm.calls.first)
        #expect(call.model == "other-model")
        #expect(call.reasoningEffort == "high")
    }

    @Test("the 'off' reasoning level sends no reasoning parameter")
    func offSendsNoReasoning() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))])
        )
        await harness.store.setSelectedReasoningLevel("off", for: harness.sessionId)

        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        let call = try! #require(harness.llm.calls.first)
        #expect(call.model == nil)
        #expect(call.reasoningEffort == nil)
    }

    @Test("no selection leaves the model and reasoning at their defaults")
    func noSelectionUsesDefaults() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))])
        )

        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        let call = try! #require(harness.llm.calls.first)
        #expect(call.model == nil)
        #expect(call.reasoningEffort == nil)
    }
}