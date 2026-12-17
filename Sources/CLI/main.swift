//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// main.swift
//

import Agent
import Foundation
import Helpers
import Logger
import Stores
import Tools

// 1. Load runtime configuration (CLI args / env vars)
let config = Config.load()

// Start network monitoring so web tools can fail fast when the machine is
// offline (e.g. Wi-Fi shut off) instead of waiting for a request timeout.
await NetworkMonitor.shared.start()

let logger = OSLogger()
let sessionStore = SessionStore(logger: logger)

// Remove session files that haven't been updated within the retention
// period (the same startup sweep Claude Code performs).
await sessionStore.cleanupStaleSessions()

// 2. Register the client-agnostic tool providers (built-in web tools +
//    native ACP client tools). The MCP servers each client declares for a
//    session (Xcode's own MCP server, Android Studio's "ide-tools", ...)
//    are started and layered on per session by the ACP server.
let clientChannel = ClientChannel()

// Ask the server what it says about the loaded model: the context window and,
// when the server states it, whether the model can see images. The vision
// flag gates image reads so the model is not told it can view files it
// cannot.
let modelInfo = await ContextManager.resolveModelInfo(
    config.serverURL.absoluteString
)

// The model catalog for the ACP `model` config option: what the server
// lists at /v1/models, with the configured model always offered (servers
// that don't expose the catalog fall back to just the configured model).
var modelCatalog = await ContextManager.availableModels(config.serverURL.absoluteString)

// With no --model / AI_MODEL, default to the first model the server lists;
// only fall back to the literal "default" alias when it lists nothing.
let defaultModel = config.model ?? modelCatalog.first ?? "default"

if !modelCatalog.contains(defaultModel) {
    modelCatalog.insert(defaultModel, at: 0)
}

// The reasoning levels for the ACP `thought_level` config option: an
// explicit --reasoning-levels wins; otherwise the levels the model itself
// reports, with "none" offered for no reasoning; otherwise no selector
// rather than levels the model never stated.
let reasoningLevels: [String]
if let configured = config.reasoningLevels {
    reasoningLevels = configured
} else if let efforts = modelInfo.reasoningEfforts, !efforts.isEmpty {
    let none = ACPConfigOptions.reasoningNone
    reasoningLevels = (efforts.contains(none) ? [] : [none]) + efforts
} else {
    reasoningLevels = []
}
switch reasoningLevels.isEmpty {
case true:
    logger.debug("No reasoning levels to advertise: the model reports none")
case false:
    logger.debug("Advertised reasoning levels: \(reasoningLevels.joined(separator: ","))")
}
let clientTools = ACPClientTools(
    clientChannel: clientChannel,
    supportsVision: modelInfo.supportsVision
)

// Skill discovery: project + user + extra + bundled skills. The same
// closure feeds the prompt catalog and the use_skill tool so the two
// always agree.
let skillCatalog: @Sendable (String) -> SkillCatalog = { cwd in
    SkillCatalog.discover(
        cwd: cwd,
        extraDirectories: config.skillDirectories,
        bundledSkillFiles: bundledSkillFiles()
    )
}

// The custom system prompt (--prompt-file / AI_PROMPT_FILE), read once at
// startup: its contents replace the bundled client-specific template for
// every session, so one Terrapin process can serve a single mode/persona.
let customSystemPrompt = loadCustomSystemPrompt(from: config.promptFile)

let toolRegistry = ToolRegistry([
    WebTools(), clientTools, SkillTools(catalog: skillCatalog), PlanTools(store: sessionStore),
])

let contextWindow: Int
if let override = config.contextWindowOverride {
    contextWindow = override
} else {
    contextWindow = modelInfo.contextWindow ?? 16384
}
logger.debug("Using context window of: \(contextWindow)")
switch modelInfo.supportsVision {
case true:
    logger.debug("Model supports vision: image reads enabled")
case false:
    logger.debug("Model does not support vision: image reads disabled")
case nil:
    logger.debug("Server did not report vision support: image reads enabled (unknown)")
}
if config.debugLog {
    logger.debug("Debug logging enabled: LLM request bodies + MCP tool calls -> ~/.terrapin/logs/")
}

// 3. Wire up the agent
let agent = Agent(
    llmClient: OpenAICompatibleClient(
        endpoint: config.chatCompletionsURL,
        model: defaultModel,
        debugLog: config.debugLog,
        logger: logger
    ),
    toolRegistry: toolRegistry,
    sessionStore: sessionStore,
    contextWindow: contextWindow,
    systemPromptTemplates: loadSystemPromptTemplates(),
    platformInstructions: loadPlatformInstructions(),
    skillCatalog: skillCatalog,
    customSystemPrompt: customSystemPrompt,
    logger: logger,
    slotCount: config.slots,
    supportsVision: modelInfo.supportsVision
)

// 4. Serve ACP over stdin/stdout
let server = ACPServer(
    agent: agent,
    sessionStore: sessionStore,
    toolRegistry: toolRegistry,
    clientChannel: clientChannel,
    clientTools: clientTools,
    defaultClient: config.defaultClient,
    debugLog: config.debugLog,
    availableModels: modelCatalog,
    defaultModel: defaultModel,
    reasoningLevels: reasoningLevels,
    logger: logger
)
logger.debug("=== Swift ACP Agent Started with Tool Calling ===")
await server.run()

// MARK: - System Prompt Templates

/// Reads the custom system prompt file named by `--prompt-file` /
/// `AI_PROMPT_FILE`, or nil when the flag is unset. Tilde prefixes expand;
/// a missing or empty file is a startup error, since the caller asked for a
/// specific prompt.
func loadCustomSystemPrompt(from path: String?) -> String? {
    guard let path else { return nil }
    let url = URL(filePath: (path as NSString).expandingTildeInPath)
    guard
        let contents = try? String(contentsOf: url, encoding: .utf8),
        !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
        fatalError("Failed to read custom system prompt file: \(url.path)")
    }
    return contents
}

/// Loads the bundled system prompt templates (one per client kind) from the
/// compiled resources.
func loadSystemPromptTemplates() -> [ClientKind: String] {
    func load(_ name: String) -> String {
        guard
            let url = Bundle.module.url(forResource: name, withExtension: "md"),
            let contents = try? String(contentsOf: url, encoding: .utf8)
        else {
            fatalError("Failed to load bundled system prompt template \(name).md")
        }
        return contents
    }
    return [
        .xcode: load("system_prompt_xcode"),
        .generic(name: "unknown"): load("system_prompt_generic"),
        .androidstudio: load("system_prompt_androidstudio"),
        .snail: load("system_prompt_snail"),
    ]
}

/// Loads the bundled platform instruction block for the current operating
/// system. The files are plain markdown next to the system prompt templates
/// so they can be edited without touching code.
func loadPlatformInstructions() -> String {
    let name: String
    #if os(macOS)
    name = "platform_instructions_mac"
    #elseif os(Windows)
    name = "platform_instructions_windows"
    #elseif os(Linux)
    name = "platform_instructions_linux"
    #else
    return ""
    #endif
    guard
        let url = Bundle.module.url(forResource: name, withExtension: "md"),
        let contents = try? String(contentsOf: url, encoding: .utf8)
    else {
        fatalError("Failed to load bundled platform instructions \(name).md")
    }
    return contents
}

/// Resolves the bundled skill files from the compiled resources. The build
/// system flattens package resource directories into the bundle root, so
/// each bundled skill is a uniquely named `.md` file (e.g. `git-commit.md`);
/// two skills may not share a file name.
func bundledSkillFiles() -> [URL] {
    // The platform instruction files are also bundled .md files at the root,
    // but they are prompt blocks, not skills.
    var files = bundleMDURLs(subdirectory: nil)
        .filter { !$0.lastPathComponent.hasPrefix("platform_instructions_") }
    // Some toolchains preserve the source layout (skills/*.md) instead of
    // flattening; pick those up too.
    let nested = bundleMDURLs(subdirectory: "skills")
    if !nested.isEmpty {
        files.append(contentsOf: nested)
    }
    return files
}

/// The bundled `.md` resource URLs, as `[URL]`.
///
/// The corelibs implementation of
/// `Bundle.urls(forResourcesWithExtension:subdirectory:)` returns `[NSURL]?`
/// instead of `[URL]?` (swift-corelibs-foundation#5446), so the conversion is
/// spelled out explicitly there; on Apple platforms the call works as-is.
private func bundleMDURLs(subdirectory: String?) -> [URL] {
    guard let urls = Bundle.module.urls(forResourcesWithExtension: "md", subdirectory: subdirectory) else {
        return []
    }
    #if canImport(Darwin)
    return urls
    #else
    return urls.compactMap { url -> URL? in
        guard let path = url.path else { return nil }
        return URL(fileURLWithPath: path)
    }
    #endif
}
