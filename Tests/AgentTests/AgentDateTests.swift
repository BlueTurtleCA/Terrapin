//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// AgentDateTests.swift
//

import Foundation
import Helpers
import Testing
import Stores

@testable import Agent

// The date the system prompt captures is the local day the session's history
// was created; a turn on a later day appends a correction as a user message,
// leaving the stored history's prefix untouched.

@Suite("Agent date handling")
struct AgentDateTests {
    /// The user-message contents the model saw on the last LLM call.
    private func userMessages(_ harness: AgentHarness) -> [String] {
        guard let call = harness.llm.calls.last else { return [] }
        return call.messages.filter { $0.role == "user" }.compactMap { $0.content }
    }

    /// The system prompt the model saw on the first LLM call.
    private func systemPrompt(_ harness: AgentHarness) -> String {
        guard harness.llm.callCount > 0 else { return "" }
        return harness.llm.calls[0].messages.first?.content ?? ""
    }

    /// A template whose only content is the date placeholder, so the built
    /// system prompt is exactly the rendered date.
    private let dateTemplate: [ClientKind: String] = [
        .xcode: "DATE {{DATE}}",
        .generic(name: "unknown"): "DATE {{DATE}}",
        .androidstudio: "DATE {{DATE}}",
    ]

    private func makeHarness(templates: [ClientKind: String]? = nil) -> AgentHarness {
        return makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))]),
            templates: templates ?? dateTemplate
        )
    }

    @Test("the system prompt carries the local date, weekday, and offset")
    func systemPromptCarriesDate() async {
        let harness = makeHarness()
        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        let expected = DateNote.describe()
        #expect(systemPrompt(harness) == "DATE " + expected)
        #expect(userMessages(harness) == ["hi"])
    }

    @Test("the first turn seeds the day and appends no note")
    func firstTurnSeedsSilently() async {
        let harness = makeHarness()
        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        #expect(await harness.store.lastDate(for: harness.sessionId) == DateNote.dayKey())
        #expect(userMessages(harness) == ["hi"])
    }

    @Test("a turn on the same day appends no note")
    func sameDayAppendsNothing() async {
        let harness = makeHarness()
        await harness.run(prompt: "hi", recorder: Recorder())

        let recorder = Recorder()
        await harness.run(prompt: "again", recorder: recorder)

        #expect(userMessages(harness) == ["hi", "again"])
    }

    @Test("a turn after the day rolls over appends a correction note")
    func rolloverAppendsNote() async {
        let harness = makeHarness()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        await harness.store.setLastDate(DateNote.dayKey(yesterday), for: harness.sessionId)

        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        let messages = userMessages(harness)
        #expect(messages.count == 2)
        #expect(messages[0].contains("System Note: The current date is now \(DateNote.describe())"))
        #expect(messages[0].contains("supersedes it"))
        #expect(messages[1] == "hi")
        #expect(await harness.store.lastDate(for: harness.sessionId) == DateNote.dayKey())
    }

    @Test("the correction note is emitted once per new day")
    func noteEmittedOncePerDay() async {
        let harness = makeHarness()
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        await harness.store.setLastDate(DateNote.dayKey(yesterday), for: harness.sessionId)

        await harness.run(prompt: "first", recorder: Recorder())
        await harness.run(prompt: "second", recorder: Recorder())

        let notes = userMessages(harness).filter { $0.contains("The current date is now") }
        #expect(notes.count == 1)
    }

    @Test("the system prompt keeps the date it was created with")
    func systemPromptStaysFrozen() async {
        let harness = makeHarness()
        await harness.run(prompt: "first", recorder: Recorder())

        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        await harness.store.setLastDate(DateNote.dayKey(yesterday), for: harness.sessionId)
        await harness.run(prompt: "second", recorder: Recorder())

        let system = harness.llm.calls.last?.messages.first
        #expect(system?.role == "system")
        #expect(system?.content == "DATE " + DateNote.describe())
    }

    @Test("the default templates render the date")
    func bundledTemplatesRenderDate() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))]),
            templates: [.xcode: "XCODE {{CWD}}|DATE {{DATE}}", .generic(name: "unknown"): "GENERIC {{DATE}}"]
        )
        await harness.run(prompt: "hi", recorder: Recorder())

        #expect(systemPrompt(harness) == "XCODE " + harness.cwd + "|DATE " + DateNote.describe())
    }
}