//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// AgentPromptCommandTests.swift
//

import Foundation
import Stores
import Testing

@testable import Agent

/// A custom prompt template with the same placeholder-separated layout as
/// the test templates.
private let customTemplate = "CUSTOM {{CWD}}|{{PLATFORM_INSTRUCTIONS}}|{{TERMINAL_TOOLS}}|{{NETWORK_STATUS}}|{{SKILLS}}|{{CUSTOM_INSTRUCTIONS}}"

// MARK: - /prompt

@Suite("Agent /prompt")
struct PromptCommandTests {
    /// Writes a custom prompt file under the harness's project prompts root
    /// and returns its contents-ready path.
    @discardableResult
    private func writePrompt(
        _ harness: AgentHarness,
        name: String = "rust-review",
        contents: String = customTemplate
    ) -> URL {
        harness.temp.writeFile(".terrapin/prompts/\(name).md", contents: contents)
    }

    @Test("/prompt with no prompts found reports where to add them")
    func noPrompts() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        let recorder = Recorder()
        await harness.run(prompt: "/prompt", recorder: recorder)

        #expect(recorder.chunks.count == 1)
        #expect(recorder.chunks[0].contains("no custom prompts found"))
        #expect(recorder.chunks[0].contains(".terrapin/prompts"))
        #expect(harness.llm.callCount == 0)
    }

    @Test("/prompt list lists discovered prompts")
    func listPrompts() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        let url = writePrompt(harness)
        let recorder = Recorder()
        await harness.run(prompt: "/prompt list", recorder: recorder)

        #expect(recorder.chunks.count == 1)
        #expect(recorder.chunks[0].contains("- rust-review — \(url.path)"))
        #expect(harness.llm.callCount == 0)
    }

    @Test("/prompt <name> selects the prompt and swaps the system message")
    func selectPrompt() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        writePrompt(harness)
        await harness.store.saveHistory(
            [
                ChatMessage(role: "system", content: "old system prompt"),
                ChatMessage(role: "user", content: "hello"),
            ],
            for: harness.sessionId
        )
        let recorder = Recorder()
        await harness.run(prompt: "/prompt rust-review", recorder: recorder)

        #expect(recorder.chunks.first?.contains("using custom prompt 'rust-review'") == true)
        #expect(await harness.store.customPrompt(for: harness.sessionId) == "rust-review")

        let history = await harness.store.history(for: harness.sessionId) ?? []
        #expect(history.count == 2)
        #expect(history[0].role == "system")
        #expect(history[0].content?.hasPrefix("CUSTOM " + harness.cwd) == true)
        #expect(history[1].content == "hello")
        #expect(harness.llm.callCount == 0)
    }

    @Test("a selected custom prompt is used as the template on later turns")
    func customTemplateApplied() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))])
        )
        writePrompt(harness)
        await harness.run(prompt: "/prompt rust-review", recorder: Recorder())
        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        let systemPrompt = harness.llm.calls[0].messages.first?.content ?? ""
        #expect(systemPrompt.hasPrefix("CUSTOM " + harness.cwd))
        let parts = systemPrompt.components(separatedBy: "|")
        #expect(parts.count == 6)
        #expect(parts[5].isEmpty) // no AGENTS.md: empty custom instructions block
    }

    @Test("/prompt off restores the client default prompt")
    func offRestoresDefault() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        writePrompt(harness)
        await harness.store.saveHistory(
            [
                ChatMessage(role: "system", content: "old system prompt"),
                ChatMessage(role: "user", content: "hello"),
            ],
            for: harness.sessionId
        )
        await harness.run(prompt: "/prompt rust-review", recorder: Recorder())

        let recorder = Recorder()
        await harness.run(prompt: "/prompt off", recorder: recorder)

        #expect(recorder.chunks.first?.contains("switched back to the client default") == true)
        #expect(await harness.store.customPrompt(for: harness.sessionId) == nil)
        let history = await harness.store.history(for: harness.sessionId) ?? []
        #expect(history[0].role == "system")
        #expect(history[0].content?.hasPrefix("XCODE " + harness.cwd) == true)
    }

    @Test("/prompt off without a selection reports the default is already in use")
    func offWithoutSelection() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        let recorder = Recorder()
        await harness.run(prompt: "/prompt off", recorder: recorder)

        #expect(recorder.chunks == ["ℹ️ /prompt: this session already uses the client default prompt."])
        #expect(harness.llm.callCount == 0)
    }

    @Test("/prompt with an unknown name warns and lists the available prompts")
    func unknownName() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        writePrompt(harness)
        let recorder = Recorder()
        await harness.run(prompt: "/prompt nope", recorder: recorder)

        #expect(recorder.chunks.first?.contains("no prompt named 'nope'") == true)
        #expect(recorder.chunks.first?.contains("rust-review") == true)
        #expect(await harness.store.customPrompt(for: harness.sessionId) == nil)
        #expect(harness.llm.callCount == 0)
    }

    @Test("/prompt with an empty prompt file warns")
    func emptyFile() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        writePrompt(harness, contents: "   \n  ")
        let recorder = Recorder()
        await harness.run(prompt: "/prompt rust-review", recorder: recorder)

        #expect(recorder.chunks.first?.contains("could not read") == true)
        #expect(await harness.store.customPrompt(for: harness.sessionId) == nil)
    }

    @Test("a deleted prompt file falls back to the client default on later turns")
    func deletedFileFallsBack() async throws {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))])
        )
        let url = writePrompt(harness)
        await harness.run(prompt: "/prompt rust-review", recorder: Recorder())
        try FileManager.default.removeItem(at: url)

        let recorder = Recorder()
        await harness.run(prompt: "hi", recorder: recorder)

        let systemPrompt = harness.llm.calls[0].messages.first?.content ?? ""
        #expect(systemPrompt.hasPrefix("XCODE " + harness.cwd))
    }

    @Test("/prompt with trailing text after the name is not the command")
    func notACommand() async {
        let harness = makeAgentHarness(
            llm: FakeLLMClient(responses: [.response(LLMResponse(content: "ok"))])
        )
        let recorder = Recorder()
        await harness.run(prompt: "/promptme", recorder: recorder)

        #expect(harness.llm.callCount == 1)
        #expect(recorder.chunks.joined() == "ok")
    }

    @Test("/prompt on the last line of a multi-line prompt is the command")
    func multiLine() async {
        let harness = makeAgentHarness(llm: FakeLLMClient(responses: []))
        writePrompt(harness)
        let recorder = Recorder()
        await harness.run(prompt: "some context\n/prompt rust-review", recorder: recorder)

        #expect(recorder.chunks.first?.contains("using custom prompt 'rust-review'") == true)
        #expect(harness.llm.callCount == 0)
    }
}