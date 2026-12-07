//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ACPConfigOptionsTests.swift
//

import Foundation
import Logger
import Stores
import Testing

@testable import Tools

private struct NoOpLogger: Loggable {
    func debug(_ message: String) {}
}

@Suite("ACP config options")
struct ACPConfigOptionsTests {
    @Test("the model option leads, with the catalog as its values")
    func modelOption() {
        let options = ACPConfigOptions.make(
            availableModels: ["model-a", "model-b"],
            defaultModel: "model-a",
            selectedModel: nil,
            reasoningLevels: [],
            selectedReasoningLevel: nil
        )

        #expect(options.count == 1)
        let model = try! #require(options.first)
        #expect(model.id == ACPConfigOptions.modelOptionID)
        #expect(model.category == "model")
        #expect(model.type == "select")
        #expect(model.currentValue == "model-a")
        #expect(model.options.map(\.value) == ["model-a", "model-b"])
    }

    @Test("the configured default is offered even when the catalog omits it")
    func defaultAlwaysOffered() {
        let options = ACPConfigOptions.make(
            availableModels: ["model-b"],
            defaultModel: "model-a",
            selectedModel: nil,
            reasoningLevels: [],
            selectedReasoningLevel: nil
        )

        let model = try! #require(options.first)
        #expect(model.options.map(\.value) == ["model-a", "model-b"])
        #expect(model.currentValue == "model-a")
    }

    @Test("an empty catalog falls back to the configured default alone")
    func emptyCatalog() {
        let options = ACPConfigOptions.make(
            availableModels: [],
            defaultModel: "model-a",
            selectedModel: nil,
            reasoningLevels: [],
            selectedReasoningLevel: nil
        )

        let model = try! #require(options.first)
        #expect(model.options.map(\.value) == ["model-a"])
    }

    @Test("a stale selection falls back to the default")
    func staleSelectionFallsBack() {
        let options = ACPConfigOptions.make(
            availableModels: ["model-a"],
            defaultModel: "model-a",
            selectedModel: "retired-model",
            reasoningLevels: ["none", "high"],
            selectedReasoningLevel: "retired-level"
        )

        let model = try! #require(options.first)
        #expect(model.currentValue == "model-a")
        let level = try! #require(options.last)
        #expect(level.currentValue == "none")
    }

    @Test("the reasoning option follows the model option with the configured levels")
    func reasoningOption() {
        let options = ACPConfigOptions.make(
            availableModels: ["model-a"],
            defaultModel: "model-a",
            selectedModel: nil,
            reasoningLevels: ["none", "low", "high"],
            selectedReasoningLevel: "low"
        )

        #expect(options.count == 2)
        let level = try! #require(options.last)
        #expect(level.id == ACPConfigOptions.reasoningOptionID)
        #expect(level.category == "thought_level")
        #expect(level.currentValue == "low")
        #expect(level.options.map(\.value) == ["none", "low", "high"])
        #expect(level.options.first?.description == "No extended reasoning")
        #expect(level.options.last?.description == nil)
    }

    @Test("an unselected session advertises an empty current level")
    func unselectedReasoning() {
        let options = ACPConfigOptions.make(
            availableModels: ["model-a"],
            defaultModel: "model-a",
            selectedModel: nil,
            reasoningLevels: ["none", "low", "high"],
            selectedReasoningLevel: nil
        )

        // No selection means no effort parameter is sent, so the current
        // value stays empty instead of claiming "none".
        let level = try! #require(options.last)
        #expect(level.currentValue == "")
    }

    @Test("a selection that is not offered falls back to the first level")
    func retiredSelection() {
        let options = ACPConfigOptions.make(
            availableModels: ["model-a"],
            defaultModel: "model-a",
            selectedModel: nil,
            reasoningLevels: ["low", "high"],
            selectedReasoningLevel: "off"
        )

        // "off" (the level before it was renamed to "none") is not offered
        // here, so the current value falls back to the first listed level.
        let level = try! #require(options.last)
        #expect(level.currentValue == "low")
    }

    @Test("jsonObjects encodes the full option shape")
    func jsonObjectEncoding() throws {
        let options = ACPConfigOptions.make(
            availableModels: ["model-a"],
            defaultModel: "model-a",
            selectedModel: nil,
            reasoningLevels: ["none"],
            selectedReasoningLevel: nil
        )

        let objects = ACPConfigOptions.jsonObjects(options)
        #expect(objects.count == 2)
        let model = try! #require(objects.first)
        #expect(model["id"] as? String == "model")
        #expect(model["currentValue"] as? String == "model-a")
        #expect(model["type"] as? String == "select")
        let selectOptions = try! #require(model["options"] as? [[String: Any]])
        #expect(selectOptions.first?["value"] as? String == "model-a")
        #expect(selectOptions.first?["description"] == nil)
    }
}

/// The session's model and reasoning-level selections persist across a
/// store restart, like the CWD and plan.
@Suite("SessionStore model selection")
struct SessionStoreSelectionTests {
    private func makeStore() -> (SessionStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("terrapin-selection-tests-\(UUID().uuidString)")
        return (
            SessionStore(
                logger: NoOpLogger(),
                sessionsDirectory: url.appendingPathComponent("sessions")
            ),
            url
        )
    }

    @Test("selections survive a restart through session/load")
    func selectionsPersist() async throws {
        let (store, url) = makeStore()
        await store.setSelectedModel("model-b", for: "s1")
        await store.setSelectedReasoningLevel("high", for: "s1")
        // The selections themselves trigger persistence.
        #expect(
            FileManager.default.fileExists(
                atPath: url.appendingPathComponent("sessions/s1.json").path
            )
        )

        // A fresh store on the same directory restores them via session/load.
        let storeOnDisk = SessionStore(
            logger: NoOpLogger(),
            sessionsDirectory: url.appendingPathComponent("sessions")
        )
        #expect(await storeOnDisk.loadSession(for: "s1"))
        #expect(await storeOnDisk.selectedModel(for: "s1") == "model-b")
        #expect(await storeOnDisk.selectedReasoningLevel(for: "s1") == "high")
    }

    @Test("deleting a session clears its selections")
    func deleteClears() async {
        let (store, _) = makeStore()
        await store.setSelectedModel("model-b", for: "s1")
        await store.deleteSession(for: "s1")
        #expect(await store.selectedModel(for: "s1") == nil)
        #expect(await store.selectedReasoningLevel(for: "s1") == nil)
    }
}