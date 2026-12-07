//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// WinHTTPTransport.swift
//
// The Windows HTTP transport: an asynchronous WinHTTP shim (CTerrapinWinHTTP)
// bridged into the same HeadWaiter + StreamingBodyFeed machinery the
// URLSession delegate path uses, so callers of `HTTP.send` see one uniform
// API on every platform.
//
// Why WinHTTP at all: swift-corelibs-foundation's URLSession stalls uploads
// whose headers plus body exceed one ~64 KB socket send-buffer fill
// (swift-corelibs-foundation issue #5532 — write readiness is never re-armed
// after the first WSAEWOULDBLOCK), which is exactly the shape of a grown
// chat-completions request. WinHTTP has its own I/O implementation and is
// unaffected; the shim drives it asynchronously and reports the head and body
// chunks through callbacks that land here.
//
// Callback threading: the shim fires on_head/on_chunk/on_done on WinHTTP
// worker threads. They must not block and must not call back into the shim
// (the contract forbids th_cancel from inside a callback — it would deadlock
// on the shim's internal lock). Cancellation therefore only ever runs from
// the watchdog task or the task-cancellation handler, never from a trampoline.
//
// Object lifetime (no cycles):
//   StreamingBodyFeed --keepAliveWinHTTP--> WinHTTPHandle --bridge--> WinHTTPBridge
//   WinHTTPBridge --weak--> StreamingBodyFeed
// The handle owns the bridge so the trampolines' unretained context pointer
// stays valid for the request's life; the feed owns the handle so dropping an
// unconsumed response tears the request down (handle deinit -> th_cancel);
// the bridge's feed reference is weak to break the cycle. th_cancel is
// idempotent and the C record is never freed, so late/extra cancels are safe.

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(Windows)
import CTerrapinWinHTTP

// MARK: - Request target (pure URL decomposition)

/// The pieces `th_begin` wants, decomposed from a `URLRequest`. Pure and
/// testable: scheme/host/port/path+query out of the URL, nothing else.
struct WinHTTPTarget {
    let method: String
    /// "http" or "https" (lowercased).
    let scheme: String
    /// Host name, or an IPv6 literal re-bracketed for WinHTTP (`[::1]`).
    let host: String
    let port: Int32
    /// Percent-encoded path plus query, starting with "/".
    let urlPath: String

    /// Decomposes `request.url`. Throws `URLError(.unsupportedURL)` for a
    /// missing URL or a non-HTTP(S) scheme.
    init(request: URLRequest) throws {
        guard let url = request.url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            throw URLError(.unsupportedURL)
        }
        guard let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw URLError(.unsupportedURL)
        }
        guard var host = components.host, !host.isEmpty else {
            throw URLError(.unsupportedURL)
        }
        // URLComponents strips the brackets off IPv6 literals; WinHTTP wants
        // them back on the wire ("[::1]"). A colon in the host can only be an
        // IPv6 literal at this point.
        if host.contains(":") && !host.hasPrefix("[") {
            host = "[\(host)]"
        }
        let port = components.port ?? (scheme == "https" ? 443 : 80)
        var urlPath = components.percentEncodedPath
        if urlPath.isEmpty {
            urlPath = "/"
        }
        if let query = components.percentEncodedQuery, !query.isEmpty {
            urlPath += "?" + query
        }
        let method = (request.httpMethod ?? "GET").uppercased()
        self.method = method
        self.scheme = scheme
        self.host = host
        self.port = Int32(port)
        self.urlPath = urlPath
    }
}

// MARK: - Header blob

/// Builds the "Name: Value\r\n" blob `th_begin` wants, or nil when there is
/// nothing to send. `Host` and `Content-Length` are excluded (WinHTTP
/// generates both); CR/LF are stripped from names and values so a crafted
/// header value can never inject extra header lines.
func winHTTPHeaderBlob(from fields: [String: String]?) -> String? {
    guard let fields, !fields.isEmpty else { return nil }
    var blob = ""
    for (name, value) in fields {
        let lower = name.lowercased()
        if lower == "host" || lower == "content-length" { continue }
        let cleanName = name.replacingOccurrences(of: "\r", with: "")
                            .replacingOccurrences(of: "\n", with: "")
        let cleanValue = value.replacingOccurrences(of: "\r", with: "")
                              .replacingOccurrences(of: "\n", with: "")
        blob += "\(cleanName): \(cleanValue)\r\n"
    }
    return blob.isEmpty ? nil : blob
}

// MARK: - Error mapping

/// WinHTTP's own error base (winhttp.h: `WINHTTP_ERROR_BASE`).
private let winHTTPErrorBase: Int32 = 12_000
/// ERROR_WINHTTP_TIMEOUT (winhttp.h: base + 2).
private let winHTTPTimeout: Int32 = winHTTPErrorBase + 2

/// Maps a shim error code to a Swift error: 0 -> nil (success),
/// ERROR_WINHTTP_TIMEOUT -> `URLError(.timedOut)` (keeps the existing
/// diagnostics shapes), everything else -> an NSError in the "WinHTTP" domain
/// so `describeError` prints the exact code.
func winHTTPMappedError(_ code: Int32) -> Error? {
    switch code {
    case 0:
        return nil
    case winHTTPTimeout:
        return URLError(.timedOut)
    default:
        return NSError(
            domain: "WinHTTP",
            code: Int(code),
            userInfo: [NSLocalizedDescriptionKey:
                "WinHTTP request failed with error \(code)"]
        )
    }
}

// MARK: - Bridge context

/// What the C trampolines need to reconstruct on every callback: the chunk
/// queue, the head waiter, and the response URL. Created per request, kept
/// alive by the `WinHTTPHandle` (see the lifetime diagram at the top of the
/// file); the trampolines receive it unretained.
final class WinHTTPBridge: @unchecked Sendable {
    /// Weak to break the feed -> handle -> bridge -> feed cycle. Nil once the
    /// response was dropped without being consumed; the trampolines then drop
    /// the chunk on the floor (the request is being cancelled anyway).
    weak var feed: StreamingBodyFeed?
    let headWaiter: HeadWaiter
    let url: URL

    init(feed: StreamingBodyFeed, headWaiter: HeadWaiter, url: URL) {
        self.feed = feed
        self.headWaiter = headWaiter
        self.url = url
    }

    /// on_head: parse the raw header blob into an HTTPURLResponse and resume
    /// the head waiter. The `status` argument is authoritative (the shim
    /// queried it); the blob only carries the HTTP version and the headers.
    func onHead(status: Int32, rawHeaders: UnsafePointer<Int8>?) {
        var httpVersion = "HTTP/1.1"
        var headers: [String: String] = [:]
        if let rawHeaders {
            let blob = String(cString: rawHeaders)
            var lines = blob.components(separatedBy: "\r\n")
            if let statusLine = lines.first {
                // "HTTP/1.1 200 OK" -> keep the version token.
                let parts = statusLine.split(separator: " ", maxSplits: 2)
                if let version = parts.first, version.hasPrefix("HTTP/") {
                    httpVersion = String(version)
                }
                _ = lines.removeFirst()
            }
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[line.startIndex..<colon]
                    .trimmingCharacters(in: .whitespaces)
                let value = line[line.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
                if !name.isEmpty {
                    headers[name.lowercased()] = value
                }
            }
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: Int(status),
            httpVersion: httpVersion,
            headerFields: headers
        )
        // A nil response would mean URL construction failed — treat it as a
        // bad server response so the caller unwinds instead of hanging.
        if let response {
            headWaiter.head(response)
        } else {
            headWaiter.failed(URLError(.badServerResponse))
        }
    }

    /// on_chunk: copy the shim's buffer (valid only for the call) into the
    /// feed's queue.
    func onChunk(bytes: UnsafePointer<UInt8>?, len: UInt32) {
        guard let feed, let bytes, len > 0 else { return }
        let data = Data(bytes: bytes, count: Int(len))
        feed.push(data)
    }

    /// on_done: terminal. `HeadWaiter` caches its first outcome, so failing
    /// it unconditionally is a no-op when the head already arrived (the
    /// caller owns the response from then on) and wakes the waiter when the
    /// request died before the head. The body is always closed out: drained
    /// chunks first, then nil or the mapped error.
    func onDone(code: Int32) {
        let mapped = winHTTPMappedError(code)
        headWaiter.failed(mapped ?? URLError(.badServerResponse))
        feed?.complete(error: mapped)
    }
}

// MARK: - Keep-alive handle

/// Owns the shim request record for the life of the response. Its deinit is
/// the teardown path: whoever drops the last reference to the body's feed
/// releases the handle, and `th_cancel` (idempotent, contract-safe from any
/// thread) stops the wire. Also retains the bridge so the trampolines'
/// unretained context pointer stays valid.
final class WinHTTPHandle: @unchecked Sendable {
    let request: OpaquePointer
    let bridge: WinHTTPBridge

    init(request: OpaquePointer, bridge: WinHTTPBridge) {
        self.request = request
        self.bridge = bridge
    }

    /// Cancels the request (idempotent). Called from the watchdog, the task
    /// cancellation handler, and body cancellation — never from a C callback.
    func cancel() {
        th_cancel(request)
    }

    deinit {
        th_cancel(request)
    }
}

// MARK: - C trampolines

// The callback closures are built inline at the th_callbacks call site so
// their parameter types are inferred from the imported member types exactly.
// They are @convention(c) by construction (no captures) and run on WinHTTP
// worker threads: they must stay non-blocking and must not call back into the
// shim. Each one recovers the bridge from the context pointer the shim echoes
// back (passed unretained; the WinHTTPHandle owns it for the request's life).

// MARK: - The send path

extension HTTP {
    /// Sends one request through the async WinHTTP shim. The `timeout`
    /// bounds connect + response head — the same contract as the URLSession
    /// paths — and the body is never cut by it (the shim's receive timeout is
    /// INFINITE; liveness stays with the caller's idle watchdog).
    static func sendWinHTTP(
        request: URLRequest,
        timeout: TimeInterval
    ) async throws -> HTTPResponse {
        let target = try WinHTTPTarget(request: request)
        let headerBlob = winHTTPHeaderBlob(from: request.allHTTPHeaderFields)
        let body = request.httpBody

        let feed = StreamingBodyFeed()
        let headWaiter = HeadWaiter()
        guard let url = request.url else { throw URLError(.unsupportedURL) }
        let bridge = WinHTTPBridge(feed: feed, headWaiter: headWaiter, url: url)

        // The shim's head timeout: resolve/connect/send phases. Clamped into
        // the C `int` range; the Swift watchdog below is the real bound.
        let headTimeoutMs = Int32(min(max((timeout * 1000).rounded(), 1),
                                      Double(Int32.max)))

        // Start the request. The shim widens and copies everything it needs
        // (body included) before returning, so every C buffer below only has
        // to outlive this call — hence the nested withCString/withUnsafeBytes
        // scoping. An empty header blob is passed as "" (the shim treats an
        // empty blob as "no headers"); the body is NULL/0 when absent.
        let callbacks = th_callbacks(
            on_head: { ctx, status, raw in
                guard let ctx else { return }
                let bridge = Unmanaged<WinHTTPBridge>.fromOpaque(ctx)
                    .takeUnretainedValue()
                bridge.onHead(status: status, rawHeaders: raw)
            },
            on_chunk: { ctx, bytes, len in
                guard let ctx else { return }
                let bridge = Unmanaged<WinHTTPBridge>.fromOpaque(ctx)
                    .takeUnretainedValue()
                bridge.onChunk(bytes: bytes, len: len)
            },
            on_done: { ctx, code in
                guard let ctx else { return }
                let bridge = Unmanaged<WinHTTPBridge>.fromOpaque(ctx)
                    .takeUnretainedValue()
                bridge.onDone(code: code)
            }
        )
        let ctxPtr = Unmanaged.passUnretained(bridge).toOpaque()
        let requestPtr: OpaquePointer? =
            target.method.withCString { method in
            target.scheme.withCString { scheme in
                target.host.withCString { host in
                    target.urlPath.withCString { urlPath in
                        (headerBlob ?? "").withCString { headers in
                            if let body {
                                return body.withUnsafeBytes { bodyBytes in
                                    th_begin(
                                        method, scheme, host, target.port,
                                        urlPath, headers,
                                        bodyBytes.baseAddress?
                                            .assumingMemoryBound(to: UInt8.self),
                                        UInt32(body.count), headTimeoutMs,
                                        callbacks, ctxPtr
                                    )
                                }
                            } else {
                                return th_begin(
                                    method, scheme, host, target.port,
                                    urlPath, headers,
                                    nil, 0, headTimeoutMs, callbacks, ctxPtr
                                )
                            }
                        }
                    }
                }
            }
        }
        guard let requestPtr else {
            // th_last_error is thread-local and we are still on the calling
            // thread: read it now.
            let code = Int32(th_last_error())
            throw winHTTPMappedError(code)
                ?? NSError(domain: "WinHTTP", code: Int(code),
                           userInfo: [NSLocalizedDescriptionKey:
                                "WinHTTP request could not be started (error \(code))"])
        }

        let handle = WinHTTPHandle(request: requestPtr, bridge: bridge)
        feed.keepAliveWinHTTP = handle

        // Distinguishes "the watchdog fired" from "the caller cancelled": a
        // watchdog-fired timeout must surface as a timeout error, not as a
        // task cancellation (same pattern as the URLSession paths).
        let firedFlag = WinHTTPFiredFlag()
        let watchdog = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            } catch {
                // Cancelled after the head arrived - nothing to do.
                return
            }
            firedFlag.fired = true
            handle.cancel()
            // In case the shim delivers no terminal callback for a cancelled
            // request (it must not — the contract says on_done never fires
            // after cancel), make sure the head waiter wakes up.
            headWaiter.failed(URLError(.timedOut))
        }

        // Await the head: on_head resumes the waiter as soon as the response
        // arrives (or the request ends before any head). Caller cancellation
        // cancels the wire and wakes the waiter with a cancellation error —
        // the same semantics as the URLSession paths. th_cancel is safe from
        // any thread here; this is not a C callback.
        let outcome = await withTaskCancellationHandler {
            await headWaiter.wait()
        } onCancel: {
            handle.cancel()
            headWaiter.failed(CancellationError())
            feed.cancel()
        }
        watchdog.cancel()

        switch outcome {
        case .head(let response):
            return makeResponse(httpResponse: response,
                                body: HTTPBody(streaming: feed))
        case .failed(let error):
            if firedFlag.fired {
                throw URLError(.timedOut)
            }
            throw error
        }
    }
}

/// "The watchdog fired" vs "the caller cancelled" discriminator (the one in
/// HTTP.swift is file-private; this copy keeps the new file self-contained).
private final class WinHTTPFiredFlag: @unchecked Sendable {
    var fired = false
}

#endif
