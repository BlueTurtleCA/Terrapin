//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// OpenAICompatibleClientTests.swift
//
// The client is exercised through a stub transport (see
// OpenAICompatibleClient.Transport) — no real socket is ever opened. The
// stub records the exact request the client built and returns a fabricated
// response stream, so these tests assert on the request body and the SSE
// parsing/streaming behaviour without any network.

import Foundation
import Helpers
import Logger
import Stores
import Testing

@testable import Agent

/// A logger that records the messages it receives.
final class RecordingLogger: Loggable, @unchecked Sendable {
    private let lock = NSLock()
    private var _messages: [String] = []

    func debug(_ message: String) {
        lock.withLock { _messages.append(message) }
    }

    var messages: [String] { lock.withLock { _messages } }
}

/// A record of one request the client sent through the stub transport.
private final class RequestRecorder: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let url: String
        let headers: [String: String]
        let body: Data
    }

    private let lock = NSLock()
    private var _requests: [Request] = []

    func append(_ request: Request) {
        lock.withLock { _requests.append(request) }
    }

    var requests: [Request] { lock.withLock { _requests } }
}

/// How the stub transport responds to a request.
private enum StubBehavior: Sendable {
    /// Record the request, then return a canned response.
    case stream(status: Int = 200, chunks: [Data], tail: HTTPBody.Tail = .finish)
    /// Record the request, then never return (the response head phase hangs).
    case hangTransport
    /// Record the request, then throw a URLError (the response head never arrives).
    case failTransport(URLError.Code)
}

private let stubEndpoint = URL(string: "http://127.0.0.1:8080/v1/chat/completions")!

/// A fully wired client pointed at a stub transport, and the requests it saw.
private struct TestHarness {
    let client: OpenAICompatibleClient
    let recorder: RequestRecorder
    let logger: RecordingLogger?
}

/// Builds a client whose transport records the request and fabricates a
/// response, per `behavior`.
private func makeHarness(
    behavior: StubBehavior,
    model: String = "test-model",
    logger: RecordingLogger? = nil
) -> TestHarness {
    let recorder = RequestRecorder()
    let client = OpenAICompatibleClient(
        endpoint: stubEndpoint,
        model: model,
        logger: logger,
        transport: { request in
            recorder.append(.init(
                method: request.httpMethod ?? "",
                url: request.url?.absoluteString ?? "",
                headers: (request.allHTTPHeaderFields ?? [:]).reduce(into: [:]) { $0[$1.key.lowercased()] = $1.value },
                body: request.httpBody ?? Data()
            ))
            switch behavior {
            case .hangTransport:
                try await Task.sleep(for: .seconds(60))
                return HTTPResponse(status: 200, headers: [:], body: HTTPBody(chunks: []))
            case .failTransport(let code):
                throw URLError(code)
            case .stream(let status, let chunks, let tail):
                return HTTPResponse(status: status, headers: [:], body: HTTPBody(chunks: chunks, tail: tail))
            }
        }
    )
    return TestHarness(client: client, recorder: recorder, logger: logger)
}

/// Wraps JSON chunk payloads in SSE `data:` lines, ending with [DONE].
private func sse(_ payloads: [String]) -> String {
    (payloads.map { "data: \($0)" } + ["data: [DONE]"]).joined(separator: "\n") + "\n"
}

private let userMessage = ChatMessage(role: "user", content: "hi")

/// A minimal tool definition for request-body assertions.
private let testTool = ToolDefinition(
    function: FunctionDefinition(
        name: "run_command",
        description: "Runs a command",
        parameters: [:]
    )
)

// The suite uses a fresh stub transport per test, so it is safe to run in parallel.
@Suite("OpenAICompatibleClient")
struct OpenAICompatibleClientTests {
    // MARK: - Request Construction

    @Test("request is a POST with the OpenAI-compatible body")
    func requestBody() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"ok"}}]}"#]).utf8)])
        )

        _ = try await harness.client.complete(
            messages: [userMessage],
            tools: [testTool],
            slotId: 3,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(harness.recorder.requests.count == 1)
        let request = harness.recorder.requests[0]
        #expect(request.method == "POST")
        #expect(request.url == stubEndpoint.absoluteString)
        #expect(request.headers["content-type"] == "application/json")

        let body = try JSONSerialization.jsonObject(with: request.body) as? [String: Any]
        #expect(body?["model"] as? String == "test-model")
        #expect(body?["stream"] as? Bool == true)
        #expect(body?["tool_choice"] as? String == "auto")
        #expect(body?["slot_id"] as? Int == 3)

        let streamOptions = body?["stream_options"] as? [String: Any]
        #expect(streamOptions?["include_usage"] as? Bool == true)

        let messages = body?["messages"] as? [[String: Any]]
        #expect(messages?.count == 1)
        #expect(messages?.first?["role"] as? String == "user")
        #expect(messages?.first?["content"] as? String == "hi")

        let tools = body?["tools"] as? [[String: Any]]
        #expect(tools?.first?["type"] as? String == "function")
        let function = tools?.first?["function"] as? [String: Any]
        #expect(function?["name"] as? String == "run_command")
    }

    @Test("slot_id is omitted when slotId is nil")
    func slotIdOmittedWhenNil() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"ok"}}]}"#]).utf8)])
        )

        _ = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        let body = try JSONSerialization.jsonObject(with: harness.recorder.requests[0].body) as? [String: Any]
        #expect(body?["slot_id"] == nil)
    }

    @Test("the per-call model overrides the configured default")
    func modelOverride() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"ok"}}]}"#]).utf8)])
        )

        _ = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: "other-model",
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        let body = try JSONSerialization.jsonObject(with: harness.recorder.requests[0].body) as? [String: Any]
        #expect(body?["model"] as? String == "other-model")
    }

    @Test("reasoning_effort is sent when provided and omitted when nil")
    func reasoningEffort() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"ok"}}]}"#]).utf8)])
        )

        _ = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: "high",
            onContent: { _ in },
            onThought: { _ in }
        )
        let withEffort = try JSONSerialization.jsonObject(with: harness.recorder.requests[0].body) as? [String: Any]
        #expect(withEffort?["reasoning_effort"] as? String == "high")
        // The configured default model is still used when no override is given.
        #expect(withEffort?["model"] as? String == "test-model")

        _ = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )
        let withoutEffort = try JSONSerialization.jsonObject(with: harness.recorder.requests[1].body) as? [String: Any]
        #expect(withoutEffort?["reasoning_effort"] == nil)
    }

    // MARK: - SSE Parsing

    @Test("content deltas are accumulated and streamed in order")
    func contentDeltas() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"choices":[{"delta":{"content":"Hel"}}]}"#,
                #"{"choices":[{"delta":{"content":"lo"}}]}"#,
            ]).utf8)])
        )

        let recorder = Recorder()
        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: recorder.chunk,
            onThought: recorder.thought
        )

        #expect(response.content == "Hello")
        #expect(response.reasoning == nil)
        #expect(response.toolCalls.isEmpty)
        #expect(recorder.chunks == ["Hel", "lo"])
    }

    @Test("reasoning_content and reasoning keys both stream thoughts")
    func reasoningKeys() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"choices":[{"delta":{"reasoning_content":"thinking "}}]}"#,
                #"{"choices":[{"delta":{"reasoning":"more"}}]}"#,
                #"{"choices":[{"delta":{"content":"done"}}]}"#,
            ]).utf8)])
        )

        let recorder = Recorder()
        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: recorder.chunk,
            onThought: recorder.thought
        )

        #expect(response.reasoning == "thinking more")
        #expect(response.content == "done")
        #expect(recorder.thoughts == ["thinking ", "more"])
    }

    @Test("reasoning_content wins when both keys are present")
    func reasoningContentWins() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"reasoning_content":"A","reasoning":"B"}}]}"#]).utf8)])
        )

        let recorder = Recorder()
        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: recorder.chunk,
            onThought: recorder.thought
        )

        #expect(response.reasoning == "A")
        #expect(recorder.thoughts == ["A"])
    }

    @Test("tool call fragments accumulate across chunks")
    func toolCallFragments() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_abc","function":{"name":"run_"}}]}}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"command","arguments":"{\"co"}}]}}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"mmand\": \"ls\"}"}}]}}]}"#,
                #"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"call_def","function":{"name":"read_file","arguments":"{\"path\": \"/tmp\"}"}}]}}]}"#,
            ]).utf8)])
        )

        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(response.toolCalls.count == 2)
        #expect(response.toolCalls[0].id == "call_abc")
        #expect(response.toolCalls[0].function.name == "run_command")
        #expect(response.toolCalls[0].function.arguments == #"{"command": "ls"}"#)
        #expect(response.toolCalls[1].id == "call_def")
        #expect(response.toolCalls[1].function.name == "read_file")
        #expect(response.toolCalls[1].function.arguments == #"{"path": "/tmp"}"#)
    }

    @Test("tool calls without an id get a generated one")
    func defaultToolCallId() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"read_file","arguments":"{}"}}]}}]}"#]).utf8)])
        )

        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(response.toolCalls.count == 1)
        #expect(response.toolCalls[0].id == "call_0")
    }

    @Test("fragments without a name are dropped")
    func namelessFragmentsDropped() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"partial"}}]}}]}"#,
                #"{"choices":[{"delta":{"content":"ok"}}]}"#,
            ]).utf8)])
        )

        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(response.toolCalls.isEmpty)
        #expect(response.content == "ok")
    }

    // MARK: - Usage

    @Test("usage in the final chunk is returned on the response")
    func usageFromFinalChunk() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"choices":[{"delta":{"content":"ok"}}]}"#,
                #"{"choices":[],"usage":{"prompt_tokens":120,"completion_tokens":8,"total_tokens":128,"prompt_tokens_details":{"cached_tokens":64}}}"#,
            ]).utf8)])
        )

        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(response.content == "ok")
        #expect(response.usage?.promptTokens == 120)
        #expect(response.usage?.completionTokens == 8)
        #expect(response.usage?.cachedTokens == 64)
        #expect(response.usage?.totalContextTokens == 128)
    }

    @Test("a usage chunk without choices still decodes")
    func usageChunkWithoutChoices() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"choices":[{"delta":{"content":"ok"}}]}"#,
                #"{"usage":{"prompt_tokens":10,"completion_tokens":2}}"#,
            ]).utf8)])
        )

        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(response.content == "ok")
        #expect(response.usage?.totalContextTokens == 12)
        #expect(response.usage?.cachedTokens == nil)
    }

    @Test("streams without a usage chunk leave usage nil")
    func noUsageChunkLeavesNil() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"ok"}}]}"#]).utf8)])
        )

        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(response.usage == nil)
    }

    @Test("non-data lines and malformed JSON are ignored")
    func ignoredLines() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data("""
                : keep-alive

                data: not json
                data: {"choices":[{"delta":{"content":"ok"}}]}
                """.utf8)])
        )

        let response = try await harness.client.complete(
            messages: [userMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        #expect(response.content == "ok")
    }

    @Test("an empty stream is a bad response")
    func emptyStream() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data("data: [DONE]\n".utf8)])
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected LLMError.badResponse")
        } catch LLMError.badResponse {
            // Expected.
        } catch {
            Issue.record("expected LLMError.badResponse, got \(error)")
        }
    }

    // MARK: - Errors

    @Test("non-2xx responses throw httpStatus with the body")
    func httpError() async throws {
        let harness = makeHarness(
            behavior: .stream(status: 500, chunks: [Data("server exploded".utf8)])
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected LLMError.httpStatus")
        } catch LLMError.httpStatus(let code, let body) {
            #expect(code == 500)
            #expect(body == "server exploded")
        } catch {
            Issue.record("expected LLMError.httpStatus, got \(error)")
        }
    }

    @Test("a transport failure logs the exact error and propagates")
    func transportFailureLogsError() async throws {
        let logger = RecordingLogger()
        let harness = makeHarness(
            behavior: .failTransport(.notConnectedToInternet),
            logger: logger
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected a transport error")
        } catch {
            // Expected — the exact error must propagate.
        }

        #expect(logger.messages.contains { $0.contains("failed before response") })
        #expect(logger.messages.contains { $0.contains("URLError") })
    }

    @Test("non-2xx responses log the status and body")
    func logsErrorResponse() async throws {
        let logger = RecordingLogger()
        let harness = makeHarness(
            behavior: .stream(status: 503, chunks: [Data("server unavailable".utf8)]),
            logger: logger
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected LLMError.httpStatus")
        } catch LLMError.httpStatus(let code, _) {
            #expect(code == 503)
        } catch {
            Issue.record("expected LLMError.httpStatus, got \(error)")
        }

        #expect(logger.messages.contains { $0.contains("HTTP 503") })
        #expect(logger.messages.contains { $0.contains("server unavailable") })
    }

    @Test("a dropped stream logs the underlying error")
    func logsStreamError() async throws {
        let logger = RecordingLogger()
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"par"}}]}"#]).utf8)], tail: .fail),
            logger: logger
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected LLMError.streamInterrupted")
        } catch LLMError.streamInterrupted {
            // Expected.
        } catch {
            Issue.record("expected LLMError.streamInterrupted, got \(error)")
        }

        #expect(logger.messages.contains { $0.contains("stream interrupted") })
    }

    @Test("an SSE error chunk fails the turn with the server's message")
    func errorChunkFailsTurn() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"choices":[{"delta":{"content":"partial"}}]}"#,
                #"{"error":{"message":"request timeout","type":"server_error","code":"request_timeout"}}"#,
            ]).utf8)])
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected LLMError.serverError")
        } catch LLMError.serverError(let message) {
            #expect(message.contains("request timeout"))
            #expect(message.contains("request_timeout"))
        } catch {
            Issue.record("expected LLMError.serverError, got \(error)")
        }
    }

    @Test("an SSE error chunk with a numeric code still surfaces")
    func errorChunkNumericCode() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([
                #"{"error":{"message":"boom","code":408}}"#,
            ]).utf8)])
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected LLMError.serverError")
        } catch LLMError.serverError(let message) {
            #expect(message.contains("boom"))
            #expect(message.contains("408"))
        } catch {
            Issue.record("expected LLMError.serverError, got \(error)")
        }
    }

    @Test("a cancelled request throws CancellationError")
    func cancelledRequest() async throws {
        let harness = makeHarness(behavior: .hangTransport)

        let task = Task {
            try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
    }

    @Test("a cancelled stream throws CancellationError")
    func cancelledStream() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"par"}}]}"#]).utf8)], tail: .suspend)
        )

        let task = Task {
            try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(150))
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
    }

    @Test("a dropped stream throws streamInterrupted")
    func droppedStream() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"par"}}]}"#]).utf8)], tail: .fail)
        )

        do {
            _ = try await harness.client.complete(
                messages: [userMessage],
                tools: [],
                slotId: nil,
                model: nil,
                reasoningEffort: nil,
                onContent: { _ in },
                onThought: { _ in }
            )
            Issue.record("expected LLMError.streamInterrupted")
        } catch LLMError.streamInterrupted {
            // Expected.
        } catch {
            Issue.record("expected LLMError.streamInterrupted, got \(error)")
        }
    }

    // MARK: - Multimodal Messages

    @Test("a message with image attachments sends content parts")
    func imageContentParts() async throws {
        let harness = makeHarness(
            behavior: .stream(chunks: [Data(sse([#"{"choices":[{"delta":{"content":"ok"}}]}"#]).utf8)])
        )

        let toolMessage = ChatMessage(
            role: "tool",
            content: "Image of '/tmp/shot.png' (PNG, 1568x1045, 340 KB). The image is attached to this result.",
            toolCallId: "call_1",
            name: "read_file",
            images: [ImageAttachment(mimeType: "image/png", base64: "aW1hZ2VkYXRh", source: "/tmp/shot.png")]
        )

        _ = try await harness.client.complete(
            messages: [userMessage, toolMessage],
            tools: [],
            slotId: nil,
            model: nil,
            reasoningEffort: nil,
            onContent: { _ in },
            onThought: { _ in }
        )

        let body = try JSONSerialization.jsonObject(with: harness.recorder.requests[0].body) as? [String: Any]
        let messages = body?["messages"] as? [[String: Any]]

        // The plain message keeps its string content…
        #expect(messages?.first?["content"] as? String == "hi")

        // …while the image message becomes an array of content parts:
        // text first, then one image_url part per attachment.
        let content = messages?[1]["content"] as? [[String: Any]]
        #expect(content?.count == 2)
        #expect(content?.first?["type"] as? String == "text")
        #expect(content?.first?["text"] as? String == toolMessage.content)
        let imagePart = content?.last
        #expect(imagePart?["type"] as? String == "image_url")
        let imageURL = imagePart?["image_url"] as? [String: Any]
        #expect(imageURL?["url"] as? String == "data:image/png;base64,aW1hZ2VkYXRh")
    }

    @Test("a message decoded from content parts keeps its text")
    func decodesContentParts() throws {
        // Hand-edited or foreign session files may store the parts array;
        // decoding must keep the text and drop the image parts.
        let json = """
        {"role":"tool","tool_call_id":"call_1","content":[{"type":"text","text":"hello"},{"type":"image_url","image_url":{"url":"data:image/png;base64,QQ=="}}]}
        """
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        #expect(message.content == "hello")
        #expect(message.images == nil)
        #expect(message.toolCallId == "call_1")

        // Re-encoding it keeps the compact string form.
        let object = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(message)
        ) as? [String: Any]
        #expect(object?["content"] as? String == "hello")
    }
}
