//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// PromptCatalog.swift
//

import Foundation
import Logger
import Stores

/// A single discovered custom system prompt: a markdown file whose contents
/// replace the bundled client-specific template for a session.
public struct CustomPrompt: Sendable {
    /// The prompt's name: the file's base name, which doubles as the
    /// `/prompt <name>` argument.
    public let name: String
    /// Absolute path to the prompt's `.md` file.
    public let path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

/// Discovers custom system prompts from the standard locations.
///
/// Each prompt is a plain `.md` file whose contents act as the system prompt
/// template (with the same `{{CWD}}`, `{{SKILLS}}`, ... placeholders as the
/// bundled templates). Selection is per session, via the `/prompt` command.
///
/// Precedence (highest first; the first definition of a name wins):
/// 1. Project:  `<cwd>/.terrapin/prompts`
/// 2. User:     `~/.terrapin/prompts`
public struct PromptCatalog: Sendable {
    public let prompts: [CustomPrompt]

    public init(prompts: [CustomPrompt]) {
        self.prompts = prompts
    }

    /// Finds a prompt by name, ignoring case.
    public func prompt(named name: String) -> CustomPrompt? {
        prompts.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Discovers prompts for the working directory `cwd`.
    public static func discover(
        cwd: String,
        userDirectory: URL = TerrapinPaths.userDirectory,
        logger: Loggable? = nil
    ) -> PromptCatalog {
        var roots: [String] = []
        if !cwd.isEmpty {
            roots.append((cwd as NSString).appendingPathComponent(".terrapin/prompts"))
        }
        roots.append(userDirectory.appendingPathComponent("prompts").path)

        var byName: [String: CustomPrompt] = [:]
        var order: [String] = []
        for root in roots {
            for prompt in scanDirectory(root, logger: logger) {
                let key = prompt.name.lowercased()
                if byName[key] == nil {
                    byName[key] = prompt
                    order.append(key)
                }
            }
        }
        return PromptCatalog(prompts: order.compactMap { byName[$0] })
    }

    // MARK: - Discovery

    /// Scans one prompt root: every `.md` file (matched case-insensitively)
    /// is a prompt named after its base name.
    static func scanDirectory(_ root: String, logger: Loggable?) -> [CustomPrompt] {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(atPath: root) else {
            return [] // The root does not exist yet; that is not an error.
        }
        var found: [CustomPrompt] = []
        for entry in entries.sorted() {
            guard (entry as NSString).pathExtension.lowercased() == "md" else { continue }
            let name = (entry as NSString).deletingPathExtension
            guard SkillCatalog.isValidSkillName(name) else {
                logger?.debug("Prompt: \(root)/\(entry) has an invalid name; skipped")
                continue
            }
            let path = (root as NSString).appendingPathComponent(entry)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory),
                  !isDirectory.boolValue
            else { continue }
            found.append(CustomPrompt(name: name, path: path))
        }
        return found
    }
}