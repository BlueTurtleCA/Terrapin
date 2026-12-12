//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// Agent.swift
//

import Foundation
import Helpers
import Logger
import Stores
import Tools

/// Drives the agentic execution loop: prompt the model, dispatch tool calls,
/// and repeat until the model produces a final answer.
public struct Agent: Sendable {
    private let llmClient: LLMClient
    private let toolRegistry: ToolRegistry
    private let sessionStore: SessionStore
    private let contextWindow: Int
    private let systemPromptTemplates: [ClientKind: String]
    private let platformInstructions: String
    private let skillCatalog: @Sendable (String) -> SkillCatalog
    private let promptCatalog: @Sendable (String) -> PromptCatalog
    private let logger: Loggable
    private let slotCount: Int
    private let networkMonitor: NetworkMonitor
    /// The server's explicit statement about the model's vision support
    /// (from /v1/models); nil when the server does not report it. When the
    /// server says no, the prompt stops advertising image reads.
    private let supportsVision: Bool?

    public init(
        llmClient: LLMClient,
        toolRegistry: ToolRegistry,
        sessionStore: SessionStore,
        contextWindow: Int,
        systemPromptTemplates: [ClientKind: String],
        platformInstructions: String = "",
        skillCatalog: @escaping @Sendable (String) -> SkillCatalog = { _ in SkillCatalog(skills: []) },
        promptCatalog: @escaping @Sendable (String) -> PromptCatalog = { _ in PromptCatalog(prompts: []) },
        logger: Loggable,
        slotCount: Int = 1,
        networkMonitor: NetworkMonitor = .shared,
        supportsVision: Bool? = nil
    ) {
        self.llmClient = llmClient
        self.toolRegistry = toolRegistry
        self.sessionStore = sessionStore
        self.contextWindow = contextWindow
        self.systemPromptTemplates = systemPromptTemplates
        self.platformInstructions = platformInstructions
        self.skillCatalog = skillCatalog
        self.promptCatalog = promptCatalog
        self.logger = logger
        self.slotCount = slotCount
        self.networkMonitor = networkMonitor
        self.supportsVision = supportsVision
    }

    /// Runs a full agent turn for `prompt` within `sessionId`.
    /// `supportsCompaction` reflects whether the client advertised the ACP
    /// `session.compaction` capability, which gates `compaction_update`
    /// notifications.
    public func run(
        prompt: String,
        sessionId: String,
        cwd: String,
        client: ClientKind,
        supportsCompaction: Bool,
        tools: [ToolDefinition],
        /// Session-scoped tool providers (per-session MCP clients, e.g. the
        /// Android Studio "ide-tools" bridge), layered onto the base
        /// registry for this turn only.
        sessionTools: [any ToolProvider] = [],
        /// Mailbox for `_session/steering` messages; `nil` when the client did
        /// not (or cannot) steer. Drained at each round boundary.
        steerInbox: SteerBox? = nil,
        onChunk: @escaping @Sendable (String) -> Void,
        onThought: @escaping @Sendable (String) -> Void,
        onSendJSON: @escaping @Sendable ([String: Any]) -> Void
    ) async {
        // /debug <file>: replay raw JSON objects from a file straight to the
        // client via sendJSON, bypassing the LLM entirely.
        if let debugPath = Self.debugFilePath(in: prompt) {
            await runDebugReplay(
                path: debugPath,
                cwd: cwd,
                sessionId: sessionId,
                onChunk: onChunk,
                onSendJSON: onSendJSON
            )
            return
        }

        // /compact: manually compact the session's history, bypassing the
        // token threshold, for sessions that are growing but not yet over
        // the limit.
        if Self.isCompactCommand(prompt) {
            await runManualCompaction(
                sessionId: sessionId,
                supportsCompaction: supportsCompaction,
                onChunk: onChunk,
                onSendJSON: onSendJSON
            )
            return
        }

        // Xcode keeps the placeholder plan updates emitted around tool calls
        // instead of the real update_plan tool: it needs a plan notification
        // to show artifacts, but never renders the plan itself. Every other
        // client gets the tool and the plan updates it produces.
        let tools = tools.filter {
            client != .xcode || $0.function.name != "update_plan"
        }

        // /prompt [name|list|off]: list, select, or clear the session's
        // custom system prompt, bypassing the LLM entirely.
        if let argument = Self.promptCommandArgument(in: prompt) {
            await runPromptCommand(
                argument: argument,
                sessionId: sessionId,
                cwd: cwd,
                client: client,
                terminalToolsAvailable: tools.contains { $0.function.name == "run_command" },
                onChunk: onChunk
            )
            return
        }

        // Check connectivity before building the prompt so a session that
        // starts offline gets the warning in its system prompt.
        let online = await networkMonitor.isOnline

        // Resolve the session's custom system prompt selection (/prompt).
        // The file is read fresh every turn so edits apply without a
        // restart; an unreadable selection falls back to the client default.
        var customTemplate: String?
        if let name = await sessionStore.customPrompt(for: sessionId) {
            let selected = promptCatalog(cwd).prompt(named: name)
            if let selected,
               let contents = try? String(contentsOfFile: selected.path, encoding: .utf8),
               !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                customTemplate = contents
            } else {
                logger.debug(
                    "Custom prompt '\(name)' could not be read; using the client default template"
                )
            }
        }

        var history = await sessionStore.getHistory(
            for: sessionId,
            defaultSystemPrompt: buildSystemPrompt(
                cwd: cwd,
                client: client,
                terminalToolsAvailable: tools.contains { $0.function.name == "run_command" },
                online: online,
                customTemplate: customTemplate
            )
        )

        // Seed the occupancy base from the last known size of the saved
        // history, so the first compaction check of a new turn decides on
        // server-measured tokens rather than the character estimate.
        var actualBaseTokens = await sessionStore.lastUsageTokens(for: sessionId)
        var actualBaseCount = history.count

        // Notify the model when the network state changed since the last
        // turn: web tools are useless while offline, and the model should
        // know when the connection comes back.
        let previousNetworkState = await sessionStore.networkState(for: sessionId)
        if let note = NetworkMonitor.transitionNote(online: online, previous: previousNetworkState) {
            history.append(ChatMessage(role: "user", content: note))
        }
        if previousNetworkState != online {
            await sessionStore.setNetworkState(online, for: sessionId)
        }

        // Record what we believe the context window to be so the persisted
        // session shows the basis for the compaction threshold.
        if await sessionStore.contextWindow(for: sessionId) != contextWindow {
            await sessionStore.setContextWindow(contextWindow, for: sessionId)
        }

        history.append(ChatMessage(role: "user", content: prompt))

        // Give the client an immediate context reading (best known
        // occupancy) so context meters show usage before the server's first
        // token report arrives.
        sendUsageUpdate(
            used: Self.bestKnownTokens(
                base: actualBaseTokens,
                baseCount: actualBaseCount,
                history: history
            ),
            sessionId: sessionId,
            onSendJSON: onSendJSON
        )

        // Pin this session to a stable server slot so the backend (llama.cpp)
        // can reuse its KV cache across turns and only process the delta.
        let slotId = Self.slotId(for: sessionId, count: slotCount)

        // The session's model and reasoning-level selections (set via
        // session/set_config_option), applied to every model call of the
        // turn. A legacy "off" selection (from before the level was renamed
        // to "none") is sent as the effort "none"; no selection sends no
        // reasoning parameter at all.
        let modelOverride = await sessionStore.selectedModel(for: sessionId)
        let reasoningEffort: String?
        if let level = await sessionStore.selectedReasoningLevel(for: sessionId) {
            reasoningEffort = level == "off" ? "none" : level
        } else {
            reasoningEffort = nil
        }

        // Session-scoped providers are layered onto the base registry for
        // this turn only (see ACPServer.handlePrompt).
        let turnRegistry = sessionTools.isEmpty
            ? toolRegistry
            : toolRegistry.combined(with: sessionTools)

        let maxTurns = 500
        var currentTurn = 0

        while currentTurn < maxTurns {
            // Stop promptly if the client sent session/cancel.
            if Task.isCancelled { break }

            currentTurn += 1

            // Deliver messages that arrived via _session/steering since the last
            // model call. Round boundary only: a user message must never split a
            // tool_call from its tool result (the OpenAI-compatible history format
            // requires every tool_call to be answered before new content).
            if let steered = steerInbox?.drain() {
                history.append(ChatMessage(role: "user", content: steered))
                logger.debug("Injected steered message into session \(sessionId)")
            }

            // Compact history if approaching context window limit, and tell
            // the client when it happens (it is otherwise invisible). When
            // the server has reported usage, decide on real token counts
            // (measured base plus estimated additions since), not the
            // character estimate alone.
            let compaction = ContextManager.compactHistory(
                history,
                maxTokens: contextWindow,
                knownTokens: actualBaseTokens.map {
                    Self.knownTokens(base: $0, baseCount: actualBaseCount, history: history)
                },
                planEntries: await sessionStore.currentPlan(for: sessionId)
            )
            let usagePercent = contextWindow > 0
                ? Double(compaction.tokensBefore) / Double(contextWindow) * 100
                : 0
            logger.debug(
                "Context: \(compaction.tokensBefore)/\(contextWindow) tokens (\(String(format: "%.1f", usagePercent))%) — session \(sessionId)"
            )
            history = compaction.messages
            if compaction.compacted {
                let evictedNote = compaction.toolResultsEvicted > 0
                    ? ", evicted \(compaction.toolResultsEvicted) stale tool results"
                    : ""
                logger.debug(
                    "Compacted history: removed \(compaction.messagesRemoved) messages\(evictedNote) (\(compaction.tokensBefore) -> \(compaction.tokensAfter) tokens) — session \(sessionId)"
                )
                // The measured base no longer matches the shrunk history;
                // adopt the post-compaction size as the new base.
                actualBaseTokens = compaction.tokensAfter
                actualBaseCount = history.count
                reportCompaction(
                    compaction,
                    sessionId: sessionId,
                    supportsCompaction: supportsCompaction,
                    onChunk: onChunk,
                    onSendJSON: onSendJSON
                )
            }

            let response: LLMResponse
            do {
                response = try await llmClient.complete(
                    messages: history,
                    tools: tools,
                    slotId: slotId,
                    model: modelOverride,
                    reasoningEffort: reasoningEffort,
                    onContent: { text in
                        onChunk(text)
                    },
                    onThought: { text in
                        onThought(text)
                    }
                )
            } catch is CancellationError {
                // session/cancel arrived mid-stream; stop quietly.
                break
            } catch LLMError.httpStatus(let code, let body) {
                let snippet = Self.snippet(body)
                logger.debug("AI Server \(code) error response: \(snippet)")
                let detail = snippet.isEmpty ? "HTTP \(code) (empty body)" : "HTTP \(code): \(snippet)"
                onChunk("⚠️ Error connecting to local AI server. (\(detail))")
                break
            } catch LLMError.serverError(let message) {
                logger.debug("AI Server error chunk: \(message)")
                onChunk("⚠️ AI server error: \(message)")
                break
            } catch LLMError.streamInterrupted {
                onChunk("⚠️ Connection to AI server dropped mid-response.")
                break
            } catch LLMError.badResponse {
                onChunk("⚠️ Failed to parse response from AI server.")
                break
            } catch {
                logger.debug("Agent turn failed: \(describeError(error))")
                onChunk("⚠️ Error during agent turn: \(describeError(error))")
                break
            }

            // The server just measured the prompt it received: adopt its
            // report as the base for the next compaction check. At this
            // point history is exactly what was sent.
            if let usage = response.usage {
                actualBaseTokens = usage.totalContextTokens
                actualBaseCount = history.count
                // The server just measured the context: report the exact
                // occupancy to the client.
                sendUsageUpdate(
                    used: usage.totalContextTokens,
                    sessionId: sessionId,
                    onSendJSON: onSendJSON
                )
            }

            // Check if model emitted tool calls
            if !response.toolCalls.isEmpty {
                // Record the assistant's tool_calls message in history FIRST,
                // including any reasoning so the prefix stays stable for reuse.
                history.append(
                    ChatMessage(
                        role: "assistant",
                        reasoning: response.reasoning,
                        toolCalls: response.toolCalls
                    )
                )
                
                // Xcode refuses to show artifacts unless a plan is enabled,
                // yet never renders the plan itself — so it gets a fixed
                // placeholder. Other clients track the real plan through the
                // update_plan tool instead.
                if client == .xcode {
                    onSendJSON([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sessionId,
                            "update": [
                                "sessionUpdate": "plan",
                                "entries": [
                                    [
                                        "content": "Enable artifacts",
                                        "status": "in_progress"
                                    ]
                                ]
                            ]
                        ]
                    ])
                }

                // Execute tools and append results back to chat history
                for call in response.toolCalls {
                    // Honor session/cancel between tool calls so the rest of
                    // the batch is skipped. A placeholder result keeps the
                    // history valid (every tool_call needs a tool message).
                    if Task.isCancelled {
                        history.append(
                            ChatMessage(
                                role: "tool",
                                content: "Cancelled by user before this tool ran.",
                                toolCallId: call.id,
                                name: call.function.name
                            )
                        )
                        continue
                    }

                    let result = await turnRegistry.execute(
                        name: call.function.name,
                        argsJSON: call.function.arguments,
                        cwd: cwd,
                        sessionId: sessionId,
                        sendJSON: onSendJSON
                    )
                    
                    var toolMessage = ChatMessage(
                        role: "tool",
                        content: result.text,
                        toolCallId: call.id,
                        name: call.function.name
                    )
                    // Image attachments (e.g. an image read by read_file) are
                    // attached to the tool message so a vision model can see them.
                    if let image = result.image {
                        toolMessage.images = [image]
                    }
                    history.append(toolMessage)
                }
                
                if client == .xcode {
                    onSendJSON([
                        "jsonrpc": "2.0",
                        "method": "session/update",
                        "params": [
                            "sessionId": sessionId,
                            "update": [
                                "sessionUpdate": "plan",
                                "entries": [
                                    [
                                        "content": "Enable artifacts",
                                        "status": "completed"
                                    ]
                                ]
                            ]
                        ]
                    ])
                }

                // The tool results grew the context; refresh the client's
                // reading with the best current estimate.
                sendUsageUpdate(
                    used: Self.bestKnownTokens(
                        base: actualBaseTokens,
                        baseCount: actualBaseCount,
                        history: history
                    ),
                    sessionId: sessionId,
                    onSendJSON: onSendJSON
                )

                // Loop back to send tool results to the AI server
                continue
            }

            // Final text response from LLM (already streamed via onContent)
            if let content = response.content, !content.isEmpty {
                history.append(
                    ChatMessage(
                        role: "assistant",
                        content: content,
                        reasoning: response.reasoning
                    )
                )
            }

            break
        }

        // Save updated history
        await sessionStore.saveHistory(history, for: sessionId)

        // Persist the occupancy so the next turn's first compaction check
        // starts from real numbers.
        if let base = actualBaseTokens {
            await sessionStore.setLastUsageTokens(
                Self.knownTokens(base: base, baseCount: actualBaseCount, history: history),
                for: sessionId
            )
        }
    }

    // MARK: - Compaction Reporting

    /// Notifies the client that history was compacted. Clients that
    /// advertised the ACP `session.compaction` capability get a structured
    /// `compaction_update` (stats in `_meta`) followed by a `usage_update`
    /// with the post-compaction context usage. Other clients get a one-line
    /// agent message, the fallback the spec sanctions.
    private func reportCompaction(
        _ compaction: ContextManager.CompactionResult,
        sessionId: String,
        supportsCompaction: Bool,
        onChunk: @escaping @Sendable (String) -> Void,
        onSendJSON: @escaping @Sendable ([String: Any]) -> Void
    ) {
        // Report message counts only: the token figures here mix a
        // server-measured "before" with a character-based "after" estimate,
        // which reads wildly off (2x or more) against the server's real
        // tokenizer count, so they are not worth showing to the user.
        let summary: String
        if compaction.messagesRemoved == 0, compaction.toolResultsEvicted > 0 {
            summary =
                "Context trimmed: evicted \(compaction.toolResultsEvicted) stale tool results to stay within the context window."
        } else if compaction.toolResultsEvicted > 0 {
            summary =
                "Compacted conversation: removed \(compaction.messagesRemoved) older messages and evicted \(compaction.toolResultsEvicted) stale tool results; kept the most recent \(compaction.messagesKept) messages."
        } else {
            summary =
                "Compacted conversation: removed \(compaction.messagesRemoved) older messages; kept the most recent \(compaction.messagesKept) messages."
        }

        guard supportsCompaction else {
            // Trailing newline: clients that render agent_message_chunk
            // inline (e.g. Android Studio) would otherwise start the model's
            // next message on the same line as this note.
            onChunk("ℹ️ \(summary)\n")
            return
        }

        // An eviction-only pass keeps every message, so there is no
        // compaction event to report; the usage update below is the whole
        // notification.
        if !compaction.evictionOnly {
            onSendJSON([
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": [
                    "sessionId": sessionId,
                    "update": [
                        "sessionUpdate": "compaction_update",
                        "compactionId": "cmp_\(UUID().uuidString)",
                        "status": "completed",
                        "summary": [
                            ["type": "text", "text": summary],
                        ],
                        "_meta": [
                            "messagesRemoved": compaction.messagesRemoved,
                            "messagesKept": compaction.messagesKept,
                            "tokensBefore": compaction.tokensBefore,
                            "tokensAfter": compaction.tokensAfter,
                            "toolResultsEvicted": compaction.toolResultsEvicted,
                        ],
                    ],
                ],
            ])
        }

        // Report the post-compaction context usage so clients with a context
        // meter can update. usage_update requires no client capability.
        onSendJSON([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionId,
                "update": [
                    "sessionUpdate": "usage_update",
                    "used": compaction.tokensAfter,
                    "size": contextWindow,
                ],
            ],
        ])
    }

    /// One-line, length-capped rendering of an error body for user-visible
    /// messages (the full body is logged via `logger.debug`).
    private static func snippet(_ body: String, limit: Int = 200) -> String {
        let flat = body
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit)) + "..."
    }

    /// Formats a token count for user display (e.g. 61204 -> "61.2k").
    private static func formatTokens(_ tokens: Int) -> String {
        guard tokens >= 1000 else { return "\(tokens)" }
        return String(format: "%.1fk", Double(tokens) / 1000)
    }

    /// Best-known token count for `history`: the server-measured base plus
    /// a character-based estimate of everything appended after it. Callers
    /// with no server measurement yet pass nil instead, falling back to
    /// estimating the whole history.
    private static func knownTokens(base: Int, baseCount: Int, history: [ChatMessage]) -> Int {
        let delta = history.count > baseCount
            ? ContextManager.estimateTokenCount(Array(history[baseCount...]))
            : 0
        return base + delta
    }

    /// Best-known context occupancy for `history`: the server-measured base
    /// plus a character estimate of what was appended since it, falling back
    /// to estimating the whole history when no server measurement exists yet.
    private static func bestKnownTokens(base: Int?, baseCount: Int, history: [ChatMessage]) -> Int {
        base.map { knownTokens(base: $0, baseCount: baseCount, history: history) }
            ?? ContextManager.estimateTokenCount(history)
    }

    /// Emits a `usage_update` session/update so clients can keep their
    /// context meters current (the stabilized ACP notification; it requires
    /// no client capability). Skipped when the context window is unknown.
    private func sendUsageUpdate(
        used: Int,
        sessionId: String,
        onSendJSON: @escaping @Sendable ([String: Any]) -> Void
    ) {
        guard contextWindow > 0 else { return }
        onSendJSON([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionId,
                "update": [
                    "sessionUpdate": "usage_update",
                    "used": used,
                    "size": contextWindow,
                ],
            ],
        ])
    }

    // MARK: - Manual Compaction

    /// Returns true when the prompt is the /compact command, which manually
    /// compacts the session's history regardless of the token threshold.
    private static func isCompactCommand(_ prompt: String) -> Bool {
        guard let last = prompt.split(whereSeparator: \.isNewline).last else { return false }
        return last.trimmingCharacters(in: .whitespacesAndNewlines) == "/compact"
    }

    /// Compacts the session's history on demand (/compact) and reports the
    /// outcome to the client. Unlike the automatic path, the token threshold
    /// is bypassed so a session that is growing but not yet over the limit
    /// can still be trimmed.
    private func runManualCompaction(
        sessionId: String,
        supportsCompaction: Bool,
        onChunk: @escaping @Sendable (String) -> Void,
        onSendJSON: @escaping @Sendable ([String: Any]) -> Void
    ) async {
        guard
            let history = await sessionStore.history(for: sessionId),
            !history.isEmpty
        else {
            onChunk("ℹ️ /compact: no conversation to compact yet.")
            return
        }

        let compaction = ContextManager.compactHistory(
            history,
            maxTokens: contextWindow,
            force: true,
            knownTokens: await sessionStore.lastUsageTokens(for: sessionId),
            planEntries: await sessionStore.currentPlan(for: sessionId)
        )
        logger.debug(
            "/compact: \(compaction.tokensBefore) estimated tokens, compacted=\(compaction.compacted), removed=\(compaction.messagesRemoved), evicted=\(compaction.toolResultsEvicted) — session \(sessionId)"
        )

        guard compaction.compacted else {
            onChunk(
                "ℹ️ /compact: only \(history.count) messages in the conversation; nothing to compact."
            )
            return
        }

        guard compaction.messagesRemoved > 0 || compaction.toolResultsEvicted > 0 else {
            onChunk(
                "ℹ️ /compact: the conversation already fits within the keep budget (\(Self.formatTokens(compaction.tokensAfter)) estimated tokens); nothing was dropped."
            )
            return
        }

        await sessionStore.saveHistory(compaction.messages, for: sessionId)

        // The history shrank; record the post-compaction occupancy so the
        // next turn does not start from the pre-compaction number.
        await sessionStore.setLastUsageTokens(compaction.tokensAfter, for: sessionId)

        reportCompaction(
            compaction,
            sessionId: sessionId,
            supportsCompaction: supportsCompaction,
            onChunk: onChunk,
            onSendJSON: onSendJSON
        )
    }

    // MARK: - Custom System Prompts

    /// Parses a `/prompt ...` command into its argument (empty for a bare
    /// `/prompt`), or nil when the prompt is not a /prompt command. Only the
    /// last line is considered, like /compact and /debug.
    private static func promptCommandArgument(in prompt: String) -> String? {
        guard let last = prompt.split(whereSeparator: \.isNewline).last else { return nil }
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == "/prompt" || trimmed.hasPrefix("/prompt ") else { return nil }
        return String(trimmed.dropFirst("/prompt".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs the /prompt command: lists the discovered prompts, selects one
    /// for the session, or clears the selection. The session's stored system
    /// message is swapped in place so the choice takes effect from the next
    /// turn without discarding the conversation. No LLM call is made.
    private func runPromptCommand(
        argument: String,
        sessionId: String,
        cwd: String,
        client: ClientKind,
        terminalToolsAvailable: Bool,
        onChunk: @escaping @Sendable (String) -> Void
    ) async {
        let catalog = promptCatalog(cwd)
        let online = await networkMonitor.isOnline

        func effectivePrompt(customTemplate: String?) -> String {
            buildSystemPrompt(
                cwd: cwd,
                client: client,
                terminalToolsAvailable: terminalToolsAvailable,
                online: online,
                customTemplate: customTemplate
            )
        }

        if argument.isEmpty || argument.lowercased() == "list" {
            if catalog.prompts.isEmpty {
                onChunk(
                    "ℹ️ /prompt: no custom prompts found. Add .md files to <project>/.terrapin/prompts or ~/.terrapin/prompts (names: lowercase letters, numbers, hyphens)."
                )
            } else {
                var lines = ["ℹ️ /prompt: available prompts (select with /prompt <name>, clear with /prompt off):"]
                for prompt in catalog.prompts {
                    lines.append("- \(prompt.name) — \(prompt.path)")
                }
                onChunk(lines.joined(separator: "\n"))
            }
            return
        }

        if argument.lowercased() == "off" || argument.lowercased() == "none" {
            guard await sessionStore.customPrompt(for: sessionId) != nil else {
                onChunk("ℹ️ /prompt: this session already uses the client default prompt.")
                return
            }
            await sessionStore.setCustomPrompt(nil, for: sessionId)
            await replaceSystemMessage(
                with: effectivePrompt(customTemplate: nil),
                sessionId: sessionId
            )
            onChunk("✅ /prompt: switched back to the client default prompt.")
            return
        }

        guard let selected = catalog.prompt(named: argument) else {
            let names = catalog.prompts.map(\.name).joined(separator: ", ")
            onChunk(
                names.isEmpty
                    ? "⚠️ /prompt: no custom prompts found. Add .md files to <project>/.terrapin/prompts or ~/.terrapin/prompts."
                    : "⚠️ /prompt: no prompt named '\(argument)'. Available: \(names)."
            )
            return
        }

        guard
            let contents = try? String(contentsOfFile: selected.path, encoding: .utf8),
            !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            onChunk("⚠️ /prompt: could not read \(selected.path).")
            return
        }

        await sessionStore.setCustomPrompt(selected.name, for: sessionId)
        await replaceSystemMessage(
            with: effectivePrompt(customTemplate: contents),
            sessionId: sessionId
        )
        onChunk("✅ /prompt: using custom prompt '\(selected.name)' (\(selected.path)).")
    }

    /// Replaces the leading system message of the session's history (or
    /// inserts one when the history has no system message), so a /prompt
    /// selection takes effect without discarding the conversation. Sessions
    /// with no stored history need no swap: the next turn's fallback prompt
    /// is built from the new selection.
    private func replaceSystemMessage(with contents: String, sessionId: String) async {
        guard var history = await sessionStore.history(for: sessionId), !history.isEmpty else {
            return
        }
        if history.first?.role == "system" {
            history[0] = ChatMessage(role: "system", content: contents)
        } else {
            history.insert(ChatMessage(role: "system", content: contents), at: 0)
        }
        await sessionStore.saveHistory(history, for: sessionId)
    }

    // MARK: - Debug Replay

    /// Recognises an absolute path in either POSIX/Unix or Windows form
    /// (drive letter or UNC root).
    private static func isAbsolutePath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        if path.hasPrefix("/") || path.hasPrefix("\\\\") { return true }
        let scalars = Array(path.unicodeScalars)
        guard scalars.count >= 2 else { return false }
        let first = scalars[0].value
        let isLetter = (first >= 65 && first <= 90) || (first >= 97 && first <= 122)
        return isLetter && scalars[1].value == 58
    }

    /// Parses a `/debug <file>` prompt into a file path, or nil when the
    /// prompt is not a debug command.
    private static func debugFilePath(in prompt: String) -> String? {
        let trimmed = prompt.split(whereSeparator: \.isNewline ).last!.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/debug") else { return nil }
        let path = trimmed
            .dropFirst("/debug".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }

    /// Reads `path`, splits its contents on `---` delimiters, and sends each
    /// JSON object to the client via `onSendJSON`. No LLM call is made and
    /// the session history is left untouched.
    private func runDebugReplay(
        path: String,
        cwd: String,
        sessionId: String,
        onChunk: @escaping @Sendable (String) -> Void,
        onSendJSON: @escaping @Sendable ([String: Any]) -> Void
    ) async {
        let filePath = Self.isAbsolutePath(path) ? path : cwd + "/" + path

        guard let contents = try? String(contentsOfFile: filePath, encoding: .utf8) else {
            logger.debug("/debug: could not read \(filePath)")
            onChunk("⚠️ /debug: could not read file: \(filePath)")
            return
        }

        let uuid = UUID().uuidString
        
        let chunks = contents
            .components(separatedBy: "---")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "[SessionId]", with: sessionId, options: .caseInsensitive)
                .replacingOccurrences(of: "[UUID]", with: uuid, options: .caseInsensitive) }
            .filter { !$0.isEmpty }

        guard !chunks.isEmpty else {
            onChunk("⚠️ /debug: no JSON objects found in \(filePath)")
            return
        }

        var sent = 0
        for (index, chunk) in chunks.enumerated() {
            guard
                let data = chunk.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                logger.debug("/debug: skipping invalid JSON at object #\(index + 1)")
                onChunk("⚠️ /debug: skipping invalid JSON at object #\(index + 1)")
                continue
            }
            logger.debug("/debug: sending object #\(index + 1) of \(chunks.count)")
            onSendJSON(object)
            sent += 1
        }

        onChunk("✅ /debug: sent \(sent) of \(chunks.count) JSON object(s) from \(filePath)")
    }

    // MARK: - Prompt Building

    private func buildSystemPrompt(
        cwd: String,
        client: ClientKind,
        terminalToolsAvailable: Bool,
        online: Bool,
        customTemplate: String? = nil
    ) -> String {
        var customInstructionsBlock = ""

        if let agentInstructions = loadWorkspaceInstructions(from: cwd) {
            customInstructionsBlock = """

                ### PROJECT-SPECIFIC INSTRUCTIONS (AGENTS.MD)
                \(agentInstructions)
                """
        }

        // Terminal tools are negotiated per client (clientCapabilities.terminal),
        // so only advertise them when the client actually supports them.
        let terminalToolsBlock = terminalToolsAvailable ? """
            ### TERMINAL & SHELL COMMANDS
            - You have terminal tools: run_command (one-shot: runs a command, waits for it to finish, and returns the exit status and output) plus terminal_create, terminal_output, terminal_wait_for_exit, terminal_kill, and terminal_release for long-running or background commands.
            - Prefer run_command for one-shot commands (git, swift, xcodebuild, scripts, ...). Use terminal_create with the other terminal tools when a command runs for a long time or you need to observe it while doing other work, and always terminal_release terminals you created when done.

            """ : ""

        // Web tools are useless on an offline machine; say so in the base
        // prompt for sessions that start while the network is down.
        let networkStatusBlock = online ? "" : """
            ### NETWORK STATUS
            The machine is currently offline. web_search and web_fetch will fail until the connection is restored. Do not attempt web tools; rely on local files and your existing knowledge, and let the user know the network is down.

            """

        // read_file can return images only when the model can see them, so
        // the native-tools line tracks the server's vision flag.
        let nativeToolsBlock = supportsVision == false ? """
            - You have seven primary native ACP tools available: read_file (for reading text files from disk), write_file (writing a file to disk), edit_file (editing part of a file), grep_file (searching workspace files), list_directory (listing directory contents), move_file (moving or renaming a file), and delete_file (deleting a file).
            """ : """
            - You have seven primary native ACP tools available: read_file (for reading from disk—text files come back as text, and image files such as PNG, JPEG, GIF, WebP, TIFF, BMP, or HEIC come back as images you can see), write_file (writing a file to disk), edit_file (editing part of a file), grep_file (searching workspace files), list_directory (listing directory contents), move_file (moving or renaming a file), and delete_file (deleting a file).
            """

        // Tell the model up front when it cannot see images, so it does not
        // attempt image reads that will be refused.
        let visionStatusBlock = supportsVision == false ? """
            ### VISION STATUS
            The current model does not support vision. read_file cannot read image files (PNG, JPEG, GIF, WebP, TIFF, BMP, HEIC) and will refuse them; rely on text files and other tools for anything that would otherwise need to see an image.

            """ : ""

        // Skills use progressive disclosure: only the catalog (name +
        // description) goes into the prompt; the model loads the full
        // instructions on demand via the use_skill tool.
        let skillsBlock = skillCatalog(cwd).promptBlock()

        // A /prompt selection replaces the bundled client template; the
        // custom file is still run through the same placeholder substitution.
        let template: String
        if let customTemplate {
            template = customTemplate
        } else {
            template =
                systemPromptTemplates[client]
                ?? systemPromptTemplates[.generic(name: "unknown")]
                ?? ""
        }

        return template
            .replacingOccurrences(of: "{{CWD}}", with: cwd)
            .replacingOccurrences(of: "{{PLATFORM_INSTRUCTIONS}}", with: platformInstructions)
            .replacingOccurrences(of: "{{TERMINAL_TOOLS}}", with: terminalToolsBlock)
            .replacingOccurrences(of: "{{NATIVE_TOOLS}}", with: nativeToolsBlock)
            .replacingOccurrences(of: "{{NETWORK_STATUS}}", with: networkStatusBlock)
            .replacingOccurrences(of: "{{VISION_STATUS}}", with: visionStatusBlock)
            .replacingOccurrences(of: "{{SKILLS}}", with: skillsBlock)
            .replacingOccurrences(of: "{{CUSTOM_INSTRUCTIONS}}", with: customInstructionsBlock)
    }

    // MARK: - Slot Mapping

    /// Maps a session to a stable server slot in `0..<count` using FNV-1a, so
    /// the same session always hits the same slot (and its cached context)
    /// across turns and process restarts. Returns `nil` when no slots are
    /// configured, letting the server pick one.
    private static func slotId(for sessionId: String, count: Int) -> Int? {
        guard count >= 1 else { return nil }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in sessionId.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return Int(hash % UInt64(count))
    }
}

// MARK: - Workspace Instructions

/// Loads project-specific instructions from an AGENTS.md file in `cwd`.
func loadWorkspaceInstructions(from cwd: String) -> String? {
    // Find the instructions file case-insensitively (agents.md, AGENTS.md, aGents.md, ...)
    guard let agentFileURL = findFile(named: "agents", extension: "md", in: cwd),
        let contents = try? String(contentsOf: agentFileURL, encoding: .utf8),
        !contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else {
        return nil
    }

    return contents.trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Resolves a file in `directory` whose name and extension match case-insensitively.
func findFile(
    named name: String,
    extension ext: String,
    in directory: String
) -> URL? {
    let dirURL = URL(filePath: directory)
    guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }

    for entry in entries {
        // Compare the name and extension parts separately so that any casing works,
        // while still excluding directories that happen to share the file's name.
        let fileName = (entry as NSString).deletingPathExtension.lowercased()
        let fileExt = (entry as NSString).pathExtension.lowercased()
        guard fileName == name.lowercased(), fileExt == ext.lowercased() else { continue }

        let url = dirURL.appendingPathComponent(entry)
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            !isDirectory.boolValue
        {
            return url
        }
    }
    return nil
}
