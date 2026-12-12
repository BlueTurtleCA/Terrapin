//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// PromptCatalogTests.swift
//

import Foundation
import Testing

@testable import Helpers

// MARK: - Shared helpers

/// A temporary directory removed on deinit.
private final class TempDir {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("prompt-catalog-tests-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Writes a prompt `.md` file under `root`, creating the directory.
@discardableResult
private func writePrompt(
    in root: URL,
    name: String,
    body: String = "You are a test prompt."
) throws -> URL {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let url = root.appendingPathComponent("\(name).md")
    try body.write(to: url, atomically: true, encoding: .utf8)
    return url
}

// MARK: - discover

@Suite("PromptCatalog.discover")
struct PromptDiscoverTests {
    @Test("finds project and user prompts")
    func findsProjectAndUserPrompts() throws {
        let project = TempDir()
        let user = TempDir()
        try writePrompt(in: project.url.appendingPathComponent(".terrapin/prompts"), name: "project-prompt")
        try writePrompt(in: user.url.appendingPathComponent("prompts"), name: "user-prompt")

        let catalog = PromptCatalog.discover(cwd: project.url.path, userDirectory: user.url)
        #expect(catalog.prompts.map(\.name) == ["project-prompt", "user-prompt"])
    }

    @Test("project prompt shadows user prompt with the same name")
    func projectShadowsUser() throws {
        let project = TempDir()
        let user = TempDir()
        try writePrompt(in: project.url.appendingPathComponent(".terrapin/prompts"), name: "shared")
        try writePrompt(in: user.url.appendingPathComponent("prompts"), name: "shared")

        let catalog = PromptCatalog.discover(cwd: project.url.path, userDirectory: user.url)
        #expect(catalog.prompts.map(\.name) == ["shared"])
        #expect(catalog.prompts[0].path.hasPrefix(project.url.path))
    }

    @Test("non-md files and invalid names are skipped")
    func skipsInvalidFiles() throws {
        let project = TempDir()
        let user = TempDir()
        let root = project.url.appendingPathComponent(".terrapin/prompts")
        try writePrompt(in: root, name: "valid-prompt")
        try writePrompt(in: root, name: "Invalid_Name")
        try writePrompt(in: root, name: "has space")
        try "not markdown".write(
            to: root.appendingPathComponent("notes.txt"),
            atomically: true,
            encoding: .utf8
        )

        let catalog = PromptCatalog.discover(cwd: project.url.path, userDirectory: user.url)
        #expect(catalog.prompts.map(\.name) == ["valid-prompt"])
    }

    @Test("missing prompt directories are not an error")
    func missingDirectories() {
        let project = TempDir()
        let user = TempDir()
        let catalog = PromptCatalog.discover(cwd: project.url.path, userDirectory: user.url)
        #expect(catalog.prompts.isEmpty)
    }

    @Test("empty cwd discovers only user prompts")
    func emptyCwd() throws {
        let user = TempDir()
        try writePrompt(in: user.url.appendingPathComponent("prompts"), name: "user-prompt")
        let catalog = PromptCatalog.discover(cwd: "", userDirectory: user.url)
        #expect(catalog.prompts.map(\.name) == ["user-prompt"])
    }
}

// MARK: - lookup

@Suite("PromptCatalog lookup")
struct PromptLookupTests {
    @Test("lookup is case-insensitive")
    func lookupIgnoresCase() {
        let catalog = PromptCatalog(prompts: [CustomPrompt(name: "rust-review", path: "/tmp/rust-review.md")])
        #expect(catalog.prompt(named: "Rust-Review")?.name == "rust-review")
        #expect(catalog.prompt(named: "missing") == nil)
    }
}