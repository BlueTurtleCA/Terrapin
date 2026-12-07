//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// HTTP.swift
//
// Low-level shared HTTP helper built on URLSession. Every request in the
// package goes through this file so the error surface, timeouts and header
// handling stay uniform.
//
// Platform behaviour:
// - Apple platforms (macOS) stream: the response head is received as soon
//   as it arrives and the body is delivered chunk-by-chunk for the life of
//   the stream (URLSession.bytes(for:)).
// - Windows streams through an asynchronous WinHTTP shim
//   (WinHTTPTransport.swift): head and body chunks arrive through the same
//   feed/waiter machinery as Linux. This is a workaround for the
//   swift-corelibs-foundation upload stall (issue #5532 — uploads whose
//   headers plus body exceed one ~64 KB socket send-buffer fill stall
//   forever on Windows), so every request on Windows goes through WinHTTP.
// - Linux streams through a delegated URLSession: the head is received as
//   soon as it arrives via the legacy
//   `urlSession(_:dataTask:didReceive:completionHandler:)` callback and body
//   chunks via `urlSession(_:dataTask:didReceive:)` — partial bytes arrive
//   as libcurl reads them. The per-call configuration carries no shared
//   cache (every call gets a fresh session), the framework's 60 second
//   default timeout is lifted, and any liveness bound stays with the caller
//   (see StreamingBody.swift for the platform-specific notes).
//
// In both cases the returned `HTTPBody` is a fresh, independently positioned
// async sequence of body chunks, so callers need no platform branch.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Errors the shared helper can raise.
public enum HTTPError: Error, CustomStringConvertible {
    /// The response body exceeded the caller's cap.
    case bodyTooLarge

    public var description: String {
        switch self {
        case .bodyTooLarge:
            return "Response body exceeded the size limit"
        }
    }
}

/// One HTTP response: status, headers and a body that can be consumed as
/// chunks of Data. Headers are stored lowercased; use ``first(name:)`` for
/// case-insensitive lookup.
public struct HTTPResponse: Sendable {
    /// The numeric status code (0 when the response carries no status).
    public let status: Int
    /// Response headers keyed by lowercased name.
    public let headers: [String: String]
    /// The response body.
    public let body: HTTPBody

    public init(status: Int, headers: [String: String], body: HTTPBody) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    /// Case-insensitive header lookup.
    public func first(name: String) -> String? {
        headers[name.lowercased()]
    }
}

/// A response body: an async sequence of Data chunks.
///
/// The same type backs all sources (streamed on Apple platforms and
/// Windows/Linux, fabricated in tests), so consumers never branch on the
/// platform. Iterating one streaming body is single-consumer: a second
/// iterator would race the first one for the chunks.
public struct HTTPBody: @unchecked Sendable, AsyncSequence {
    /// How a fabricated body behaves once its chunks are exhausted.
    public enum Tail: Sendable {
        /// End the body normally.
        case finish
        /// Suspend forever (throws CancellationError if the task is cancelled).
        case suspend
        /// Throw a network error (a dropped connection mid-body).
        case fail
    }

    #if canImport(Darwin)
    enum Source {
        case bytes(URLSession.AsyncBytes)
        case chunks([Data], Tail)
    }
    #else
    enum Source {
        case streaming(StreamingBodyFeed)
        case chunks([Data], Tail)
    }
    #endif

    private let source: Source

    #if canImport(Darwin)
    /// Wrap a live `URLSession.AsyncBytes` stream (real streaming).
    internal init(bytes: URLSession.AsyncBytes) {
        source = .bytes(bytes)
    }
    #endif

    #if !canImport(Darwin)
    /// Wrap a live streaming body fed by the URLSession delegate.
    internal init(streaming feed: StreamingBodyFeed) {
        source = .streaming(feed)
    }
    #endif

    /// Fabricate a body from `chunks` (tests). The `tail` controls what
    /// happens once the chunks are exhausted.
    public init(chunks: [Data], tail: Tail = .finish) {
        source = .chunks(chunks, tail)
    }

    /// A new iterator over the body. Each call yields a fresh, independently
    /// positioned sequence — iterating the same body twice yields its chunks
    /// twice. Note that a *streaming* body is single-consumer: a second
    /// iterator would race the first one for the chunks.
    public func makeAsyncIterator() -> Iterator {
        Iterator(source: source)
    }

    /// Collects the full body as Data, throwing ``HTTPError/bodyTooLarge``
    /// when the accumulated size exceeds `maxBytes`.
    public func collect(upTo maxBytes: Int) async throws -> Data {
        var total = Data()
        var iterator = makeAsyncIterator()
        while let chunk = try await iterator.next() {
            total.append(chunk)
            if total.count > maxBytes {
                throw HTTPError.bodyTooLarge
            }
        }
        return total
    }

    /// Iterator over the body. NOT thread-safe; do not share across tasks
    /// concurrently.
    public struct Iterator: AsyncIteratorProtocol, @unchecked Sendable {
        private let source: Source
        private var index = 0
        #if canImport(Darwin)
        private var underlying: URLSession.AsyncBytes.Iterator?
        private var streamingChunk = Data()
        #endif

        init(source: Source) {
            self.source = source
            #if canImport(Darwin)
            if case let .bytes(bytes) = source {
                underlying = bytes.makeAsyncIterator()
            }
            #endif
        }

        public mutating func next() async throws -> Data? {
            switch source {
            #if canImport(Darwin)
            case .bytes:
                return try await nextStreamedChunk()
            #endif
            #if !canImport(Darwin)
            case .streaming(let feed):
                return try await feed.next()
            #endif
            case .chunks:
                return try await nextFabricatedChunk()
            }
        }

        #if canImport(Darwin)
        /// Accumulate the async byte stream into chunks. Flush when the chunk
        /// is big enough, or as soon as we pass a line boundary — thinking
        /// tokens flow as soon as they are complete, while big bodies still
        /// batch.
        private mutating func nextStreamedChunk() async throws -> Data? {
            guard underlying != nil else { return nil }
            while true {
                let byte: UInt8?
                do {
                    guard var current = underlying else { return nil }
                    byte = try await current.next()
                    self.underlying = current
                } catch {
                    throw error
                }
                guard let byte else {
                    // The stream ended. Flush whatever we have accumulated.
                    if streamingChunk.isEmpty {
                        self.underlying = nil
                        return nil
                    }
                    let tail = streamingChunk
                    streamingChunk = Data()
                    return tail
                }
                streamingChunk.append(byte)
                if streamingChunk.count >= 32768 || streamingChunk.last == 0x0A {
                    let chunk = streamingChunk
                    streamingChunk = Data()
                    return chunk
                }
            }
        }
        #endif

        private mutating func nextFabricatedChunk() async throws -> Data? {
            guard case let .chunks(chunks, tail) = source else { return nil }
            if index < chunks.count {
                let chunk = chunks[index]
                index += 1
                return chunk
            }
            switch tail {
            case .finish:
                return nil
            case .suspend:
                try await Task.sleep(for: .seconds(3600))
                return nil
            case .fail:
                throw URLError(.networkConnectionLost)
            }
        }
    }
}

/// The shared HTTP helper. Every network call in the package goes through
/// this enum.
public enum HTTP {
    /// Sends one HTTP request built from individual parts and returns the
    /// response. The `timeout` bounds connect + response head (streaming
    /// bodies are consumed by the caller and are not cut by the timeout).
    public static func send(
        method: String,
        url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 15
    ) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        request.httpMethod = method.uppercased()
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body {
            request.httpBody = body
        }
        return try await send(request: request, timeout: timeout)
    }

    /// Sends a pre-built request. `session` may carry a dedicated session
    /// (no shared cache); the default is a shared session on Apple platforms.
    /// On Windows the request goes through the WinHTTP shim and `session` is
    /// unused (the parameter stays so callers need no platform branch). On
    /// Linux a session is always created fresh per call — the dedicated
    /// sessions handed in by callers carry no delegate, and a fresh ephemeral
    /// session preserves the "no shared cache" intent exactly.
    public static func send(
        request: URLRequest,
        timeout: TimeInterval = 15,
        session: URLSession? = nil
    ) async throws -> HTTPResponse {
        #if canImport(Darwin)
        let session = session ?? sharedSession
        // Distinguishes "the watchdog fired" from "the caller cancelled": a
        // watchdog-fired timeout must surface as a timeout error, not as a
        // task cancellation.
        let firedFlag = FiredFlag()
        let requestTask = Task {
            return try await session.bytes(for: request)
        }
        let watchdog = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            } catch {
                // Cancelled after the head arrived - nothing to do.
                return
            }
            firedFlag.fired = true
            requestTask.cancel()
        }
        do {
            let result = try await requestTask.value
            watchdog.cancel()
            let (bytes, response) = result
            return makeResponse(bytes: bytes, response: response)
        } catch {
            watchdog.cancel()
            requestTask.cancel()
            if firedFlag.fired {
                throw URLError(.timedOut)
            }
            throw error
        }
        #else
        #if os(Windows)
        return try await sendWinHTTP(request: request, timeout: timeout)
        #else
        return try await sendStreaming(request: request, timeout: timeout, session: session)
        #endif
        #endif
    }

    #if !canImport(Darwin) && !os(Windows)
    /// Sends one request on Linux through a delegate-fed streaming body
    /// (Windows goes through the WinHTTP shim in WinHTTPTransport.swift).
    /// The `timeout` bounds connect + response head — same contract as
    /// the Darwin path — and the body is never cut by it.
    private static func sendStreaming(
        request: URLRequest,
        timeout: TimeInterval,
        session: URLSession?
    ) async throws -> HTTPResponse {
        // A fresh delegated session per call: dedicated sessions carry no
        // delegate, so the configuration is derived from the caller's session
        // when one is passed (or from the ephemeral default otherwise). The
        // 60 second default `timeoutIntervalForRequest` is lifted — the
        // client-side liveness logic (idle watchdog) is the real bound.
        let baseConfiguration = session?.configuration ?? .ephemeral
        let configuration = baseConfiguration.copy() as! URLSessionConfiguration
        configuration.timeoutIntervalForRequest = 86_400
        configuration.timeoutIntervalForResource = 86_400

        let feed = StreamingBodyFeed()
        let headWaiter = HeadWaiter()
        let delegate = StreamingDelegate(feed: feed, headWaiter: headWaiter)

        let queue = OperationQueue()
        // Serial, not concurrent: chunks must arrive in order.
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)

        let task = session.dataTask(with: request)
        feed.keepAliveTask = task
        feed.keepAliveSession = session
        feed.keepAliveDelegate = delegate

        // Distinguishes "the watchdog fired" from "the caller cancelled": a
        // watchdog-fired timeout must surface as a timeout error, not as a
        // task cancellation.
        let firedFlag = FiredFlag()
        let watchdog = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            } catch {
                // Cancelled after the head arrived - nothing to do.
                return
            }
            firedFlag.fired = true
            task.cancel()
            // In case the platform does not deliver didCompleteWithError
            // for a cancelled task, make sure the head waiter wakes up.
            headWaiter.failed(URLError(.timedOut))
        }

        task.resume()

        // Await the head: the delegate resumes the waiter as soon as the
        // response arrives (or the task ends). Caller cancellation wakes the
        // waiter with a cancellation error — the same semantics as the
        // Darwin path.
        let outcome = await withTaskCancellationHandler {
            await headWaiter.wait()
        } onCancel: {
            // Cancel the underlying task (the delegate then fails the waiter
            // with a cancellation error).
            task.cancel()
            headWaiter.failed(CancellationError())
        }
        watchdog.cancel()

        switch outcome {
        case .head(let response):
            return makeResponse(httpResponse: response, body: HTTPBody(streaming: feed))
        case .failed(let error):
            if firedFlag.fired {
                throw URLError(.timedOut)
            }
            throw error
        }
    }
    #endif

    /// Internal flag that distinguishes "the watchdog fired" from
    /// "the caller cancelled".
    private final class FiredFlag: @unchecked Sendable {
        var fired = false
    }

    /// Collects an HTTP response body, capped at `maxBytes`. Throws
    /// ``HTTPError/bodyTooLarge`` when the cap is exceeded.
    public static func bodyData(of response: HTTPResponse, maxBytes: Int) async throws -> Data {
        try await response.body.collect(upTo: maxBytes)
    }

    // MARK: - Response construction

    #if canImport(Darwin)
    private static func makeResponse(
        bytes: URLSession.AsyncBytes,
        response: URLResponse
    ) -> HTTPResponse {
        makeResponse(httpResponse: response, body: HTTPBody(bytes: bytes))
    }
    #endif

    /// Builds the public ``HTTPResponse`` from a URL response and a body.
    /// Internal (not private) so the WinHTTP transport in
    /// WinHTTPTransport.swift can reuse it; the head waiter hands it a
    /// plain `URLResponse` that this narrows to `HTTPURLResponse`.
    static func makeResponse(
        httpResponse: URLResponse,
        body: HTTPBody
    ) -> HTTPResponse {
        var status = 0
        var headers: [String: String] = [:]
        if let httpResponse = httpResponse as? HTTPURLResponse {
            status = httpResponse.statusCode
            for (name, value) in httpResponse.allHeaderFields {
                headers[String(describing: name).lowercased()] = String(describing: value)
            }
        }
        return HTTPResponse(status: status, headers: headers, body: body)
    }

    // MARK: - Shared session

    #if canImport(Darwin)
    private static var sharedSession: URLSession {
        struct Box {
            static let session = URLSession(configuration: .ephemeral)
        }
        return Box.session
    }
    #endif
}
