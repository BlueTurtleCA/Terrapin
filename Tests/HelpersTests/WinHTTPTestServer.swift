//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// WinHTTPTestServer.swift
//
// A minimal in-process HTTP/1.1 server for the WinHTTP transport tests
// (Windows only). It exists so the suite can prove the exact failure shape
// of swift-corelibs-foundation #5532 (large uploads) plus the timeout and
// cancellation semantics, without any external dependency.
//
// Hang-resistance is a first-class design constraint here - a test server
// that can wedge would take the whole suite with it:
//
// - The listen socket binds an ephemeral loopback port; nothing external.
// - One connection at a time on a serial background queue (the tests only
//   ever open one connection per server).
// - The accept loop blocks in accept(); stop() unblocks it with a single
//   wake connection instead of touching fd_set/select or closing a socket
//   another thread is blocked on (no handle-recycling races).
// - Connection I/O is plain blocking recv/send (the C smoke server's
//   pattern): loops end when the peer goes away, which the tests always
//   arrange via their own deadlines and cancels. Deliberately no
//   SO_RCVTIMEO/SO_SNDTIMEO - measured on this toolchain, setting them
//   made recv fail immediately with a bogus WSAETIMEDOUT (see the step-5
//   plan doc's verification log).
// - stop() only flips a flag and fires the wake connection: it never joins
//   a thread and never blocks. The accept loop closes the listen socket
//   when it exits.
//
// Winsock note: winsock2.h defines AF_INET/SOCK_STREAM/SOL_SOCKET/etc. as
// macros, which the Clang importer does not bring in; the values below are
// fixed by the socket API contract.

#if os(Windows)
import Foundation
import Synchronization
import WinSDK

/// Per-test response configuration for ``WinHTTPTestServer``.
struct WinHTTPTestServerBehavior: Sendable {
    /// Status code for the response line (default 200).
    var status: Int = 200
    /// Reason phrase (default "OK").
    var statusText: String = "OK"
    /// Extra response headers, sent verbatim (sorted for determinism).
    var responseHeaders: [String: String] = [:]
    /// Body chunks, sent in order after the head.
    var bodyChunks: [Data] = []
    /// Sleep before each chunk, in ms (0 = send back to back). Used to make
    /// streams trickle so interleaved delivery can be measured.
    var chunkDelayMs: Int = 0
    /// Respond with the request body instead of `bodyChunks`.
    var echoRequest: Bool = false
    /// Read the request, then never respond - the head-timeout test.
    var silent: Bool = false
    /// When non-nil, a request to this exact path gets a 301 redirect to
    /// `redirectTarget` on this server; other paths are served normally.
    /// Used by the WinHTTP redirect-following test.
    var redirectFrom: String? = nil
    var redirectTarget: String? = nil
}

/// What the server saw of one request. Snapshot via ``receivedSnapshot()``.
struct WinHTTPTestRequest: Sendable {
    var method: String = ""
    var path: String = ""
    /// Request line + headers, without the trailing CRLFCRLF.
    var head: String = ""
    var body = Data()
}

/// One in-process test server: binds an ephemeral loopback port in `init`
/// (so the port is known when init returns) and serves connections on a
/// background queue until ``stop()``.
final class WinHTTPTestServer: @unchecked Sendable {
    // MARK: Winsock constants (macros in winsock2.h - not imported)

    private static let afInet: Int32 = 2          // AF_INET
    private static let afInet6: Int32 = 23        // AF_INET6
    private static let sockStream: Int32 = 1     // SOCK_STREAM
    private static let ipProtoTCP: Int32 = 6     // IPPROTO_TCP
    private static let bufferBytes = 65_536

    private struct State {
        var running = true
        var listenSocket: SOCKET = 0
        var received = WinHTTPTestRequest()
        /// Send-completion timestamps of body chunks (interleaving asserts).
        var chunkSentAt: [Date] = []
    }

    private let lock = Mutex(State())
    private let behavior: WinHTTPTestServerBehavior
    private let ipv6: Bool
    private let queue = DispatchQueue(label: "terrapin.tests.winhttp.server")

    /// The bound ephemeral port. Valid once init returns.
    let port: UInt16

    init(behavior: WinHTTPTestServerBehavior = .init(), ipv6: Bool = false) {
        self.behavior = behavior
        self.ipv6 = ipv6

        // WSAStartup is refcounted; the test process never calls
        // WSACleanup (the refcount dying with the process is the cleanup).
        var wsaData = WSADATA()
        precondition(WinSDK.WSAStartup(0x0202, &wsaData) == 0, "WSAStartup failed")

        let sock = WinSDK.socket(
            ipv6 ? Self.afInet6 : Self.afInet, Self.sockStream, Self.ipProtoTCP)
        precondition(sock != Self.invalidSocket, "socket() failed: \(WinSDK.WSAGetLastError())")

        // Bind port 0 -> the OS picks an ephemeral port, so concurrent
        // servers (or a previous run's socket in TIME_WAIT) never collide.
        let bindResult: Int32
        let pickedPort: UInt16
        if ipv6 {
            var addr = sockaddr_in6()
            addr.sin6_family = 23 // AF_INET6 (the typedef is not imported)
            addr.sin6_port = 0
            addr.sin6_flowinfo = 0
            addr.sin6_scope_id = 0
            // The struct is zero-initialized; set the last byte for ::1.
            withUnsafeMutablePointer(to: &addr.sin6_addr) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: 16) { bytes in
                    bytes[15] = 1
                }
            }
            bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    WinSDK.bind(sock, $0, Self.sockLen6)
                }
            }
            precondition(bindResult == 0, "bind() failed: \(WinSDK.WSAGetLastError())")

            // Ask the OS which port it picked.
            var name = sockaddr_in6()
            var nameLen = Self.sockLen6
            let nameResult = withUnsafeMutablePointer(to: &name) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    WinSDK.getsockname(sock, $0, &nameLen)
                }
            }
            precondition(nameResult == 0, "getsockname() failed")
            pickedPort = name.sin6_port.bigEndian // network -> host order
        } else {
            var addr = sockaddr_in()
            addr.sin_family = 2 // AF_INET (the typedef is not imported; literal avoids the question)
            addr.sin_port = 0
            addr.sin_addr.S_un.S_addr = UInt32(0x7F000001).bigEndian // INADDR_LOOPBACK, network order
            bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    WinSDK.bind(sock, $0, Self.sockLen)
                }
            }
            precondition(bindResult == 0, "bind() failed: \(WinSDK.WSAGetLastError())")

            // Ask the OS which port it picked.
            var name = sockaddr_in()
            var nameLen = Self.sockLen
            let nameResult = withUnsafeMutablePointer(to: &name) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    WinSDK.getsockname(sock, $0, &nameLen)
                }
            }
            precondition(nameResult == 0, "getsockname() failed")
            pickedPort = name.sin_port.bigEndian // network -> host order
        }
        port = pickedPort

        let listenResult = WinSDK.listen(sock, 4)
        precondition(listenResult == 0, "listen() failed: \(WinSDK.WSAGetLastError())")

        lock.withLock { $0.listenSocket = sock }
        queue.async { [self] in self.acceptLoop() }
    }

    /// Snapshot of what the server received (safe after the test finishes).
    func receivedSnapshot() -> WinHTTPTestRequest {
        lock.withLock { $0.received }
    }

    /// Send-completion timestamps of the body chunks, in send order.
    func chunkSentAtSnapshot() -> [Date] {
        lock.withLock { $0.chunkSentAt }
    }

    /// Stops the server. Non-blocking by design: flips the running flag and
    /// fires one wake connection so a parked accept() returns. The accept
    /// loop closes the listen socket when it exits; the connection handler
    /// unwinds when its peer goes away. No joins, no waits.
    func stop() {
        let wasRunning = lock.withLock { state -> Bool in
            guard state.running else { return false }
            state.running = false
            return true
        }
        guard wasRunning else { return }

        let wake = WinSDK.socket(
            ipv6 ? Self.afInet6 : Self.afInet, Self.sockStream, Self.ipProtoTCP)
        guard wake != Self.invalidSocket else { return }
        if ipv6 {
            var addr = sockaddr_in6()
            addr.sin6_family = 23 // AF_INET6
            addr.sin6_port = UInt16(port).bigEndian
            addr.sin6_flowinfo = 0
            addr.sin6_scope_id = 0
            withUnsafeMutablePointer(to: &addr.sin6_addr) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: 16) { bytes in
                    bytes[15] = 1 // ::1
                }
            }
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    WinSDK.connect(wake, $0, Self.sockLen6)
                }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_family = 2 // AF_INET (the typedef is not imported; literal avoids the question)
            addr.sin_port = UInt16(port).bigEndian
            addr.sin_addr.S_un.S_addr = UInt32(0x7F000001).bigEndian // INADDR_LOOPBACK, network order
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    WinSDK.connect(wake, $0, Self.sockLen)
                }
            }
        }
        WinSDK.closesocket(wake)
    }

    /// Binds an ephemeral loopback port, then closes the socket without
    /// ever listening: connects to the returned port are refused instantly.
    /// Used by the connection-refused test.
    static func reserveClosedPort() -> UInt16 {
        var wsaData = WSADATA()
        precondition(WinSDK.WSAStartup(0x0202, &wsaData) == 0)
        let sock = WinSDK.socket(afInet, sockStream, ipProtoTCP)
        precondition(sock != Self.invalidSocket)
        var addr = sockaddr_in()
        addr.sin_family = 2 // AF_INET
        addr.sin_port = 0
        addr.sin_addr.S_un.S_addr = UInt32(0x7F000001).bigEndian // INADDR_LOOPBACK, network order
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                WinSDK.bind(sock, $0, Self.sockLen)
            }
        }
        precondition(bindResult == 0)
        var name = sockaddr_in()
        var nameLen = Self.sockLen
        _ = withUnsafeMutablePointer(to: &name) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                WinSDK.getsockname(sock, $0, &nameLen)
            }
        }
        let assigned = name.sin_port.bigEndian // network -> host order
        WinSDK.closesocket(sock)
        return assigned
    }

    // MARK: - Accept loop

    private func acceptLoop() {
        while true {
            let running = lock.withLock { $0.running }
            if !running { break }

            // Peer storage sized for the larger sockaddr_in6, so one buffer
            // serves both families (contents unused; accept writes the
            // socket family's address and sets peerLen).
            var peer = sockaddr_in6()
            var peerLen = Self.sockLen6
            let listen = lock.withLock { $0.listenSocket }
            let client = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    WinSDK.accept(listen, $0, &peerLen)
                }
            }

            // Re-check: a wake connection may have landed while this one was
            // being served.
            let stillRunning = lock.withLock { $0.running }
            if !stillRunning {
                if client != Self.invalidSocket { WinSDK.closesocket(client) }
                break
            }
            if client == Self.invalidSocket {
                // The listen socket went away or errored; nothing more to do.
                break
            }

            handleConnection(client)
        }
        let listen = lock.withLock { state -> SOCKET in
            let s = state.listenSocket
            state.listenSocket = 0
            return s
        }
        if listen != 0 { WinSDK.closesocket(listen) }
    }

    // MARK: - Connection handling

    private func handleConnection(_ client: SOCKET) {
        defer { WinSDK.closesocket(client) }

        // Read the request head until CRLFCRLF. TCP is a stream: the head
        // recv can swallow body bytes; the remainder is kept (dropping it
        // would desynchronise the body read).
        var accumulated = Data()
        var buffer = [UInt8](repeating: 0, count: Self.bufferBytes)
        var headRange: Range<Data.Index>?
        while headRange == nil {
            let n = buffer.withUnsafeMutableBufferPointer { ptr in
                WinSDK.recv(client, ptr.baseAddress, Int32(ptr.count), 0)
            }
            if n <= 0 { return } // peer gone before the head was complete
            accumulated.append(contentsOf: buffer[0..<Int(n)])
            headRange = accumulated.range(of: Data([13, 10, 13, 10]))
        }
        guard let headRange else { return }

        let headBytes = accumulated[accumulated.startIndex..<headRange.lowerBound]
        let leftover = accumulated.subdata(in: headRange.upperBound..<accumulated.endIndex)
        let headText = String(decoding: headBytes, as: UTF8.self)

        // Parse the request line and Content-Length.
        let lines = headText.components(separatedBy: "\r\n")
        let requestParts = (lines.first ?? "").split(separator: " ", maxSplits: 2)
        let method = requestParts.count >= 2 ? String(requestParts[0]) : ""
        let path = requestParts.count >= 2 ? String(requestParts[1]) : ""
        var contentLength = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon]
                .trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                contentLength = Int(
                    line[line.index(after: colon)...]
                        .trimmingCharacters(in: .whitespaces)
                ) ?? 0
            }
        }

        lock.withLock {
            $0.received = WinHTTPTestRequest(method: method, path: path,
                                             head: headText, body: leftover)
        }

        // Redirect mode: the configured path gets a 301 pointing at
        // redirectTarget on this server. The client is expected to follow it;
        // the target path is then served by the normal handler below (and
        // overwrites `received` - which is what the test asserts).
        if let from = behavior.redirectFrom,
           let target = behavior.redirectTarget, path == from {
            let redirectHead = "HTTP/1.1 301 Moved Permanently\r\n"
                + "Location: http://127.0.0.1:\(port)\(target)\r\n"
                + "Connection: close\r\n"
                + "Content-Length: 0\r\n"
                + "\r\n"
            _ = sendAll(client, Data(redirectHead.utf8))
            return
        }

        if behavior.silent {
            // The head-timeout test: read, record, never respond - but HOLD
            // the connection open, or WinHTTP would see a closed connection
            // and report a connection error instead of waiting for the head
            // that never comes.
            //
            // Plain blocking recv (the C smoke server's pattern): the loop
            // ends when the peer goes away - the client's head timeout
            // cancels the request, WinHTTP aborts, and recv returns 0/RST.
            // Deliberately NOT bounded by SO_RCVTIMEO: measured on this
            // toolchain, setting SO_RCVTIMEO made recv fail immediately with
            // a bogus WSAETIMEDOUT (10060) instead of waiting the configured
            // seconds (step-5 plan doc, verification log). The test's own
            // deadline bounds the suite even if a peer never leaves.
            var scratch = [UInt8](repeating: 0, count: 256)
            while true {
                let n = scratch.withUnsafeMutableBufferPointer { ptr in
                    WinSDK.recv(client, ptr.baseAddress, Int32(ptr.count), 0)
                }
                if n <= 0 { break }
            }
            return
        }

        // Read the remaining body bytes.
        var body = leftover
        while body.count < contentLength {
            let want = Int32(min(Self.bufferBytes, contentLength - body.count))
            let n = buffer.withUnsafeMutableBufferPointer { ptr in
                WinSDK.recv(client, ptr.baseAddress, want, 0)
            }
            if n <= 0 { break }
            body.append(contentsOf: buffer[0..<Int(n)])
        }
        lock.withLock { $0.received.body = body }

        // Compose the response.
        var chunks = behavior.bodyChunks
        if behavior.echoRequest {
            chunks = body.isEmpty ? [] : [body]
        }
        let isHead = method == "HEAD"
        let totalBody = chunks.reduce(0) { $0 + $1.count }

        var responseHead = "HTTP/1.1 \(behavior.status) \(behavior.statusText)\r\n"
        for (name, value) in behavior.responseHeaders.sorted(by: { $0.key < $1.key }) {
            responseHead += "\(name): \(value)\r\n"
        }
        responseHead += "Connection: close\r\n"
        responseHead += "Content-Length: \(isHead ? 0 : totalBody)\r\n"
        responseHead += "\r\n"

        guard sendAll(client, Data(responseHead.utf8)) else { return }
        if isHead { return }

        for chunk in chunks {
            if behavior.chunkDelayMs > 0 {
                Thread.sleep(forTimeInterval: Double(behavior.chunkDelayMs) / 1000)
            }
            guard sendAll(client, chunk) else { return }
            lock.withLock { $0.chunkSentAt.append(Date()) }
        }
    }

    /// Sends every byte or fails (a failed send means the peer is gone;
    /// the handler unwinds and the socket closes).
    private func sendAll(_ sock: SOCKET, _ data: Data) -> Bool {
        var sent = 0
        return data.withUnsafeBytes { raw in
            while sent < raw.count {
                let n = WinSDK.send(
                    sock,
                    raw.baseAddress!.advanced(by: sent)
                        .assumingMemoryBound(to: UInt8.self),
                    Int32(raw.count - sent), 0
                )
                if n <= 0 { return false }
                sent += Int(n)
            }
            return true
        }
    }

    // MARK: - Shared bits

    private static let sockLen: Int32 = Int32(MemoryLayout<sockaddr_in>.size)
    private static let sockLen6: Int32 = Int32(MemoryLayout<sockaddr_in6>.size)

    /// winsock2.h's INVALID_SOCKET is `(SOCKET)(~0)` - a macro, so not
    /// imported; the all-bits-one value is the same thing.
    private static var invalidSocket: SOCKET { .max }
}

#endif
