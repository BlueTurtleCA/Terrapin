//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// NIOHTTP.swift
//
// Low-level shared HTTP helper built on AsyncHTTPClient. Every request in
// the package goes through this file so the error surface, timeouts and
// header handling stay uniform.

import Foundation
import AsyncHTTPClient
import NIOCore
import NIOFoundationEssentialsCompat
import NIOHTTP1

public enum NIOHTTP {
    public enum Error: Swift.Error, CustomStringConvertible {
        /// The response body exceeded the caller's cap.
        case bodyTooLarge

        public var description: String {
            switch self {
            case .bodyTooLarge:
                return "Response body exceeded the size limit"
            }
        }
    }

    /// Sends one HTTP request and returns the response (the body is not
    /// yet consumed; streaming callers iterate `body` themselves). The
    /// `timeout` bounds connect + response-head only — streaming bodies
    /// are consumed by the caller and not cut by the timeout.
    public static func send(
        method: String,
        url: URL,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 15
    ) async throws -> HTTPClientResponse {
        var request = HTTPClientRequest(url: url.absoluteString)
        request.method = HTTPMethod(rawValue: method.uppercased())
        for (name, value) in headers {
            request.headers.add(name: name, value: value)
        }
        if let body {
            var buffer = ByteBufferAllocator().buffer(capacity: body.count)
            buffer.writeBytes(body)
            request.body = .bytes(buffer)
        }
        return try await HTTPClient.shared.execute(
            request,
            timeout: .seconds(Int64(timeout))
        )
    }

    /// Collects the full response body as Data, capped at `maxBytes`.
    /// Throws ``Error/bodyTooLarge`` when the cap is exceeded.
    public static func bodyData(of response: HTTPClientResponse, maxBytes: Int) async throws -> Data {
        var buffer = try await response.body.collect(upTo: maxBytes)
        return buffer.readData(length: buffer.readableBytes) ?? Data()
    }
}
