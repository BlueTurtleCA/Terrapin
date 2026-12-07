//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// WinHTTPTransportTests.swift
//
// Tests for the Windows HTTP transport (WinHTTPTransport.swift + the
// CTerrapinWinHTTP shim): the pure request-decomposition/header/error helpers,
// the bridge's head parsing and stream plumbing, and - against the in-process
// WinHTTPTestServer - the integration cases from the fix plan, including the
// exact #5532 regression shape (bodies >= ~65 KB) and the timeout/cancel
// semantics the agent relies on.
//
// Hang-resistance is a design constraint here (a wedged test would take the
// whole suite with it):
//
// - Every I/O operation runs inside withWinHTTPTestDeadline: a hard outer
//   bound that fails the test if the operation does not finish. The loser of
//   the race is cancelled and never awaited, so even a hypothetically
//   un-cancellable operation cannot hang the runner.
// - Every HTTP.send call passes an explicit small `timeout:` (the head bound
//   is part of what is under test; the 15 s default has no business here).
// - The test server bounds its own sockets (SO_RCVTIMEO/SO_SNDTIMEO) and its
//   accept loop (wake-connection shutdown, see WinHTTPTestServer.swift).
// - Everything is loopback-only; no external dependency, no real splash.
//
// Windows only by construction: the code under test is `#if os(Windows)`.
// On macOS/Linux this file compiles to nothing.

#if os(Windows)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Synchronization
import Testing

@testable import Helpers

// MARK: - Hang-resistance helpers

/// The error the deadline helper throws when the operation under test does
/// not finish in time. Distinct from any transport error so a failure here
/// can never be mistaken for "the transport timed out".
struct WinHTTPTestTimeout: Error, CustomStringConvertible {
    let seconds: Double
    var description: String {
        "operation did not finish within \(seconds)s (test deadline)"
    }
}

/// Runs `operation` against a hard deadline: whichever finishes first - the
/// operation or the timer - decides the outcome. The loser is cancelled and
/// **never awaited**, so a stuck operation cannot hang the test runner; it
/// fails the test with a clear message and leaks until the process exits.
///
/// (Every operation used here is cancellation-clean by construction: the
/// head waiter and the body feed both unwind on task cancellation - the
/// existing StreamingBody tests prove the feed side.)
func withWinHTTPTestDeadline<T: Sendable>(
    seconds: Double,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw WinHTTPTestTimeout(seconds: seconds)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else {
            // Unreachable in practice: one of the two tasks always finishes.
            throw WinHTTPTestTimeout(seconds: seconds)
        }
        return first
    }
}

/// Thread-safe log of (arrival time, chunk) pairs for the streaming tests.
final class ChunkArrivalLog: @unchecked Sendable {
    private let lock = Mutex<[(Date, Data)]>([])

    func append(_ entry: (Date, Data)) {
        lock.withLock { $0.append(entry) }
    }

    var snapshot: [(Date, Data)] {
        lock.withLock { $0 }
    }
}

private func winHTTPTestURL(_ server: WinHTTPTestServer, path: String = "/") -> URL {
    URL(string: "http://127.0.0.1:\(server.port)\(path)")!
}

/// A deterministic pseudo-random body of `count` bytes.
private func winHTTPTestBody(count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
}

// MARK: - URL decomposition (pure)

@Suite("WinHTTP target decomposition")
struct WinHTTPTargetTests {
    @Test("default ports, empty path becomes /, method defaults to GET")
    func defaults() throws {
        let plain = try WinHTTPTarget(request: URLRequest(url: URL(string: "http://example.com")!))
        #expect(plain.scheme == "http")
        #expect(plain.port == 80)
        #expect(plain.urlPath == "/")
        #expect(plain.host == "example.com")
        #expect(plain.method == "GET")

        let secure = try WinHTTPTarget(request: URLRequest(url: URL(string: "https://example.com/a")!))
        #expect(secure.port == 443)
        #expect(secure.urlPath == "/a")
    }

    @Test("explicit port is carried through")
    func explicitPort() throws {
        let target = try WinHTTPTarget(
            request: URLRequest(url: URL(string: "http://example.com:8080/x")!))
        #expect(target.port == 8080)
        #expect(target.urlPath == "/x")
    }

    @Test("query is preserved with percent-encoding intact")
    func queryAndEncoding() throws {
        let target = try WinHTTPTarget(
            request: URLRequest(url: URL(string: "http://example.com/a%20b?x=y%20z&n=1")!))
        #expect(target.urlPath == "/a%20b?x=y%20z&n=1")
    }

    @Test("IPv6 literals get their brackets re-added for WinHTTP")
    func ipv6() throws {
        let target = try WinHTTPTarget(
            request: URLRequest(url: URL(string: "http://[::1]:8099/p")!))
        #expect(target.host == "[::1]")
        #expect(target.port == 8099)
        #expect(target.urlPath == "/p")
    }

    @Test("non-HTTP(S) schemes are rejected")
    func nonHTTPScheme() {
        do {
            _ = try WinHTTPTarget(
                request: URLRequest(url: URL(string: "ftp://example.com/f")!))
            Issue.record("expected an unsupportedURL error")
        } catch let error as URLError {
            #expect(error.code == .unsupportedURL)
        } catch {
            Issue.record("expected URLError, got \(error)")
        }
    }

    @Test("a request without a URL is rejected")
    func missingURL() {
        var request = URLRequest(url: URL(string: "http://example.com")!)
        request.url = nil
        do {
            _ = try WinHTTPTarget(request: request)
            Issue.record("expected an unsupportedURL error")
        } catch let error as URLError {
            #expect(error.code == .unsupportedURL)
        } catch {
            Issue.record("expected URLError, got \(error)")
        }
    }

    @Test("methods are uppercased; a nil method becomes GET")
    func methodHandling() throws {
        var request = URLRequest(url: URL(string: "http://example.com")!)
        request.httpMethod = "put"
        #expect(try WinHTTPTarget(request: request).method == "PUT")

        var bare = URLRequest(url: URL(string: "http://example.com")!)
        bare.httpMethod = nil
        #expect(try WinHTTPTarget(request: bare).method == "GET")
    }
}

// MARK: - Header blob (pure)

@Suite("WinHTTP header blob")
struct WinHTTPHeaderBlobTests {
    @Test("Host and Content-Length are excluded, case-insensitively")
    func excludesWinHTTPGeneratedHeaders() {
        let blob = winHTTPHeaderBlob(from: [
            "Host": "example.com",
            "CONTENT-LENGTH": "42",
            "Accept": "*/*",
        ])
        #expect(blob == "Accept: */*\r\n")
    }

    @Test("CR and LF are stripped from names and values (no header injection)")
    func stripsCRandLF() {
        let blob = winHTTPHeaderBlob(from: ["X-Evil\r\nX": "value\r\nInjected: yes"])
        #expect(blob == "X-EvilX: valueInjected: yes\r\n")
        #expect(blob?.components(separatedBy: "\r\n").filter { !$0.isEmpty }.count == 1)
    }

    @Test("nil and empty dictionaries give nil")
    func nilAndEmptyGiveNil() {
        #expect(winHTTPHeaderBlob(from: nil) == nil)
        #expect(winHTTPHeaderBlob(from: [:]) == nil)
    }

    @Test("a dictionary of only excluded headers gives nil")
    func onlyExcludedHeadersGiveNil() {
        #expect(winHTTPHeaderBlob(from: ["Host": "x", "Content-Length": "1"]) == nil)
    }

    @Test("every surviving header gets its own Name: Value line")
    func oneLinePerHeader() {
        guard let blob = winHTTPHeaderBlob(from: ["A": "1", "B": "2"]) else {
            Issue.record("expected a blob")
            return
        }
        let lines = Set(blob.components(separatedBy: "\r\n").filter { !$0.isEmpty })
        #expect(lines == Set(["A: 1", "B: 2"]))
        #expect(blob.hasSuffix("\r\n"))
    }
}

// MARK: - Error mapping (pure)

@Suite("WinHTTP error mapping")
struct WinHTTPErrorMappingTests {
    @Test("0 maps to nil (success)")
    func zeroMapsToNil() {
        #expect(winHTTPMappedError(0) == nil)
    }

    @Test("ERROR_WINHTTP_TIMEOUT maps to URLError(.timedOut)")
    func timeoutMapsToTimedOut() {
        let mapped = winHTTPMappedError(12_002)
        #expect((mapped as? URLError)?.code == .timedOut)
    }

    @Test("other codes map to an NSError in the WinHTTP domain")
    func otherCodesMapToNSError() {
        let refused = winHTTPMappedError(12_029) as? NSError // CANNOT_CONNECT
        #expect(refused?.domain == "WinHTTP")
        #expect(refused?.code == 12_029)

        let invalid = winHTTPMappedError(1_001) as? NSError // TH_ERR_INVALID_ARGUMENT
        #expect(invalid?.domain == "WinHTTP")
        #expect(invalid?.code == 1_001)
    }
}

// MARK: - Bridge head parsing + stream plumbing

@Suite("WinHTTP bridge")
struct WinHTTPBridgeTests {
    private func makeBridge() -> (WinHTTPBridge, StreamingBodyFeed, HeadWaiter) {
        let feed = StreamingBodyFeed()
        let waiter = HeadWaiter()
        let bridge = WinHTTPBridge(
            feed: feed, headWaiter: waiter,
            url: URL(string: "http://127.0.0.1:9/x")!)
        return (bridge, feed, waiter)
    }

    @Test("onHead parses the status and lowercased header names")
    func parsesStatusAndHeaders() async throws {
        let (bridge, _, waiter) = makeBridge()
        let raw = "HTTP/1.1 201 Created\r\nContent-Type: text/plain\r\nX-Custom: Value\r\n"
        raw.withCString { bridge.onHead(status: 201, rawHeaders: $0) }

        let outcome = await waiter.wait()
        guard case .head(let response) = outcome else {
            Issue.record("expected the head outcome")
            return
        }
        let http = response as? HTTPURLResponse
        #expect(http?.statusCode == 201)
        #expect(http?.value(forHTTPHeaderField: "content-type") == "text/plain")
        #expect(http?.value(forHTTPHeaderField: "x-custom") == "Value")
    }

    @Test("malformed header lines are tolerated, not fatal")
    func toleratesMalformedLines() async throws {
        let (bridge, _, waiter) = makeBridge()
        let raw = "HTTP/1.0 200 OK\r\nno-colon-line\r\n: empty-name\r\nGood: yes\r\n\r\ntrailing-garbage"
        raw.withCString { bridge.onHead(status: 200, rawHeaders: $0) }

        let outcome = await waiter.wait()
        guard case .head(let response) = outcome else {
            Issue.record("expected the head outcome")
            return
        }
        let http = response as? HTTPURLResponse
        #expect(http?.statusCode == 200)
        #expect(http?.value(forHTTPHeaderField: "good") == "yes")
    }

    @Test("a head with no header blob still resolves")
    func nilHeadersStillResolve() async throws {
        let (bridge, _, waiter) = makeBridge()
        bridge.onHead(status: 404, rawHeaders: nil)

        let outcome = await waiter.wait()
        guard case .head(let response) = outcome else {
            Issue.record("expected the head outcome")
            return
        }
        let http = response as? HTTPURLResponse
        #expect(http?.statusCode == 404)
        #expect(http?.allHeaderFields.isEmpty == true)
    }

    @Test("onDone(0) drains buffered chunks, then ends the stream")
    func doneZeroDrainsThenEnds() async throws {
        let (bridge, feed, waiter) = makeBridge()
        let raw = "HTTP/1.1 200 OK\r\n"
        raw.withCString { bridge.onHead(status: 200, rawHeaders: $0) }
        _ = await waiter.wait()

        let bytes: [UInt8] = [1, 2, 3]
        bytes.withUnsafeBufferPointer { pointer in
            bridge.onChunk(bytes: pointer.baseAddress, len: UInt32(bytes.count))
        }
        bridge.onDone(code: 0)

        let first = try await feed.next()
        #expect(first == Data([1, 2, 3]))
        let second = try await feed.next()
        #expect(second == nil)
    }

    @Test("onDone with an error drains, then throws the mapped error")
    func doneErrorDrainsThenThrows() async throws {
        let (bridge, feed, waiter) = makeBridge()
        let raw = "HTTP/1.1 200 OK\r\n"
        raw.withCString { bridge.onHead(status: 200, rawHeaders: $0) }
        _ = await waiter.wait()

        let bytes: [UInt8] = [9]
        bytes.withUnsafeBufferPointer { pointer in
            bridge.onChunk(bytes: pointer.baseAddress, len: UInt32(bytes.count))
        }
        bridge.onDone(code: 12_017) // ERROR_WINHTTP_OPERATION_CANCELLED

        let buffered = try await feed.next()
        #expect(buffered == Data([9]))
        await #expect(throws: NSError.self) {
            _ = try await feed.next()
        }
    }

    @Test("onDone before any head fails the head waiter")
    func doneBeforeHeadFailsWaiter() async throws {
        let (bridge, _, waiter) = makeBridge()
        bridge.onDone(code: 12_029) // CANNOT_CONNECT before a head

        let outcome = await waiter.wait()
        guard case .failed(let error) = outcome else {
            Issue.record("expected the failed outcome")
            return
        }
        let nsError = error as NSError
        #expect(nsError.domain == "WinHTTP")
        #expect(nsError.code == 12_029)
    }
}

// MARK: - Integration against the in-process server

@Suite("WinHTTP transport integration")
struct WinHTTPIntegrationTests {
    // Case 1: the basic roundtrip - status, headers, echo'd body, and what
    // the server saw of the request.
    @Test("small POST roundtrip carries body, headers, and request shape")
    func smallRoundtrip() async throws {
        let server = WinHTTPTestServer(behavior: .init(
            responseHeaders: ["X-Server": "terrapin-test"],
            echoRequest: true))
        defer { server.stop() }

        let body = Data("hello terrapin".utf8)
        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(
                method: "POST", url: winHTTPTestURL(server, path: "/echo"),
                headers: ["X-Test": "yes"], body: body, timeout: 3)
        }
        #expect(response.status == 200)
        #expect(response.first(name: "x-server") == "terrapin-test")

        let echoed = try await withWinHTTPTestDeadline(seconds: 5) {
            try await HTTP.bodyData(of: response, maxBytes: 65_536)
        }
        #expect(echoed == body)

        let received = server.receivedSnapshot()
        #expect(received.method == "POST")
        #expect(received.path == "/echo")
        #expect(received.body == body)
        #expect(received.head.contains("X-Test: yes"))
    }

    // Case 2: the #5532 regression shape - a 256 KB upload must arrive
    // byte-exact (the old URLSession path stalled forever on this).
    @Test("256 KB upload arrives byte-exact (the #5532 regression)")
    func largeUploadByteExact() async throws {
        let body = winHTTPTestBody(count: 262_144)
        let server = WinHTTPTestServer(behavior: .init(echoRequest: true))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 30) {
            try await HTTP.send(
                method: "POST", url: winHTTPTestURL(server), body: body, timeout: 10)
        }
        #expect(response.status == 200)

        let echoed = try await withWinHTTPTestDeadline(seconds: 30) {
            try await response.body.collect(upTo: 1_048_576)
        }
        #expect(echoed == body)
        #expect(server.receivedSnapshot().body == body)
    }

    // Case 3: the ~64 KB boundary - both sides of the old stall threshold.
    @Test("boundary uploads around 64 KB complete", arguments: [65_535, 65_536])
    func boundaryUploads(size: Int) async throws {
        let body = winHTTPTestBody(count: size)
        let server = WinHTTPTestServer(behavior: .init(echoRequest: true))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 30) {
            try await HTTP.send(
                method: "POST", url: winHTTPTestURL(server), body: body, timeout: 10)
        }
        #expect(response.status == 200)
        let echoed = try await withWinHTTPTestDeadline(seconds: 30) {
            try await response.body.collect(upTo: size + 1_024)
        }
        #expect(echoed == body)
        #expect(server.receivedSnapshot().body.count == size)
    }

    // Case 4: SSE-style chunks with gaps must arrive interleaved with their
    // arrival on the wire - not batched at stream end (the shape live LLM
    // streaming depends on).
    @Test("streamed chunks arrive interleaved, in order, then end cleanly")
    func streamedChunksArriveInterleaved() async throws {
        let server = WinHTTPTestServer(behavior: .init(
            bodyChunks: [Data("beat-1".utf8), Data("beat-2".utf8), Data("beat-3".utf8)],
            chunkDelayMs: 200))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(method: "GET", url: winHTTPTestURL(server), timeout: 3)
        }
        let log = ChunkArrivalLog()
        try await withWinHTTPTestDeadline(seconds: 10) {
            for try await chunk in response.body {
                log.append((Date(), chunk))
            }
        }

        let arrivals = log.snapshot
        #expect(arrivals.count == 3)
        let joined = arrivals.map(\.1).reduce(Data(), { $0 + $1 })
        #expect(joined == Data("beat-1beat-2beat-3".utf8))

        // The proof of interleaving: chunk 1 reached the client BEFORE the
        // server sent chunk 3 (a batched-at-end transport could not).
        let serverSent = server.chunkSentAtSnapshot()
        #expect(serverSent.count == 3)
        if let firstArrival = arrivals.first?.0 {
            #expect(firstArrival < serverSent[2])
        }
        // And the arrivals are spread across the send window, not stacked.
        if arrivals.count == 3 {
            #expect(arrivals[1].0.timeIntervalSince(arrivals[0].0) >= 0.1)
            #expect(arrivals[2].0.timeIntervalSince(arrivals[1].0) >= 0.1)
        }
    }

    // Case 5: the head timeout. The server accepts but never responds; the
    // call must surface URLError(.timedOut) around the requested timeout -
    // never hang.
    @Test("a silent server produces a head timeout, promptly")
    func headTimeout() async throws {
        let server = WinHTTPTestServer(behavior: .init(silent: true))
        defer { server.stop() }

        let started = Date()
        var caught: Error?
        do {
            _ = try await withWinHTTPTestDeadline(seconds: 8) {
                try await HTTP.send(
                    method: "GET", url: winHTTPTestURL(server), timeout: 0.5)
            }
            Issue.record("expected a timeout error")
        } catch {
            caught = error
        }
        let elapsed = Date().timeIntervalSince(started)

        if let urlError = caught as? URLError {
            #expect(urlError.code == .timedOut)
        } else {
            Issue.record("expected URLError.timedOut, got \(String(describing: caught))")
        }
        #expect(elapsed >= 0.3) // the timeout should actually wait
        #expect(elapsed <= 4) // ... and not overshoot
    }

    // Case 6: cancelling mid-stream. The consumer task is cancelled after the
    // first chunk lands; iteration must unwind with CancellationError -
    // promptly, and without a crash or a second terminal callback.
    @Test("cancelling mid-stream unwinds with CancellationError")
    func midStreamCancel() async throws {
        let server = WinHTTPTestServer(behavior: .init(
            bodyChunks: [Data("a".utf8), Data("b".utf8), Data("c".utf8)],
            chunkDelayMs: 400))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(method: "GET", url: winHTTPTestURL(server), timeout: 3)
        }

        let log = ChunkArrivalLog()
        let iterate = Task {
            for try await chunk in response.body {
                log.append((Date(), chunk))
            }
        }

        // Bounded wait for the first chunk (fails the test if it never lands).
        let firstArrival = try await withWinHTTPTestDeadline(seconds: 6) {
            while log.snapshot.isEmpty {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            return log.snapshot[0]
        }
        #expect(firstArrival.1 == Data("a".utf8))

        iterate.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await withWinHTTPTestDeadline(seconds: 6) {
                try await iterate.value
            }
        }
        // At most the in-flight chunk plus one more could have been delivered;
        // definitely not the whole stream.
        #expect(log.snapshot.count <= 2)
    }

    // Case 7: non-2xx statuses pass through with a readable body.
    @Test("a 500 response passes its status and body through")
    func non2xxPassthrough() async throws {
        let server = WinHTTPTestServer(behavior: .init(
            status: 500, statusText: "Server Error",
            bodyChunks: [Data("boom".utf8)]))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(method: "GET", url: winHTTPTestURL(server), timeout: 3)
        }
        #expect(response.status == 500)
        let body = try await withWinHTTPTestDeadline(seconds: 5) {
            try await HTTP.bodyData(of: response, maxBytes: 1_024)
        }
        #expect(body == Data("boom".utf8))
    }

    // Case 8: nothing listening -> the WinHTTP error surfaces promptly with
    // its code visible (describeError prints it).
    @Test("a refused connection surfaces the WinHTTP error code")
    func connectionRefused() async throws {
        let port = WinHTTPTestServer.reserveClosedPort()
        let url = URL(string: "http://127.0.0.1:\(port)/")!

        var caught: Error?
        do {
            _ = try await withWinHTTPTestDeadline(seconds: 8) {
                try await HTTP.send(method: "GET", url: url, timeout: 3)
            }
            Issue.record("expected a connection error")
        } catch {
            caught = error
        }
        guard let caught else { return }
        let nsError = caught as NSError
        #expect(nsError.domain == "WinHTTP")
        #expect(nsError.code == 12_029) // ERROR_WINHTTP_CANNOT_CONNECT
    }

    // Case 9: HEAD (the NetworkMonitor shape) - head arrives, body ends
    // immediately, no bytes.
    @Test("HEAD gets the head and an empty body")
    func headRequest() async throws {
        let server = WinHTTPTestServer(behavior: .init(
            bodyChunks: [Data("must-not-arrive".utf8)]))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(method: "HEAD", url: winHTTPTestURL(server), timeout: 3)
        }
        #expect(response.status == 200)
        let body = try await withWinHTTPTestDeadline(seconds: 5) {
            try await HTTP.bodyData(of: response, maxBytes: 1_024)
        }
        #expect(body.isEmpty)
        #expect(server.receivedSnapshot().method == "HEAD")
    }

    // Case 10: the caller's size cap still fires through the WinHTTP feed.
    @Test("collect(upTo:) raises bodyTooLarge through the WinHTTP feed")
    func bodyTooLarge() async throws {
        let big = Data(repeating: 0x61, count: 100_000)
        let server = WinHTTPTestServer(behavior: .init(
            bodyChunks: [big, big, big], chunkDelayMs: 50))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(method: "GET", url: winHTTPTestURL(server), timeout: 3)
        }
        await #expect(throws: HTTPError.self) {
            try await withWinHTTPTestDeadline(seconds: 8) {
                try await HTTP.bodyData(of: response, maxBytes: 1_024)
            }
        }
    }

    // Step-6 carry-over: WinHTTP follows redirects by default, the way the
    // URLSession path did (web_fetch relies on this). The server 301s
    // /start to /final on the same port; the client must surface the FINAL
    // response without the caller knowing anything happened.
    @Test("a 301 redirect is followed transparently")
    func redirectFollowed() async throws {
        let server = WinHTTPTestServer(behavior: .init(
            bodyChunks: [Data("arrived".utf8)],
            redirectFrom: "/start", redirectTarget: "/final"))
        defer { server.stop() }

        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(
                method: "GET", url: winHTTPTestURL(server, path: "/start"),
                timeout: 5)
        }
        #expect(response.status == 200)

        let body = try await withWinHTTPTestDeadline(seconds: 5) {
            try await HTTP.bodyData(of: response, maxBytes: 4_096)
        }
        #expect(body == Data("arrived".utf8))
        // The server's recorded request is the redirected one.
        #expect(server.receivedSnapshot().path == "/final")
    }

    // Step-6 carry-over (step-3 open item): the bracketed IPv6 loopback
    // literal must work end to end through the new transport - target
    // decomposition, NO_PROXY loopback detection, and WinHttpConnect itself.
    @Test("the IPv6 loopback literal [::1] works end to end")
    func ipv6Loopback() async throws {
        let server = WinHTTPTestServer(
            behavior: .init(bodyChunks: [Data("v6 ok".utf8)]), ipv6: true)
        defer { server.stop() }

        let url = URL(string: "http://[::1]:\(server.port)/v6")!
        let response = try await withWinHTTPTestDeadline(seconds: 10) {
            try await HTTP.send(method: "GET", url: url, timeout: 5)
        }
        #expect(response.status == 200)

        let body = try await withWinHTTPTestDeadline(seconds: 5) {
            try await HTTP.bodyData(of: response, maxBytes: 4_096)
        }
        #expect(body == Data("v6 ok".utf8))
    }
}

#endif
