//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// StreamingBodyTests.swift
//
// Unit tests for the non-Darwin streaming transport machinery (the chunk
// queue behind `HTTPBody.Iterator`, and the head waiter that gates the
// response head). These run on Windows/Linux only - on Darwin the body
// streams via `URLSession.AsyncBytes` and this machinery is unused.

#if !canImport(Darwin)
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing

@testable import Helpers

// MARK: - StreamingBodyFeed

@Suite("Streaming body feed")
struct StreamingBodyFeedTests {
    @Test("pushed chunks are yielded in order, then nil when complete")
    func yieldsChunksInOrder() async throws {
        let feed = StreamingBodyFeed()
        feed.push(Data([1]))
        feed.push(Data([2, 3]))
        feed.complete(error: nil)

        let first = try await feed.next()
        #expect(first == Data([1]))
        let second = try await feed.next()
        #expect(second == Data([2, 3]))
        let third = try await feed.next()
        #expect(third == nil)
    }

    @Test("complete with an error drains pending chunks, then throws")
    func completeWithErrorDrainsThenThrows() async throws {
        let feed = StreamingBodyFeed()
        feed.push(Data([1]))
        feed.complete(error: URLError(.networkConnectionLost))

        let first = try await feed.next()
        #expect(first == Data([1]))
        await #expect(throws: URLError.self) {
            _ = try await feed.next()
        }
    }

    @Test("cancel while parked wakes the waiter with CancellationError")
    func cancelWhileParked() async throws {
        let feed = StreamingBodyFeed()
        let task = Task { try await feed.next() }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @Test("cancel after completion is a no-op")
    func cancelAfterCompletionIsNoOp() async throws {
        let feed = StreamingBodyFeed()
        feed.push(Data([1]))
        feed.complete(error: nil)

        feed.cancel()
        let first = try await feed.next()
        #expect(first == Data([1]))
        let second = try await feed.next()
        #expect(second == nil)
    }

    @Test("chunks pushed after completion are dropped")
    func chunksPushedAfterCompletionAreDropped() async throws {
        let feed = StreamingBodyFeed()
        feed.complete(error: nil)
        feed.push(Data([1]))
        let first = try await feed.next()
        #expect(first == nil)
    }

    @Test("a parked waiter is resumed by a late push")
    func parkedWaiterIsResumedByLatePush() async throws {
        let feed = StreamingBodyFeed()
        let task = Task { try await feed.next() }
        // Give the task a chance to park (the decision and the park happen in
        // one locked step, so the push cannot be lost even if it wins the race).
        try? await Task.sleep(for: .milliseconds(10))
        feed.push(Data([7]))

        let chunk = try await task.value
        #expect(chunk == Data([7]))
    }
}

// MARK: - HeadWaiter

@Suite("Head waiter")
struct HeadWaiterTests {
    private func makeResponse() -> URLResponse {
        URLResponse(
            url: URL(string: "http://127.0.0.1:1234/")!,
            mimeType: "text/event-stream",
            expectedContentLength: -1,
            textEncodingName: nil
        )
    }

    @Test("the head branch returns the response")
    func headBranch() async throws {
        let waiter = HeadWaiter()
        let response = makeResponse()
        waiter.head(response)

        let outcome = await waiter.wait()
        switch outcome {
        case .head(let returned):
            #expect(returned.url == response.url)
        case .failed:
            Issue.record("expected head branch, got failed")
        }
    }

    @Test("the failed branch returns the error")
    func failedBranch() async throws {
        let waiter = HeadWaiter()
        waiter.failed(CancellationError())

        let outcome = await waiter.wait()
        switch outcome {
        case .failed(let error):
            #expect(error is CancellationError)
        case .head:
            Issue.record("expected failed branch, got head")
        }
    }

    @Test("a second waiter is served the cached outcome")
    func secondWaiterIsCached() async throws {
        let waiter = HeadWaiter()
        let response = makeResponse()
        waiter.head(response)

        _ = await waiter.wait()
        let outcome = await waiter.wait()
        switch outcome {
        case .head(let returned):
            #expect(returned.url == response.url)
        case .failed:
            Issue.record("expected cached head branch, got failed")
        }
    }

    @Test("multiple parked waiters are all resumed")
    func multipleWaitersAreResumed() async throws {
        let waiter = HeadWaiter()
        let response = makeResponse()

        let first = Task { await waiter.wait() }
        let second = Task { await waiter.wait() }
        try? await Task.sleep(for: .milliseconds(10))
        waiter.head(response)

        let outcome1 = await first.value
        let outcome2 = await second.value
        switch (outcome1, outcome2) {
        case (.head(let r1), .head(let r2)):
            #expect(r1.url == r2.url)
        default:
            Issue.record("expected both waiters to resume with head")
        }
    }
}

// MARK: - HTTPBody streaming source

@Suite("Streaming HTTP body")
struct StreamingHTTPBodyTests {
    @Test("the iterator drains chunks and then returns nil")
    func iteratorYieldsChunksThenNil() async throws {
        let feed = StreamingBodyFeed()
        let body = HTTPBody(streaming: feed)

        feed.push(Data([1, 2]))
        feed.push(Data([3, 4]))
        feed.complete(error: nil)

        var iterator = body.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first == Data([1, 2]))
        let second = try await iterator.next()
        #expect(second == Data([3, 4]))
        let third = try await iterator.next()
        #expect(third == nil)
    }

    @Test("the iterator rethrows a failure after draining")
    func iteratorRethrowsFailure() async throws {
        let feed = StreamingBodyFeed()
        let body = HTTPBody(streaming: feed)

        feed.push(Data([9]))
        feed.complete(error: URLError(.networkConnectionLost))

        var iterator = body.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first == Data([9]))
        await #expect(throws: URLError.self) {
            _ = try await iterator.next()
        }
    }
}

#endif
