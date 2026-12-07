//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// OpenAICompatibleClient.swift
//

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Helpers
import Logger
import Stores

/// Client for any local AI server that speaks the OpenAI-compatible
/// `/v1/chat/completions` dialect (mlx server, llama.cpp, LM Studio, ...).
/// Uses SSE streaming so answer and thinking tokens are delivered as they
/// are generated, keeping long turns alive and visible.
public struct OpenAICompatibleClient: LLMClient {
    /// Transport seam: everything the client does over the network funnels
    /// through this closure. Production callers use the default; tests stub it
    /// with fabricated responses so no real connection is ever opened.
    typealias Transport = @Sendable (URLRequest) async throws -> HTTPResponse

    private let endpoint: URL
    private let model: String
    private let debugLog: Bool
    private let debugLogDirectory: URL?
    /// Optional sink for request/response diagnostics. When nil, the client
    /// stays silent (tests). Production wiring passes the OS logger, which on
    /// Windows writes to stderr.
    private let logger: Loggable?
    private let transport: Transport

    // Global sequence so consecutive calls get consecutive, diffable filenames.
    // Shared across instances (there is one in practice) and kept off the
    // struct's value storage so the type stays Sendable.
    private static let debugLogLock = NSLock()
    // Access is guarded by debugLogLock; marked unsafe to opt out of the
    // global-mutable-state check.
    private static nonisolated(unsafe) var debugLogCounter = 0

    // Fires only if NO bytes (including thinking tokens) arrive for the
    // window — active thinking turns and slow-but-steady streams are never
    // cut by it (see the read loop below).
    private static let idleTimeout: TimeInterval = 300

    public init(
        endpoint: URL,
        model: String = "default",
        debugLog: Bool = false,
        logger: Loggable? = nil
    ) {
        // Dedicated session — no shared cache (Apple platforms; on Linux
        // HTTP.send derives a fresh per-call session from this configuration;
        // on Windows the session is unused — the WinHTTP transport opens its
        // own handles per request). The watchdog in HTTP.send bounds connect +
        // response head; the body is not cut by it — the client-side idle
        // watchdog is the real bound.
        let session = URLSession(configuration: .ephemeral)
        let timeout: TimeInterval = 300
        self.init(endpoint: endpoint, model: model, debugLog: debugLog, logger: logger) { request in
            try await HTTP.send(request: request, timeout: timeout, session: session)
        }
    }

    init(
        endpoint: URL,
        model: String = "default",
        debugLog: Bool = false,
        logger: Loggable? = nil,
        transport: @escaping Transport
    ) {
        self.endpoint = endpoint
        self.model = model
        self.debugLog = debugLog
        self.debugLogDirectory = debugLog ? TerrapinPaths.logsDirectory : nil
        self.logger = logger
        self.transport = transport
    }

    public func complete(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        slotId: Int?,
        model: String?,
        reasoningEffort: String?,
        onContent: @escaping @Sendable (String) -> Void,
        onThought: @escaping @Sendable (String) -> Void
    ) async throws -> LLMResponse {
        // The session's selection wins over the configured default.
        let effectiveModel = model ?? self.model
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encodedBody = try encoder.encode(
            ChatCompletionRequest(
                model: effectiveModel,
                messages: messages,
                tools: tools,
                slotId: slotId,
                reasoningEffort: reasoningEffort
            )
        )
        request.httpBody = encodedBody

        if debugLog, let directory = debugLogDirectory {
            Self.writeDebugLog(encodedBody, to: directory)
        }

        logger?.debug(
            "LLM request -> POST \(endpoint.absoluteString) | model=\(effectiveModel)"
                + (slotId.map { " slot_id=\($0)" } ?? "")
                + (reasoningEffort.map { " reasoning_effort=\($0)" } ?? "")
                + " | body=\(encodedBody.count) bytes messages=\(messages.count) tools=\(tools.count)"
        )

        let started = Date()
        let response: HTTPResponse
        do {
            response = try await transport(request)
        } catch is CancellationError {
            // Task was cancelled (session/cancel); surface it as such so the
            // agent stops quietly instead of reporting a dropped connection.
            throw CancellationError()
        } catch {
            logger?.debug(
                "LLM request failed before response (after \(Self.format(Date().timeIntervalSince(started)))): \(describeError(error))"
            )
            throw error
        }

        let headElapsed = Date().timeIntervalSince(started)

        if !(200...299).contains(response.status) {
            logger?.debug("LLM error response: HTTP \(response.status) after \(Self.format(headElapsed))")
            var body = ""
            do {
                let data = try await HTTP.bodyData(of: response, maxBytes: 64_000)
                body = String(decoding: data, as: UTF8.self)
            } catch {
                logger?.debug("LLM error body was unreadable: \(describeError(error))")
            }
            logger?.debug("LLM error response body: \(Self.oneLine(body, limit: 2_000))")
            throw LLMError.httpStatus(response.status, body: body)
        }

        logger?.debug("LLM response head: HTTP \(response.status) (\(Self.format(headElapsed)))")

        var content = ""
        var reasoning = ""
        var usage: LLMUsage?
        var toolCallFragments: [Int: AccumulatedToolCall] = [:]
        /// Set when the server ends the stream with an `{"error": {...}}`
        /// chunk. The turn must fail with this instead of returning a partial
        /// or empty response that looks like a final answer.
        var serverError: String?

        // Split the byte stream into lines, tolerating chunks that
        // arrive mid-line.
        var lineBuffer = Data()
        func processLine(_ line: String) {
            guard let chunk = Self.parseChunk(from: line) else { return }

            // Servers that support stream_options.include_usage send the
            // token counts in the final chunk, after the last delta.
            if let chunkUsage = chunk.usage {
                usage = LLMUsage(
                    promptTokens: chunkUsage.promptTokens ?? 0,
                    completionTokens: chunkUsage.completionTokens ?? 0,
                    cachedTokens: chunkUsage.promptTokensDetails?.cachedTokens
                )
            }

            // A server-reported error (e.g. `{"error":{"code":"request_timeout"}}`)
            // is raised after the read loop ends.
            if let error = chunk.error, serverError == nil {
                serverError = Self.formatServerError(error) ?? "server reported an error (no details)"
                logger?.debug("LLM error chunk: \(serverError!)")
            }

            guard let delta = chunk.choices?.first?.delta else { return }

            if let text = delta.content, !text.isEmpty {
                content += text
                onContent(text)
            }

            // Servers vary on the thinking key: mlx_lm/OpenAI use
            // "reasoning_content", some use "reasoning".
            if let thought = delta.reasoningContent ?? delta.reasoning,
                !thought.isEmpty
            {
                reasoning += thought
                onThought(thought)
            }

            for fragment in delta.toolCalls ?? [] {
                let index = fragment.index ?? 0
                var accumulated = toolCallFragments[index] ?? AccumulatedToolCall()
                if let id = fragment.id { accumulated.id = id }
                if let name = fragment.function?.name {
                    accumulated.name += name
                }
                if let args = fragment.function?.arguments {
                    accumulated.arguments += args
                }
                toolCallFragments[index] = accumulated
            }
        }

        do {
            let box = ChunkIteratorBox(response.body.makeAsyncIterator())
            while true {
                // One chunk at a time, racing the iterator against the idle
                // watchdog: the watchdog fires only when NO bytes arrive for
                // `idleTimeout` seconds — active thinking turns are never cut.
                let chunk = try await nextChunk(from: box, idleTimeout: Self.idleTimeout)
                guard let chunk else { break }
                lineBuffer.append(chunk)
                while let newline = lineBuffer.firstIndex(of: 0x0A) {
                    var lineData = lineBuffer[lineBuffer.startIndex..<newline]
                    if lineData.last == 0x0D {
                        lineData = lineData.dropLast()
                    }
                    let line = String(decoding: lineData, as: UTF8.self)
                    lineBuffer.removeSubrange(lineBuffer.startIndex...newline)
                    processLine(line)
                }
                if Task.isCancelled {
                    throw CancellationError()
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger?.debug("LLM stream interrupted: \(describeError(error))")
            throw LLMError.streamInterrupted
        }

        // Feed any final line that arrived without a trailing newline.
        if !lineBuffer.isEmpty {
            var lineData = lineBuffer
            if lineData.last == 0x0D {
                lineData.removeLast()
            }
            processLine(String(decoding: lineData, as: UTF8.self))
        }

        if Task.isCancelled {
            throw CancellationError()
        }

        // A server-reported error chunk (e.g. `request_timeout`) is
        // authoritative: fail the turn instead of returning a partial or
        // empty response that looks like a final answer.
        if let serverError {
            logger?.debug("LLM turn failed: \(serverError)")
            throw LLMError.serverError(message: serverError)
        }

        let toolCalls = toolCallFragments.keys.sorted().compactMap { index -> ToolCall? in
            guard let fragment = toolCallFragments[index], !fragment.name.isEmpty else {
                return nil
            }
            return ToolCall(
                id: fragment.id.isEmpty ? "call_\(index)" : fragment.id,
                function: FunctionCall(
                    name: fragment.name,
                    arguments: fragment.arguments
                )
            )
        }

        guard !content.isEmpty || !toolCalls.isEmpty || !reasoning.isEmpty else {
            logger?.debug("LLM response was empty (no content, no tool calls, no reasoning)")
            throw LLMError.badResponse
        }

        logger?.debug(
            "LLM turn complete: \(content.count) chars, \(toolCallFragments.count) tool calls, elapsed \(Self.format(Date().timeIntervalSince(started)))"
        )

        return LLMResponse(
            content: content.isEmpty ? nil : content,
            reasoning: reasoning.isEmpty ? nil : reasoning,
            toolCalls: toolCalls,
            usage: usage
        )
    }

    // MARK: - Body Stream Iteration

    /// Owns the SSE body iterator so the loop below can drive it from a
    /// task-group race (a value-type iterator cannot be captured by an
    /// escaping task closure).
    private final class ChunkIteratorBox: @unchecked Sendable {
        var iterator: HTTPBody.Iterator

        init(_ iterator: HTTPBody.Iterator) {
            self.iterator = iterator
        }
    }

    /// Reads the next chunk from the body. Fires `URLError(.timedOut)` when
    /// no bytes arrive for `idleTimeout` seconds (the caller maps that to
    /// `streamInterrupted`); errors from the body stream propagate as-is.
    private func nextChunk(from box: ChunkIteratorBox, idleTimeout: TimeInterval) async throws -> Data? {
        enum Outcome: Sendable {
            case chunk(Data)
            case finished
            case idle
        }

        let outcome: Outcome = try await withThrowingTaskGroup(of: Outcome.self) { group in
            group.addTask {
                if let chunk = try await box.iterator.next() {
                    return .chunk(chunk)
                }
                return .finished
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(idleTimeout))
                return .idle
            }
            guard let first = try await group.next() else { return .finished }
            group.cancelAll()
            return first
        }

        switch outcome {
        case .chunk(let data):
            return data
        case .finished:
            return nil
        case .idle:
            if Task.isCancelled { throw CancellationError() }
            logger?.debug("LLM idle watchdog fired: no bytes for \(Self.format(idleTimeout))")
            throw URLError(.timedOut)
        }
    }

    // MARK: - Log Formatting

    /// Formats an elapsed interval for log lines (e.g. "0.2s", "31.0s").
    private static func format(_ seconds: TimeInterval) -> String {
        "\(String(format: "%.1f", seconds))s"
    }

    /// Flattens a body into a single line for one-line log entries, truncating
    /// at `limit` characters.
    private static func oneLine(_ body: String, limit: Int) -> String {
        let flat = body
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit)) + "..."
    }

    /// Builds a human-readable message from a server-reported error chunk.
    /// Returns nil when the chunk carries nothing useful.
    private static func formatServerError(_ error: StreamChunk.ServerError) -> String? {
        let message = error.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = error.code?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (message, code) {
        case (let m?, let c?) where !m.isEmpty && !c.isEmpty:
            return "\(m) [\(c)]"
        case (let m?, _) where !m.isEmpty:
            return m
        case (_, let c?) where !c.isEmpty:
            return c
        default:
            return nil
        }
    }

    // MARK: - SSE Parsing

    /// Decodes a single SSE "data:" line into its full chunk, if any.
    /// Usage lives outside the delta, so the caller needs the whole chunk.
    private static func parseChunk(from line: String) -> StreamChunk? {
        guard line.hasPrefix("data:") else { return nil }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return nil }

        guard let data = payload.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(StreamChunk.self, from: data)
    }

    // MARK: - Request / Response Models

    private struct ChatCompletionRequest: Encodable {
        let model: String
        let messages: [ChatMessage]
        let tools: [ToolDefinition]
        let toolChoice: String
        let stream: Bool
        // Asks the server to include the token usage in the final stream
        // chunk. Servers that don't support the field ignore it.
        let streamOptions: StreamOptions
        // llama.cpp: pins the request to a server slot so its KV cache is
        // reused when the prompt extends the previous one. Omitted when nil.
        let slotId: Int?
        // The session's reasoning level, sent as the OpenAI-compatible
        // `reasoning_effort` parameter. Omitted when nil; servers that don't
        // know the field ignore it.
        let reasoningEffort: String?

        init(
            model: String,
            messages: [ChatMessage],
            tools: [ToolDefinition],
            slotId: Int?,
            reasoningEffort: String? = nil
        ) {
            self.model = model
            self.messages = messages
            self.tools = tools
            self.toolChoice = "auto"
            self.stream = true
            self.streamOptions = StreamOptions(includeUsage: true)
            self.slotId = slotId
            self.reasoningEffort = reasoningEffort
        }

        enum CodingKeys: String, CodingKey {
            case model, messages, tools, stream
            case toolChoice = "tool_choice"
            case streamOptions = "stream_options"
            case slotId = "slot_id"
            case reasoningEffort = "reasoning_effort"
        }
    }

    private struct StreamOptions: Encodable {
        let includeUsage: Bool

        enum CodingKeys: String, CodingKey {
            case includeUsage = "include_usage"
        }
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct ToolCallFragment: Decodable {
                    struct FunctionFragment: Decodable {
                        let name: String?
                        let arguments: String?
                    }
                    let index: Int?
                    let id: String?
                    let function: FunctionFragment?
                }

                let content: String?
                let reasoningContent: String?
                let reasoning: String?
                let toolCalls: [ToolCallFragment]?

                enum CodingKeys: String, CodingKey {
                    case content
                    case reasoningContent = "reasoning_content"
                    case reasoning
                    case toolCalls = "tool_calls"
                }
            }
            let delta: Delta
            let finishReason: String?

            enum CodingKeys: String, CodingKey {
                case delta
                case finishReason = "finish_reason"
            }
        }
        // Optional: the final usage chunk (choices omitted or empty) must
        // still decode, and servers vary on how strictly they follow the spec.
        let choices: [Choice]?
        let usage: Usage?
        let error: ServerError?

        /// An error report inside an SSE chunk, e.g.
        /// `{"error":{"message": "...", "code": "request_timeout"}}`.
        /// `code` decodes from either a string or a number — servers vary.
        struct ServerError: Decodable {
            let message: String?
            let type: String?
            let code: String?

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                message = try? container.decodeIfPresent(String.self, forKey: .message)
                type = try? container.decodeIfPresent(String.self, forKey: .type)
                if let stringCode = try? container.decodeIfPresent(String.self, forKey: .code) {
                    code = stringCode
                } else if let intCode = try? container.decodeIfPresent(Int.self, forKey: .code) {
                    code = String(intCode)
                } else {
                    code = nil
                }
            }

            enum CodingKeys: String, CodingKey {
                case message, type, code
            }
        }

        struct Usage: Decodable {
            let promptTokens: Int?
            let completionTokens: Int?
            let promptTokensDetails: Details?

            struct Details: Decodable {
                let cachedTokens: Int?

                enum CodingKeys: String, CodingKey {
                    case cachedTokens = "cached_tokens"
                }
            }

            enum CodingKeys: String, CodingKey {
                case promptTokens = "prompt_tokens"
                case completionTokens = "completion_tokens"
                case promptTokensDetails = "prompt_tokens_details"
            }
        }
    }

    /// Accumulates the incremental tool-call fragments a server sends across
    /// multiple SSE chunks (id, name, and arguments arrive in pieces).
    private struct AccumulatedToolCall {
        var id = ""
        var name = ""
        var arguments = ""
    }

    // MARK: - Debug Logging

    /// Writes the exact request body to a numbered file so consecutive calls
    /// can be diffed to find where the prompt prefix diverges. Pretty-printed
    /// with sorted keys so the only diffs are real content changes.
    private static func writeDebugLog(_ body: Data, to directory: URL) {
        debugLogLock.lock()
        defer { debugLogLock.unlock() }
        debugLogCounter += 1
        let index = debugLogCounter

        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        var payload = body
        if
            let object = try? JSONSerialization.jsonObject(with: body),
            let pretty = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
        {
            payload = pretty
        }

        let url = directory.appendingPathComponent(String(format: "%04d.json", index))
        try? payload.write(to: url)
    }

}
