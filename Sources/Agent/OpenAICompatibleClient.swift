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
        debugLog: Bool = false
    ) {
        // Dedicated session — no shared cache (Apple platforms; on Windows/Linux
        // HTTP.send creates a fresh per-call session built from this configuration).
        // The watchdog in HTTP.send bounds connect + response head; the body is
        // not cut by it — the client-side idle watchdog is the real bound.
        let session = URLSession(configuration: .ephemeral)
        let timeout: TimeInterval = 300
        self.init(endpoint: endpoint, model: model, debugLog: debugLog) { request in
            try await HTTP.send(request: request, timeout: timeout, session: session)
        }
    }

    init(
        endpoint: URL,
        model: String = "default",
        debugLog: Bool = false,
        transport: @escaping Transport
    ) {
        self.endpoint = endpoint
        self.model = model
        self.debugLog = debugLog
        self.debugLogDirectory = debugLog ? TerrapinPaths.logsDirectory : nil
        self.transport = transport
    }

    public func complete(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        slotId: Int?,
        onContent: @escaping @Sendable (String) -> Void,
        onThought: @escaping @Sendable (String) -> Void
    ) async throws -> LLMResponse {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encodedBody = try encoder.encode(
            ChatCompletionRequest(
                model: model,
                messages: messages,
                tools: tools,
                slotId: slotId
            )
        )
        request.httpBody = encodedBody

        if debugLog, let directory = debugLogDirectory {
            Self.writeDebugLog(encodedBody, to: directory)
        }

        let response: HTTPResponse
        do {
            response = try await transport(request)
        } catch is CancellationError {
            // Task was cancelled (session/cancel); surface it as such so the
            // agent stops quietly instead of reporting a dropped connection.
            throw CancellationError()
        }

        if !(200...299).contains(response.status) {
            var body = ""
            do {
                let data = try await HTTP.bodyData(of: response, maxBytes: 5_000_000)
                body = String(decoding: data, as: UTF8.self)
            } catch {}
            throw LLMError.httpStatus(response.status, body: body)
        }

        var content = ""
        var reasoning = ""
        var usage: LLMUsage?
        var toolCallFragments: [Int: AccumulatedToolCall] = [:]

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
            throw LLMError.badResponse
        }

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
            throw URLError(.timedOut)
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

        init(
            model: String,
            messages: [ChatMessage],
            tools: [ToolDefinition],
            slotId: Int?
        ) {
            self.model = model
            self.messages = messages
            self.tools = tools
            self.toolChoice = "auto"
            self.stream = true
            self.streamOptions = StreamOptions(includeUsage: true)
            self.slotId = slotId
        }

        enum CodingKeys: String, CodingKey {
            case model, messages, tools, stream
            case toolChoice = "tool_choice"
            case streamOptions = "stream_options"
            case slotId = "slot_id"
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
