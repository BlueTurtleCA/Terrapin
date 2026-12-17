//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// MCPStdioClient.swift
//

import Foundation
import Logger
import Stores

/// One entry of the ACP `mcpServers` parameter in a session/new or
/// session/load request (e.g. the "ide-tools" bridge Android Studio
/// declares per session).
public struct MCPServerDescriptor: Sendable {
    /// The transport a declared MCP server uses.
    public enum Transport: Sendable {
        /// Line-buffered JSON-RPC over a spawned process's stdio.
        case stdio(command: String, args: [String], env: [String: String])
        /// MCP Streamable HTTP (spec 2025-03-26): one POST per message,
        /// with an optional `Mcp-Session-Id` header.
        case http(url: String, headers: [String: String])
        /// Legacy MCP HTTP+SSE transport (spec 2024-11-05): a persistent
        /// event stream plus a POST endpoint.
        case sse(url: String, headers: [String: String])
    }

    public let name: String
    public let transport: Transport
    /// The session's working directory, used as the server process's cwd
    /// (stdio only).
    public let cwd: String?

    /// Convenience for the common case of a stdio server.
    public init(
        name: String,
        command: String,
        args: [String] = [],
        env: [String: String] = [:],
        cwd: String? = nil
    ) {
        self.name = name
        self.transport = .stdio(command: command, args: args, env: env)
        self.cwd = cwd
    }

    public init(name: String, transport: Transport, cwd: String? = nil) {
        self.name = name
        self.transport = transport
        self.cwd = cwd
    }

    // MARK: Convenience accessors

    /// The executable to spawn (stdio only).
    public var command: String? {
        if case .stdio(let command, _, _) = transport {
            return command
        }
        return nil
    }

    /// The process's arguments (stdio only).
    public var args: [String] {
        if case .stdio(_, let args, _) = transport {
            return args
        }
        return []
    }

    /// The process's extra environment variables (stdio only).
    public var env: [String: String] {
        if case .stdio(_, _, let env) = transport {
            return env
        }
        return [:]
    }

    /// The endpoint URL (http and sse only).
    public var url: String? {
        switch transport {
        case .http(let url, _):
            return url
        case .sse(let url, _):
            return url
        case .stdio:
            return nil
        }
    }

    /// The HTTP headers the client declares for the server (http and sse
    /// only), e.g. an Authorization bearer token.
    public var headers: [String: String] {
        switch transport {
        case .http(_, let headers):
            return headers
        case .sse(_, let headers):
            return headers
        case .stdio:
            return [:]
        }
    }

    /// Parses the `mcpServers` array out of ACP session params. Entries
    /// with a name and a usable command (stdio) or URL (http, sse) are
    /// kept; everything else (other flavors, malformed entries) is
    /// skipped. A missing type is treated as stdio when a command is
    /// present, so simpler clients still get their servers started. The ACP
    /// spec spells env and headers as lists of {name, value} objects; plain
    /// maps are accepted too for lenient clients.
    public static func parse(from params: [String: Any]?, cwd: String?) -> [MCPServerDescriptor] {
        guard let servers = params?["mcpServers"] as? [[String: Any]] else { return [] }
        var descriptors: [MCPServerDescriptor] = []
        for server in servers {
            let type = (server["type"] as? String)?.lowercased() ?? "stdio"

            switch type {
            case "stdio":
                guard
                    let name = server["name"] as? String,
                    let command = server["command"] as? String
                else { continue }

                descriptors.append(
                    MCPServerDescriptor(
                        name: name,
                        command: command,
                        args: (server["args"] as? [String]) ?? [],
                        env: Self.nameValuePairs(server["env"]),
                        cwd: cwd
                    )
                )

            case "http", "sse":
                guard
                    let name = server["name"] as? String,
                    let url = server["url"] as? String,
                    !url.isEmpty
                else { continue }

                let headers = Self.nameValuePairs(server["headers"])
                let transport: Transport =
                    type == "http"
                        ? .http(url: url, headers: headers)
                        : .sse(url: url, headers: headers)
                descriptors.append(
                    MCPServerDescriptor(name: name, transport: transport, cwd: cwd)
                )

            default:
                // Unknown flavor: skip.
                continue
            }
        }
        return descriptors
    }

    /// Reads an ACP name/value list (env, headers) as a map. The spec
    /// spells it as a list of {name, value} objects; a plain map is
    /// accepted too.
    private static func nameValuePairs(_ raw: Any?) -> [String: String] {
        if let entries = raw as? [[String: Any]] {
            var pairs: [String: String] = [:]
            for entry in entries {
                if let key = entry["name"] as? String,
                   let value = entry["value"] as? String
                {
                    pairs[key] = value
                }
            }
            return pairs
        }
        return (raw as? [String: String]) ?? [:]
    }
}

/// Failure to spawn a declared MCP server.
public enum MCPStdioClientError: Error, CustomStringConvertible {
    case executableNotFound(String)

    public var description: String {
        switch self {
        case .executableNotFound(let command):
            return "MCP executable not found: \(command)"
        }
    }
}

/// A client for one stdio MCP server declared by the ACP client (Xcode's
/// own MCP server, Android Studio's "ide-tools" bridge, ...). It carries
/// no client-specific retry logic; which tools the model is offered and
/// how they are presented is decided by the `MCPToolPolicy` (per ACP
/// client) supplied at construction.
///
/// The transport is line-buffered JSON-RPC over the process's stdio, per
/// the MCP stdio spec, and every read is deadline-bounded so a server that
/// never answers can never wedge the ACP stdin loop.
public actor MCPStdioClient: MCPClientHandle {
    /// Handshake reads (initialize, tools/list) give up after this long.
    private let handshakeTimeout: TimeInterval
    /// Tool calls may run long IDE operations (builds, tests).
    private let toolCallTimeout: TimeInterval

    private let descriptor: MCPServerDescriptor
    private let logger: Loggable
    private let debugLog: Bool
    /// The connected client's policy for this server's tools (allowlist +
    /// presentation).
    private let policy: MCPToolPolicy
    /// The server's statement about the model's vision support (nil when it
    /// does not report it); gates the policy's vision-required tools in
    /// definitions().
    private let supportsVision: Bool?

    private var process: Process?
    private var inputPipe: Pipe?
    private var outputPipe: Pipe?
    private var transport: LineTransport?
    private var tools: [ToolDefinition] = []
    /// Human-facing `title` per tool name, as advertised by the server's
    /// `tools/list`; nil entries fall back to the tool name.
    private var toolTitles: [String: String] = [:]
    private var nextRequestId = 1000
    private var started = false
    /// True once the server answered `initialize` with a result. Gates the
    /// `notifications/initialized` step and tools/list so a dead server is
    /// never waited out a second time.
    private var handshakeSucceeded = false

    public init(
        descriptor: MCPServerDescriptor,
        logger: Loggable,
        debugLog: Bool = false,
        policy: MCPToolPolicy = .unrestricted,
        supportsVision: Bool? = nil,
        handshakeTimeout: TimeInterval = 10,
        toolCallTimeout: TimeInterval = 600
    ) {
        self.descriptor = descriptor
        self.logger = logger
        self.debugLog = debugLog
        self.policy = policy
        self.supportsVision = supportsVision
        self.handshakeTimeout = handshakeTimeout
        self.toolCallTimeout = toolCallTimeout
    }

    /// True once `start()` has spawned the server process.
    public var isStarted: Bool { started }
    public var serverName: String { descriptor.name }

    /// The tools offered to the model: the advertised tools narrowed by
    /// the policy allowlist (and by the policy's vision-required set when
    /// the model does not support vision).
    public func definitions() async -> [ToolDefinition] {
        tools.filter { policy.isAllowed($0.function.name, supportsVision: supportsVision) }
    }

    /// Every tool name the server advertises, unfiltered by the policy.
    public func advertisedToolNames() async -> [String] {
        tools.map { $0.function.name }
    }

    /// Spawns the server process and runs the MCP handshake
    /// (initialize → notifications/initialized). A server that starts but
    /// never answers is kept running but yields no tools: the initialized
    /// notification is skipped and fetchTools() short-circuits instead of
    /// waiting out another full timeout. Only an unresolvable executable
    /// throws.
    public func start() throws {
        guard case .stdio(let command, let args, let env) = descriptor.transport else {
            preconditionFailure("MCPStdioClient requires a stdio transport")
        }
        guard let executable = Self.resolveExecutable(command) else {
            throw MCPStdioClientError.executableNotFound(command)
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = args
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in env {
            environment[key] = value
        }
        process.environment = environment
        if let cwd = descriptor.cwd, !cwd.isEmpty {
            process.currentDirectoryURL = URL(filePath: cwd)
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe

        try process.run()

        self.process = process
        self.inputPipe = inPipe
        self.outputPipe = outPipe
        self.transport = LineTransport(handle: outPipe.fileHandleForReading)
        started = true

        // Step 1 of the MCP handshake. The server's response carries the
        // negotiated protocol version; we do not act on it.
        let initRequest: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "initialize",
            "params": [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "Terrapin", "version": "1.0.0"],
            ],
        ]
        let initResponse = sendRPC(initRequest, timeout: handshakeTimeout)
        handshakeSucceeded = initResponse?["result"] != nil
        if !handshakeSucceeded {
            logger.debug("MCP server '\(descriptor.name)': no response to initialize")
        }

        // Step 2: the mandatory initialized notification. Only sent when the
        // server actually answered initialize; otherwise there is nothing
        // further to negotiate.
        if handshakeSucceeded {
            sendLine([
                "jsonrpc": "2.0",
                "method": "notifications/initialized",
            ])
        }
    }

    /// Fetches every tool the server advertises (tools/list), unfiltered
    /// by the policy allowlist (see definitions() and advertisedToolNames()).
    @discardableResult
    public func fetchTools() async -> [ToolDefinition] {
        // The server never completed the handshake, so a tools/list request
        // would only wait out the full handshake timeout again. Fail fast
        // with no tools.
        guard handshakeSucceeded else { return [] }

        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "tools/list",
        ]
        guard
            let response = sendRPC(request, timeout: handshakeTimeout),
            let result = response["result"] as? [String: Any],
            let toolsArray = result["tools"] as? [[String: Any]]
        else {
            return []
        }

        var definitions: [ToolDefinition] = []
        var titles: [String: String] = [:]
        for toolDict in toolsArray {
            guard
                let name = toolDict["name"] as? String,
                let inputSchema = toolDict["inputSchema"] as? [String: Any],
                let schemaData = try? JSONSerialization.data(withJSONObject: inputSchema),
                let parameters = try? JSONDecoder().decode(
                    [String: AnySendable].self,
                    from: schemaData
                )
            else { continue }
            definitions.append(
                ToolDefinition(
                    function: FunctionDefinition(
                        name: name,
                        description: toolDict["description"] as? String ?? "",
                        parameters: parameters
                    )
                )
            )
            if let title = toolDict["title"] as? String, !title.isEmpty {
                titles[name] = title
            }
        }

        self.tools = definitions
        self.toolTitles = titles
        return definitions
    }

    public func execute(
        name: String,
        argsJSON: String,
        cwd: String,
        sessionId: String,
        sendJSON: ([String: Any]) -> Void
    ) async -> ToolResult {
        let callId = "call_" + UUID().uuidString
        let category = policy.category(for: name, advertisedTitle: toolTitles[name])
        sendJSON([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionId,
                "update": [
                    "sessionUpdate": "tool_call",
                    "toolCallId": callId,
                    "name": name,
                    "title": category.title,
                    "kind": category.kind,
                    "status": "in_progress"
                ]
            ]
        ])

        let (text, image, isFailure) = performToolCall(name: name, argsJSON: argsJSON)
        if debugLog {
            Self.appendDebugLog(server: descriptor.name, name: name, argsJSON: argsJSON, result: text)
        }

        sendJSON([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionId,
                "update": [
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": callId,
                    "status": isFailure ? "failed" : "completed"
                ]
            ]
        ])

        return ToolResult(text: text, image: image)
    }

    /// Terminates the server process and releases its pipes.
    public func stop() {
        if let process, process.isRunning {
            process.terminate()
        }
        transport?.cancel()
        process = nil
        inputPipe = nil
        outputPipe = nil
        transport = nil
        started = false
    }

    deinit {
        process?.terminate()
    }

    // MARK: - Tool Calls

    /// One invisible tools/call round-trip: the raw text result, with a
    /// failure prefix when the call did not succeed.
    public func callTool(name: String, argsJSON: String) async -> String {
        let (text, _, isFailure) = performToolCall(name: name, argsJSON: argsJSON)
        guard isFailure else { return text }
        return text.hasPrefix("Error") ? text : "Error: \(text)"
    }

    private func performToolCall(name: String, argsJSON: String)
        -> (text: String, image: ImageAttachment?, isFailure: Bool)
    {
        let argsDict: [String: Any] =
            (try? JSONSerialization.jsonObject(
                with: argsJSON.data(using: .utf8) ?? Data()
            ) as? [String: Any]) ?? [:]

        let request: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextID(),
            "method": "tools/call",
            "params": [
                "name": name,
                "arguments": argsDict,
            ],
        ]

        guard let response = sendRPC(request, timeout: toolCallTimeout) else {
            return ("Error: No response from MCP server '\(descriptor.name)'", nil, true)
        }

        if let error = response["error"] as? [String: Any] {
            let message = error["message"] as? String ?? Self.jsonString(error)
            return ("Error executing tool '\(name)': \(message)", nil, true)
        }

        guard let result = response["result"] as? [String: Any] else {
            return ("Error: Invalid content returned by tool '\(name)'", nil, true)
        }

        var textLines: [String] = []
        var image: ImageAttachment?
        if let content = result["content"] as? [[String: Any]] {
            for entry in content {
                switch entry["type"] as? String {
                case "text":
                    if let text = entry["text"] as? String {
                        textLines.append(text)
                    }
                case "image":
                    // MCP image content: base64 data + mimeType. Attach the
                    // first one so a vision model can see it.
                    if image == nil,
                       let data = entry["data"] as? String,
                       let mimeType = entry["mimeType"] as? String
                    {
                        image = ImageAttachment(
                            mimeType: mimeType,
                            base64: data,
                            source: "mcp:\(descriptor.name)"
                        )
                    }
                default:
                    break
                }
            }
        }

        var text = textLines.joined(separator: "\n")
        if text.isEmpty, let structured = result["structuredContent"] {
            text = Self.jsonString(structured)
        }
        if text.isEmpty, image == nil {
            return ("Error: Invalid content returned by tool '\(name)'", nil, true)
        }

        let isFailure = (result["isError"] as? Bool) == true
        return (text, image, isFailure)
    }

    // MARK: - Low-Level Line-Buffered JSON-RPC Transport

    private func nextID() -> Int {
        nextRequestId += 1
        return nextRequestId
    }

    private func sendLine(_ json: [String: Any]) {
        // Slashes stay unescaped so method names like tools/list appear
        // verbatim on the wire.
        guard
            let inputPipe,
            let data = try? JSONSerialization.data(
                withJSONObject: json,
                options: [.withoutEscapingSlashes]
            )
        else { return }
        var line = data
        line.append(0x0A)
        inputPipe.fileHandleForWriting.write(line)
    }

    /// Sends a request and returns the response matching its id.
    /// Server-to-client requests (e.g. ping) are answered with an empty
    /// result so the server never blocks on us; notifications and non-JSON
    /// lines are skipped. Returns nil on timeout or EOF.
    private func sendRPC(_ request: [String: Any], timeout: TimeInterval) -> [String: Any]? {
        guard let transport, let id = request["id"] as? Int else { return nil }
        sendLine(request)

        while let raw = transport.readLine(timeout: timeout) {
            guard let json = try? JSONSerialization.jsonObject(with: raw) as? [String: Any]
            else { continue }

            if let method = json["method"] as? String {
                if let responseId = json["id"] {
                    logger.debug(
                        "MCP '\(descriptor.name)': answering server request '\(method)' with an empty result"
                    )
                    sendLine([
                        "jsonrpc": "2.0",
                        "id": responseId,
                        "result": [:],
                    ])
                }
                // A server notification has nothing to do.
                continue
            }

            if let responseId = json["id"] as? Int {
                return responseId == id ? json : nil
            }
        }
        return nil
    }

    /// Resolves a command to an absolute executable URL. Commands containing
    /// a path separator must point at an existing file; bare names are
    /// searched through $PATH the way a shell would (e.g. "nc" → /usr/bin/nc
    /// on POSIX, "nc" → C:\\Tools\\nc.exe on Windows).
    static func resolveExecutable(_ command: String) -> URL? {
        #if os(Windows)
        let pathSeparator: Character = ";"
        let extensions: [String] = ["", ".exe", ".cmd", ".bat"]
        #else
        let pathSeparator: Character = ":"
        let extensions: [String] = [""]
        #endif

        if command.contains("/") || command.contains("\\") {
            var isDirectory: ObjCBool = false
            guard
                FileManager.default.fileExists(atPath: command, isDirectory: &isDirectory),
                !isDirectory.boolValue
            else { return nil }
            return URL(filePath: command)
        }
        guard let path = ProcessInfo.processInfo.environment["PATH"] else { return nil }
        for directory in path.split(separator: pathSeparator) {
            for ext in extensions {
                let candidate = URL(filePath: String(directory)).appendingPathComponent(command + ext)
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                   !isDirectory.boolValue
                {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Appends a record for a server tool call to ~/.terrapin/logs/
    /// mcp_stdio.log so the raw MCP response for every tool operation can
    /// be inspected. Only called when debugLog is enabled.
    private static func appendDebugLog(
        server: String,
        name: String,
        argsJSON: String,
        result: String
    ) {
        let directory = TerrapinPaths.logsDirectory
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        let logURL = directory.appendingPathComponent("mcp_stdio.log")

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let flattenedArgs = argsJSON.replacingOccurrences(of: "\n", with: " ")
        let flattenedResult = result.replacingOccurrences(of: "\n", with: " \\n ")
        let record = """
        [\(timestamp)] \(server)/\(name)
          args: \(flattenedArgs)
          result: \(flattenedResult)

        """

        guard let data = record.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: logURL.path),
           let handle = try? FileHandle(forWritingTo: logURL)
        {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: logURL)
        }
    }

    private static func jsonString(_ object: Any) -> String {
        guard
            let data = try? JSONSerialization.data(withJSONObject: object),
            let string = String(data: data, encoding: .utf8)
        else { return String(describing: object) }
        return string
    }
}

// MARK: - Line Transport

/// Shared state for the pipe reader worker thread. Kept separate from
/// `LineTransport` so the worker thread can be created in `init` without
/// capturing `self` (which escapes Swift's init-time restrictions).
private final class LineTransportReader: @unchecked Sendable {
    let handle: FileHandle
    let condition = NSCondition()
    var buffer = Data()
    var isEOF = false
    var cancelled = false

    init(handle: FileHandle) {
        self.handle = handle
    }

    func readerLoop() {
        while !cancelled && !isEOF {
            // `availableData` blocks until at least one byte is available;
            // it returns an empty buffer at EOF. Available on both POSIX and
            // Windows (where `fileDescriptor` is not).
            let chunk = handle.availableData
            condition.lock()
            if chunk.isEmpty {
                isEOF = true
            } else {
                buffer.append(chunk)
            }
            condition.broadcast()
            condition.unlock()
            if isEOF { return }
        }
    }
}

/// Line-buffered reader for a spawned server's output pipe with
/// deadline-bounded reads.
private final class LineTransport: @unchecked Sendable {
    private let reader: LineTransportReader
    private let readerThread: Thread

    init(handle: FileHandle) {
        let reader = LineTransportReader(handle: handle)
        self.reader = reader
        let thread = Thread { [reader] in reader.readerLoop() }
        thread.name = "terrapin.mcp-stdio"
        self.readerThread = thread
        thread.start()
    }

    /// The next complete line (without its newline), or nil on EOF with an
    /// empty buffer or when the deadline elapses.
    func readLine(timeout: TimeInterval) -> Data? {
        reader.condition.lock()
        defer { reader.condition.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let newline = reader.buffer.firstIndex(of: 0x0A) {
                let line = reader.buffer[..<newline]
                reader.buffer.removeSubrange(..<reader.buffer.index(after: newline))
                return Data(line)
            }
            if reader.isEOF {
                let remainder = reader.buffer
                reader.buffer.removeAll()
                return remainder.isEmpty ? nil : remainder
            }
            if !reader.condition.wait(until: deadline) {
                return nil
            }
        }
    }

    /// Wakes any waiting reader and tears the read down. The worker thread
    /// may remain blocked in availableData until the process's output pipe
    /// closes; it is cheap and is terminated with the process.
    func cancel() {
        reader.condition.lock()
        reader.cancelled = true
        reader.isEOF = true
        reader.condition.broadcast()
        reader.condition.unlock()
    }
}
