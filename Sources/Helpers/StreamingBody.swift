//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// StreamingBody.swift
//
// Streaming body machinery for Windows and Linux (swift-corelibs-foundation).
//
// Linux delivers the response head and body chunks through the legacy
// URLSessionDataDelegate callbacks: the head via
// `urlSession(_:dataTask:didReceive:completionHandler:)` (status/headers,
// fired as soon as the server responds) and the body via
// `urlSession(_:dataTask:didReceive:)` (partial chunks as libcurl reads them).
// Windows delivers them through the async WinHTTP shim instead
// (WinHTTPTransport.swift — see the file header for why URLSession is not
// used there); both transports push into this same queue and gate on this
// same head waiter, so the consumer side never branches.
//
// Constraints this platform imposes (verified on Swift 6.4.3, Windows):
// - The disposition from the head completion handler is ignored; aborting on
//   a bad status is the caller's job (cancel the task).
// - `.ephemeral` configurations carry a 60 second default
//   `timeoutIntervalForRequest`, which would kill a stream that is silent
//   for over a minute - the delegated session therefore uses a much larger
//   bound (the caller's liveness watchdog remains the real bound).
// - The delegate must dispatch serially: `delegateQueue` is a serial
//   OperationQueue, so chunks arrive in order.

import Foundation
import Synchronization
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

#if !canImport(Darwin)

/// A thread-safe chunk queue behind the non-Darwin streaming transports: the
/// WinHTTP shim on Windows (WinHTTPTransport.swift) and the URLSession
/// delegate on Linux. Both push wire chunks into this queue and gate the
/// response head on the HeadWaiter below; the consumer side never branches.
///
/// The transport pushes each wire chunk into the queue; the body iterator
/// pulls them. On completion (normal end, or an error) the stream is marked
/// finished: the iterator drains anything still buffered, then throws the
/// stored error or returns nil.
///
/// The transport's keep-alive objects — the task/session/delegate on Linux,
/// the WinHTTP handle on Windows — are retained for the life of the body:
/// without these references the underlying request would be torn down (and
/// its callbacks would stop firing) while the response is still being
/// consumed. The feed is held by the HTTPBody for the body's whole lifetime.
final class StreamingBodyFeed: @unchecked Sendable {
    var keepAliveTask: URLSessionDataTask?
    var keepAliveSession: URLSession?
    #if !os(Windows)
    var keepAliveDelegate: StreamingDelegate?
    #endif
    #if os(Windows)
    /// The WinHTTP transport's keep-alive (Windows only). Owning it here ties
    /// the request's life to the body's: dropping an unconsumed response
    /// releases the handle, whose deinit cancels the request (th_cancel is
    /// idempotent, so a request that already finished is a no-op).
    var keepAliveWinHTTP: WinHTTPHandle?
    #endif

    private struct State {
        var pending: [Data] = []
        var waiter: CheckedContinuation<Data?, Error>?
        var finished = false
        var storedError: Error?
        var cancelled = false
    }

    private let lock = Mutex(State())

    init() {}

    /// Passes one received wire chunk to the iterator (or parks it for it).
    func push(_ data: Data) {
        let waiter = lock.withLock { state -> CheckedContinuation<Data?, Error>? in
            guard !state.finished && !state.cancelled else { return nil }
            if let w = state.waiter {
                state.waiter = nil
                return w
            }
            state.pending.append(data)
            return nil
        }
        waiter?.resume(returning: data)
    }

    /// Marks the stream complete. Chunks already buffered are still drained by
    /// the iterator before nil is returned (or the error is thrown).
    func complete(error: Error?) {
        let (waiter, storedError) = lock.withLock { state -> (CheckedContinuation<Data?, Error>?, Error?) in
            guard !state.finished else { return (nil, nil) }
            state.finished = true
            state.storedError = error
            let w = state.waiter
            state.waiter = nil
            return (w, error)
        }
        if let waiter {
            if let storedError {
                waiter.resume(throwing: storedError)
            } else {
                waiter.resume(returning: nil)
            }
        }
    }

    /// Wakes the parked waiter with a cancellation error and tears the
    /// underlying request down. Idempotent; a completed stream is a no-op.
    func cancel() {
        let waiter = lock.withLock { state -> CheckedContinuation<Data?, Error>? in
            guard !state.finished && !state.cancelled else { return nil }
            state.cancelled = true
            let w = state.waiter
            state.waiter = nil
            state.pending.removeAll(keepingCapacity: false)
            return w
        }
        keepAliveTask?.cancel()
        #if os(Windows)
        // WinHTTP transport: stop the wire too. Idempotent; without this a
        // cancelled body iteration would leave the server streaming (and an
        // LLM generating) into a dead stream until it finished on its own.
        keepAliveWinHTTP?.cancel()
        #endif
        waiter?.resume(throwing: CancellationError())
    }

    /// The next chunk: `nil` when the stream ended and everything was drained;
    /// throws the stored error when the stream ended badly.
    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try await nextInternal()
        } onCancel: {
            cancel()
        }
    }

    private func nextInternal() async throws -> Data? {
        // The decision and the park happen inside ONE locked step, so a
        // chunk pushed between a check and the park can never be lost.
        try await withCheckedThrowingContinuation { cont in
            let outcome = lock.withLock { state -> ParkingOutcome in
                if state.cancelled { return .cancelled }
                if !state.pending.isEmpty {
                    return .immediate(state.pending.removeFirst())
                }
                if state.finished {
                    if let storedError = state.storedError {
                        return .failed(storedError)
                    }
                    return .immediate(nil)
                }
                if state.waiter != nil { return .doubleWaiter }
                state.waiter = cont
                return .park
            }
            switch outcome {
            case .cancelled:
                cont.resume(throwing: CancellationError())
            case .immediate(let data):
                cont.resume(returning: data)
            case .failed(let error):
                cont.resume(throwing: error)
            case .doubleWaiter:
                cont.resume(throwing: URLError(.unknown))
            case .park:
                break
            }
        }
    }

    private enum ParkingOutcome {
        case cancelled
        case immediate(Data?)
        case failed(Error)
        case doubleWaiter
        case park
    }

    deinit {
        keepAliveTask?.cancel()
    }
}

/// One response head: the actual response when the server replied, or the
/// error that ended the task before the head arrived.
///
/// The caller awaits `wait()` once per request - the watchdog in `HTTP.send`
/// cancels the task if no head arrives in time, which also fails this waiter
/// with an error. Additional waiters are served the cached outcome.
final class HeadWaiter: @unchecked Sendable {
    enum Outcome: @unchecked Sendable {
        case head(URLResponse)
        case failed(Error)
    }

    private enum Decision {
        case cached(Outcome)
        case park
    }

    private struct State: @unchecked Sendable {
        var cached: Outcome?
        var waiters: [CheckedContinuation<Outcome, Never>] = []
    }

    private let lock = Mutex(State())

    /// The delegate calls this once the response head arrives.
    func head(_ response: URLResponse) {
        finish(.head(response))
    }

    /// The delegate calls this when the task ends before a head arrived (or the
    /// caller cancels).
    func failed(_ error: Error) {
        finish(.failed(error))
    }

    private func finish(_ outcome: Outcome) {
        let waiters = lock.withLock { state -> [CheckedContinuation<Outcome, Never>] in
            guard state.cached == nil else { return [] }
            state.cached = outcome
            let w = state.waiters
            state.waiters = []
            return w
        }
        for waiter in waiters {
            waiter.resume(returning: outcome)
        }
    }

    /// Suspends until the head arrives (or the task ends or the caller
    /// cancels), then returns the outcome. Idempotent: a later caller gets
    /// the cached outcome immediately.
    func wait() async -> Outcome {
        await withCheckedContinuation { cont in
            let decision = lock.withLock { state -> Decision in
                if let cached = state.cached {
                    return .cached(cached)
                }
                state.waiters.append(cont)
                return .park
            }
            switch decision {
            case .cached(let outcome):
                cont.resume(returning: outcome)
            case .park:
                break
            }
        }
    }
}

#if !os(Windows)
/// The URLSession delegate behind the Linux streaming transport. On Windows
/// the WinHTTP shim (WinHTTPTransport.swift) feeds the queue instead, so this
/// delegate is compiled out there. Callbacks arrive on a serial
/// OperationQueue in dispatch order.
final class StreamingDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    let feed: StreamingBodyFeed
    let headWaiter: HeadWaiter

    init(feed: StreamingBodyFeed, headWaiter: HeadWaiter) {
        self.feed = feed
        self.headWaiter = headWaiter
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // The disposition is ignored by this platform (always treated as
        // allow); aborting on a bad status is the caller's job.
        completionHandler(.allow)
        headWaiter.head(response)
    }

    func urlSession(_ session: URLSession,
                    dataTask: URLSessionDataTask,
                    didReceive data: Data) {
        feed.push(data)
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        // The task ended - if no head ever arrived, fail the head waiter so
        // the caller unwinds; then close out the body.
        headWaiter.failed(error ?? URLError(.badServerResponse))
        feed.complete(error: error)
    }
}
#endif

#endif
