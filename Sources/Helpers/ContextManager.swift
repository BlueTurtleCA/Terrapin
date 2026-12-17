//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ContextResolver.swift
//

import Foundation
import Stores

public struct ContextManager {

    /// The token cost assumed for each attached image. The images the agent
    /// sends have a longest edge of at most 1568px, which vision tokenizers
    /// render as a small grid of tiles (typically around a thousand tokens).
    public static let imageTokenEstimate = 1200

    /// The user message that opens a compaction notice pair. Kept as a
    /// constant so later compactions can locate prior notices and place the
    /// new one after them.
    public static let compactionNotice =
        "System Note: Older conversation turns were compacted to stay within the context window limit."

    /// The assistant reply that closes a compaction notice pair.
    public static let compactionAcknowledgement =
        "Understood. I will continue focusing on your latest commands using the existing workspace state."

    /// Estimates token count for a message list (approx. 1 token = 3.5
    /// characters for text, plus a fixed cost per attached image).
    public static func estimateTokenCount(_ history: [ChatMessage]) -> Int {
        var totalChars = 0
        var imageTokens = 0
        for msg in history {
            totalChars += msg.content?.count ?? 0
            totalChars += msg.reasoning?.count ?? 0
            imageTokens += (msg.images?.count ?? 0) * imageTokenEstimate
            if let toolCalls = msg.toolCalls {
                for call in toolCalls {
                    totalChars +=
                        call.function.name.count + call.function.arguments.count
                }
            }
        }
        return Int(Double(totalChars) / 3.5) + imageTokens
    }

    /// The outcome of a history compaction: the compacted message list plus
    /// stats describing what was dropped, for reporting to the client.
    public struct CompactionResult: Sendable {
        /// The history to use going forward (identical to the input when
        /// `compacted` is false).
        public let messages: [ChatMessage]
        /// Whether any original messages were dropped.
        public let compacted: Bool
        /// Number of original messages that were removed.
        public let messagesRemoved: Int
        /// Number of recent original messages kept in the window.
        public let messagesKept: Int
        /// Estimated token count of the history before compaction.
        public let tokensBefore: Int
        /// Estimated token count of the history after compaction.
        public let tokensAfter: Int
        /// Number of tool results whose content was replaced by an eviction
        /// marker. Their messages stay in the history; only the (stale)
        /// output text is dropped.
        public let toolResultsEvicted: Int
        /// True when this result came from tool-result eviction alone: no
        /// messages were dropped and no notice pair was inserted.
        public let evictionOnly: Bool
    }

    /// Safely truncates middle messages when token limit is approached.
    /// `knownTokens` is the caller's best-known actual token count for
    /// `history` (server-measured occupancy plus estimated additions since);
    /// when provided it replaces the character-based estimate for the
    /// threshold decision.
    ///
    /// Compaction runs in two passes. The first replaces the content of old
    /// tool results (outside the recent keep window) with an eviction marker,
    /// which usually brings the history back under the limit without dropping
    /// any message. Only when that is not enough does the second pass remove
    /// middle messages, keeping a head block — the system message, the first
    /// user message (the original request), and any compaction notices that
    /// directly follow it — so the reason for the conversation survives.
    /// `planEntries` is the session's current working plan (from the
    /// `update_plan` tool): when provided, it is re-inserted after the
    /// compaction notice so the model keeps working from it, replacing any
    /// stale rendered copy in the recent window.
    public static func compactHistory(
        _ history: [ChatMessage],
        maxTokens: Int = 16384,  // Set to your model's context size (e.g. 8192, 16384, 32768)
        targetBudgetRatio: Double = 0.90,  // Compact when usage exceeds 90% of max context
        evictionTargetRatio: Double = 0.60,  // Evict tool results until under 60% of max context
        force: Bool = false,  // Bypass the token threshold (manual /compact)
        knownTokens: Int? = nil,
        planEntries: [PlanEntry]? = nil
    ) -> CompactionResult {
        let currentTokens = knownTokens ?? estimateTokenCount(history)
        let tokenLimit = Int(Double(maxTokens) * targetBudgetRatio)

        // Return untouched if within context budget. A forced compaction
        // bypasses the token threshold but still needs more than four
        // messages, since the recent window would keep everything else.
        guard history.count > 4, force || currentTokens > tokenLimit else {
            return CompactionResult(
                messages: history,
                compacted: false,
                messagesRemoved: 0,
                messagesKept: history.count,
                tokensBefore: currentTokens,
                tokensAfter: currentTokens,
                toolResultsEvicted: 0,
                evictionOnly: false
            )
        }

        // Pass 1: evict old tool results. Tool output is the cheapest context
        // to sacrifice — the workspace on disk still holds the answer — and
        // evicting it usually avoids dropping conversation turns entirely.
        // Results inside the recent keep window are left alone: that window
        // is kept verbatim, so evicting there would be pure loss.
        let evictionTarget = Int(Double(maxTokens) * evictionTargetRatio)
        let keepStart = recentWindowStart(in: history, maxTokens: maxTokens)
        var working = history
        var evictedCount = 0
        var evictedTokens = 0
        var bestTokens = currentTokens
        var index = 0
        while index < keepStart, bestTokens > evictionTarget {
            let message = working[index]
            if message.role == "tool",
                message.content != nil,
                !isEvictedToolResult(message)
            {
                var evicted = message
                let before = estimateTokenCount([message])
                evicted.content = evictionMarker(for: message.name)
                evicted.images = nil
                let after = estimateTokenCount([evicted])
                working[index] = evicted
                evictedTokens += before - after
                bestTokens -= before - after
                evictedCount += 1
            }
            index += 1
        }

        // Eviction alone was enough: keep the whole conversation, markers and
        // all, and stop before the destructive pass. A forced compaction with
        // nothing to evict still falls through to the structural pass, so
        // /compact on a small history keeps its existing behavior.
        guard bestTokens > tokenLimit || (force && evictedCount == 0) else {
            return CompactionResult(
                messages: working,
                compacted: evictedCount > 0,
                messagesRemoved: 0,
                messagesKept: working.count,
                tokensBefore: currentTokens,
                tokensAfter: currentTokens - evictedTokens,
                toolResultsEvicted: evictedCount,
                evictionOnly: true
            )
        }

        // Pass 2: structural compaction. Build the head block: the leading
        // system message (if any), the first user message that is not itself
        // a compaction notice (the original request), and any compaction
        // notice messages that directly follow it, so prior notices stay in
        // place and the new one is inserted after the last one.
        var head: [ChatMessage] = []
        var headIndices: Set<Int> = []
        var headIndex = 0
        if working.first?.role == "system" {
            head.append(working[0])
            headIndices.insert(0)
            headIndex = 1
        }
        if let firstUser = working[headIndex...].firstIndex(
            where: { $0.role == "user" && $0.content != compactionNotice }
        ) {
            head.append(working[firstUser])
            headIndices.insert(firstUser)
            headIndex = firstUser + 1
            while headIndex < working.count, isCompactionNotice(working[headIndex]) {
                head.append(working[headIndex])
                headIndices.insert(headIndex)
                headIndex += 1
            }
        }

        // The recent window: the newest messages that fit the keep budget,
        // with orphaned tool responses stripped so no tool message leads
        // without its call. Messages already kept in the head block are not
        // duplicated into the window.
        let windowStart = recentWindowStart(in: working, maxTokens: maxTokens)
        var recent: [(index: Int, message: ChatMessage)] = Array(
            working[windowStart...].enumerated()
        ).map { (windowStart + $0.offset, $0.element) }
        while let first = recent.first, first.message.role == "tool" {
            recent.removeFirst()
        }
        // A stale rendered plan in the window is replaced by the current one
        // below, not kept alongside it.
        let plan = planEntries?.isEmpty == false ? planEntries : nil
        let recentMessages = recent
            .filter { !headIndices.contains($0.index) }
            .filter { plan == nil || !isRenderedPlan($0.message) }
            .map { $0.message }

        var compacted = head
        compacted.append(ChatMessage(role: "user", content: compactionNotice))
        compacted.append(ChatMessage(role: "assistant", content: compactionAcknowledgement))
        if let plan {
            compacted.append(renderedPlanMessage(plan))
        }
        compacted.append(contentsOf: recentMessages)

        // Count the original messages that survived: the recent window, plus
        // the head block (disjoint from the window by construction).
        let retained = recentMessages.count + head.count

        return CompactionResult(
            messages: compacted,
            compacted: true,
            messagesRemoved: working.count - retained,
            messagesKept: recentMessages.count,
            tokensBefore: currentTokens,
            tokensAfter: estimateTokenCount(compacted),
            toolResultsEvicted: evictedCount,
            evictionOnly: false
        )
    }

    /// The index at which the recent keep window starts: the newest messages
    /// that fit within 50% of `maxTokens`, the last message always included
    /// even when it alone exceeds the budget.
    private static func recentWindowStart(in history: [ChatMessage], maxTokens: Int) -> Int {
        let keepBudget = Int(Double(maxTokens) * 0.50)
        var usedTokens = 0
        var index = history.count - 1
        while index >= 0 {
            let messageTokens = estimateTokenCount([history[index]])
            if index != history.count - 1, usedTokens + messageTokens > keepBudget {
                break
            }
            usedTokens += messageTokens
            index -= 1
        }
        return index + 1
    }

    /// True for either half of a compaction notice pair, used to locate
    /// prior notices when rebuilding the head block.
    private static func isCompactionNotice(_ message: ChatMessage) -> Bool {
        (message.role == "user" && message.content == compactionNotice)
            || (message.role == "assistant" && message.content == compactionAcknowledgement)
    }

    /// The replacement content for an evicted tool result. The tool's name
    /// stays in the message's `name` field and its call stays in the
    /// assistant message, so the model still knows that the tool ran.
    static func evictionMarker(for name: String?) -> String {
        "[Tool output\(name.map { " for \($0)" } ?? "") evicted from context; re-run the tool or read the file if you need the result.]"
    }

    /// True when a tool message's content is already an eviction marker, so
    /// repeated compaction passes don't "evict" it again.
    private static func isEvictedToolResult(_ message: ChatMessage) -> Bool {
        message.content == evictionMarker(for: message.name)
    }

    /// The header of the re-injected plan message. A user message carrying
    /// this header is a rendered plan from an earlier compaction.
    static let planMessageHeader = "Current plan (maintained with the update_plan tool):"

    /// Renders the session's current plan as the message compaction inserts
    /// after the notice pair, so the model keeps working from it.
    static func renderedPlanMessage(_ entries: [PlanEntry]) -> ChatMessage {
        let lines = entries.map { "- [\($0.status)] \($0.content)" }
        return ChatMessage(
            role: "user",
            content: planMessageHeader + "\n" + lines.joined(separator: "\n")
        )
    }

    private static func isRenderedPlan(_ message: ChatMessage) -> Bool {
        message.role == "user" && message.content?.hasPrefix(planMessageHeader) == true
    }

    /// What the AI server reports about the loaded model (from its
    /// `/v1/models` endpoint), when it reports anything.
    public struct ModelInfo: Sendable {
        /// The server's reported context window, when it exposes one.
        public let contextWindow: Int?
        /// The server's explicit statement about the model's vision support
        /// (e.g. Splash's `"vision"` flag or an `"input_modalities"` list).
        /// Nil when the server does not report it.
        public let supportsVision: Bool?
        /// The reasoning efforts the model itself reports (Splash's
        /// `"reasoning"` object's `"efforts"` list, without "none"). Nil
        /// when the server does not report them.
        public let reasoningEfforts: [String]?

        public init(contextWindow: Int?, supportsVision: Bool?, reasoningEfforts: [String]? = nil) {
            self.contextWindow = contextWindow
            self.supportsVision = supportsVision
            self.reasoningEfforts = reasoningEfforts
        }
    }

    /// Queries the AI server's endpoints to retrieve what the loaded model
    /// reports (context window and, when the server says, vision support).
    public static func resolveModelInfo(
        _ endpoint: String
    ) async -> ModelInfo {
        await resolveModelInfo(endpoint) { url in
            let response = try await HTTP.send(
                method: "GET",
                url: url,
                headers: ["Accept": "application/json"],
                timeout: 10
            )
            return try await HTTP.bodyData(of: response, maxBytes: 2_000_000)
        }
    }

    /// The model ids the AI server lists at its `/v1/models` endpoint, in
    /// the server's order (empty when the endpoint is missing or unreadable).
    /// Used to offer a model selector to ACP clients.
    public static func availableModels(_ endpoint: String) async -> [String] {
        await availableModels(endpoint) { url in
            let response = try await HTTP.send(
                method: "GET",
                url: url,
                headers: ["Accept": "application/json"],
                timeout: 10
            )
            return try await HTTP.bodyData(of: response, maxBytes: 2_000_000)
        }
    }

    /// Testable variant of ``availableModels(_:)`` with an injectable fetcher.
    static func availableModels(
        _ endpoint: String,
        fetch: @Sendable (URL) async throws -> Data
    ) async -> [String] {
        let candidateURLs = [
            "\(endpoint)/api/v1/models",
            "\(endpoint)/v1/models",
        ].compactMap { URL(string: $0) }

        for url in candidateURLs {
            guard let data = try? await fetch(url),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let models = json["data"] as? [[String: Any]]
            else {
                continue
            }
            let ids = models.compactMap { $0["id"] as? String }
            if !ids.isEmpty {
                return ids
            }
        }
        return []
    }

    /// Testable variant of ``resolveModelInfo(_:)`` with an injectable fetcher.
    static func resolveModelInfo(
        _ endpoint: String,
        fetch: @Sendable (URL) async throws -> Data
    ) async -> ModelInfo {
        let candidateURLs = [
            "\(endpoint)/api/v1/models",
            "\(endpoint)/v1/models",
        ].compactMap { URL(string: $0) }

        // The context window may come from a later URL when the first answer
        // lacks it (the original resolveContextWindow behavior); the vision
        // and reasoning flags are taken from the first response that
        // identifies the model.
        var vision: Bool?
        var efforts: [String]?
        for url in candidateURLs {
            guard let data = try? await fetch(url),
                let json = try? JSONSerialization.jsonObject(with: data)
                    as? [String: Any],
                let models = json["data"] as? [[String: Any]],
                let activeModel = models.first(where: {
                    ($0["state"] as? String) == "loaded"
                }) ?? models.first
            else {
                continue
            }

            if vision == nil {
                vision = Self.supportsVision(of: activeModel)
            }
            if efforts == nil {
                efforts = Self.reasoningEfforts(of: activeModel)
            }

            if let ctx = Self.contextWindow(of: activeModel) {
                return ModelInfo(
                    contextWindow: ctx, supportsVision: vision, reasoningEfforts: efforts
                )
            }
        }

        // Conservative fallback if metadata is unavailable
        return ModelInfo(contextWindow: nil, supportsVision: vision, reasoningEfforts: efforts)
    }

    /// Queries the AI server's endpoints to retrieve the loaded model's context window
    public static func resolveContextWindow(
        _ endpoint: String
    ) async -> Int {
        (await resolveModelInfo(endpoint)).contextWindow ?? 16384
    }

    /// Testable variant of ``resolveContextWindow(_:)`` with an injectable fetcher.
    static func resolveContextWindow(
        _ endpoint: String,
        fetch: @Sendable (URL) async throws -> Data
    ) async -> Int {
        (await resolveModelInfo(endpoint, fetch: fetch)).contextWindow ?? 16384
    }

    /// The context window a model entry reports, checking the key variants
    /// different servers use.
    private static func contextWindow(of model: [String: Any]) -> Int? {
        // llama.cpp reports the context length inside a "meta" object, and
        // the exact key varies by version:
        //   new: data[0].meta.n_ctx
        //   old: data[0].meta.model_info.context_length
        // Check "meta" first so we don't silently fall back to 16384 (which
        // would make compaction fire every turn and destroy KV prefix reuse).
        if let meta = model["meta"] as? [String: Any] {
            if let ctxLen = meta["n_ctx"] as? Int {
                return ctxLen
            }
            if let modelInfo = meta["model_info"] as? [String: Any],
                let ctxLen = modelInfo["context_length"] as? Int
            {
                return ctxLen
            }
            if let ctxLen = meta["context_length"] as? Int {
                return ctxLen
            }
        }

        // 1. Some servers expose model_info at the top level
        if let modelInfo = model["model_info"] as? [String: Any],
            let ctxLen = modelInfo["context_length"] as? Int
        {
            return ctxLen
        }

        // 2. Check active instance config (v1 REST API)
        if let instances = model["loaded_instances"] as? [[String: Any]],
            let config = instances.first?["config"] as? [String: Any],
            let ctxLen = config["context_length"] as? Int
        {
            return ctxLen
        }

        // 3. Check standard fallback property. This is the *loaded* context
        // length, so it wins over "max_context_length": llama.cpp's props
        // use it for the loaded window, but Unsloth Studio's /v1/models
        // entry reports the model's native RoPE ceiling there instead
        // (e.g. 1048576 for a 145k-configured Qwen GGUF).
        if let ctxLen = model["context_length"] as? Int {
            return ctxLen
        }

        // 4. Last resort: "max_context_length" (old llama.cpp props)
        return model["max_context_length"] as? Int
    }

    /// Whether a model entry says the model can accept images. Most
    /// OpenAI-compatible servers (llama.cpp, LM Studio, ...) don't report it
    /// at all — that is the `nil` case; only servers that state it explicitly
    /// (e.g. Splash's `"vision"` flag, or an `"input_modalities"` list)
    /// change the answer.
    private static func supportsVision(of model: [String: Any]) -> Bool? {
        if let vision = model["vision"] as? Bool {
            return vision
        }
        if let modalities = model["input_modalities"] as? [String] {
            return modalities.contains("image")
        }
        return nil
    }

    /// The reasoning efforts a model entry says the model itself offers,
    /// from Splash's `"reasoning"` object's `"efforts"` list (which names
    /// the efforts besides none that the model's template renders
    /// distinctly). Nil where the server does not report it, so callers can
    /// tell "the model states none" from "the model says nothing".
    private static func reasoningEfforts(of model: [String: Any]) -> [String]? {
        guard let reasoning = model["reasoning"] as? [String: Any],
            let efforts = reasoning["efforts"] as? [String]
        else {
            return nil
        }
        return efforts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
