//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ACPToolCallUpdates.swift
//

import Foundation
import Stores

/// Emitters for the ACP session/update tool-call notifications.
extension ACPClientTools {
    /// Emits a tool_call session/update. When terminalId is provided the
    /// terminal is embedded in the tool call so the client displays its
    /// live output (ACP spec: Terminals > Embedding in Tool Calls).
    static func sendToolCall(
        sessionId: String,
        callId: String,
        name: String,
        title: String,
        status: String,
        kind: String = "execute",
        locations: [[String: Any]]? = nil,
        content: [[String: Any]]? = nil,
        terminalId: String? = nil,
        rawInput: [String: Any]? = nil,
        sendJSON: ([String: Any]) -> Void
    ) {
        var update: [String: Any] = [
            "sessionUpdate": "tool_call",
            "toolCallId": callId,
            "name": name,
            "title": title,
            "kind": kind,
            "status": status,
        ]
        if let locations {
            update["locations"] = locations
        }
        if let content {
            update["content"] = content
        }
        if let rawInput {
            update["rawInput"] = rawInput
        }
        if let terminalId {
            // The terminal block joins any other content blocks rather than
            // replacing them, so a call can embed a terminal and still carry
            // diffs or text content.
            var blocks = update["content"] as? [[String: Any]] ?? []
            blocks.append(["type": "terminal", "terminalId": terminalId])
            update["content"] = blocks
        }
        sendJSON([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionId,
                "update": update,
            ]
        ])
    }
    
    static func sendToolCallUpdate(
        sessionId: String,
        callId: String,
        status: String,
        title: String? = nil,
        locations: [[String: Any]]? = nil,
        content: [[String: Any]]? = nil,
        sendJSON: ([String: Any]) -> Void
    ) {
        var update: [String: Any] = [
            "sessionUpdate": "tool_call_update",
            "toolCallId": callId,
            "status": status,
        ]
        if let title {
            update["title"] = title
        }
        if let locations {
            update["locations"] = locations
        }
        if let content {
            update["content"] = content
        }
        sendJSON([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": sessionId,
                "update": update,
            ]
        ])
    }
    
    /// The diff content block for a tool call/update: the client renders it
    /// as the before/after of the file change. A nil oldText (new file) is
    /// serialized as null, matching the ACP diff shape.
    static func diffContent(path: String, oldText: String?, newText: String) -> [[String: Any]] {
        [
            [
                "type": "diff",
                "path": path,
                "oldText": oldText ?? NSNull(),
                "newText": newText
            ]
        ]
    }

    // MARK: - Session/Load Replay

    /// The character cap for a replayed tool result's text content: the
    /// persisted result can be a full file dump or test log, and replaying
    /// all of it would flood the client and the wire.
    static let replayContentLimit = 4_000

    /// The ACP `tool_call` `kind` for a replayed call, inferred from the
    /// tool name (the persisted history does not record the live kind).
    /// Mirrors the built-in tools' live presentation; unknown tools (e.g.
    /// MCP tools) fall back to `execute`, the default everywhere else.
    static func replayKind(for name: String) -> String {
        switch name {
        case "read_file", "list_directory":
            return "read"
        case "write_file", "edit_file", "move_file", "delete_file":
            return "edit"
        case "grep_file":
            return "search"
        case "web_search", "web_fetch":
            return "fetch"
        case "update_plan":
            return "think"
        default:
            return "execute"
        }
    }

    /// The `title` for a replayed call, mirroring the built-in tools' live
    /// presentation ("Reading File.swift", "Editing File.swift", ...) so a
    /// replayed session reads the way the original turn did. Unknown tools
    /// (e.g. MCP tools) fall back to the tool name plus its primary
    /// argument when there is one.
    static func replayTitle(name: String, arguments: [String: Any]?) -> String {
        func argString(_ key: String) -> String? {
            guard let value = arguments?[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        func baseName(_ key: String) -> String? {
            argString(key).map { URL(fileURLWithPath: $0).lastPathComponent }
        }
        switch name {
        case "read_file":
            if let fileName = baseName("path") { return "Reading \(fileName)" }
        case "write_file":
            if let fileName = baseName("path") { return "Writing \(fileName)" }
        case "edit_file":
            if let fileName = baseName("path") { return "Editing \(fileName)" }
        case "delete_file":
            if let fileName = baseName("path") { return "Deleting \(fileName)" }
        case "list_directory":
            if let dirName = baseName("path") { return "Listing \(dirName)" }
        case "move_file":
            if let fileName = baseName("path"), let newFileName = baseName("newPath") {
                return "Moving \(fileName) to \(newFileName)"
            }
        case "grep_file":
            if let query = argString("query") {
                let isRegex = arguments?["isRegex"] as? Bool ?? true
                let caseSensitive = arguments?["caseSensitive"] as? Bool ?? false
                let flags = "\(isRegex ? "-E" : "-F")\(caseSensitive ? "" : " -i")"
                return "grep \(flags) -e \(query)"
            }
        case "web_search":
            if let query = argString("query") { return "Searching for '\(query)'" }
        case "web_fetch":
            if let url = argString("url") { return "Fetching URL \(url)" }
        case "run_command":
            if let command = argString("command") {
                if let commandArgs = arguments?["args"] as? [String], !commandArgs.isEmpty {
                    return command + " " + commandArgs.joined(separator: " ")
                }
                return command
            }
        default:
            break
        }
        for key in ["path", "command", "query", "url", "pattern"] {
            if let value = arguments?[key] as? String, !value.isEmpty {
                return "\(name) \(value)"
            }
        }
        return name
    }

    /// Parses a ToolCall's raw JSON arguments string into an object for
    /// `rawInput`; nil when the string is not a JSON object.
    static func parseToolArguments(_ arguments: String) -> [String: Any]? {
        guard let data = arguments.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
                as? [String: Any]
        else { return nil }
        return object
    }

    /// Truncates a replayed tool result to `replayContentLimit`, marking
    /// the cut with a note.
    static func truncateForReplay(_ text: String) -> String {
        guard text.count > replayContentLimit else { return text }
        return String(text.prefix(replayContentLimit)) + "\n… [truncated for replay]"
    }

    /// Replays one persisted tool call as a completed `tool_call` update.
    /// The persisted history retains only the call's id, name, raw
    /// arguments, and result text, so the replay is best-effort: the kind
    /// is inferred, the status is settled at `completed`, and live-only
    /// state (terminal blocks, diffs, permission flows) is omitted.
    public static func sendReplayToolCall(
        sessionId: String,
        call: ToolCall,
        sendJSON: ([String: Any]) -> Void
    ) {
        let arguments = parseToolArguments(call.function.arguments)
        sendToolCall(
            sessionId: sessionId,
            callId: call.id,
            name: call.function.name,
            title: replayTitle(name: call.function.name, arguments: arguments),
            status: "completed",
            kind: replayKind(for: call.function.name),
            rawInput: arguments,
            sendJSON: sendJSON
        )
    }

    /// Replays one persisted tool result as a completed `tool_call_update`
    /// carrying the (truncated) result text.
    public static func sendReplayToolResult(
        sessionId: String,
        callId: String,
        text: String,
        sendJSON: ([String: Any]) -> Void
    ) {
        sendToolCallUpdate(
            sessionId: sessionId,
            callId: callId,
            status: "completed",
            content: [
                [
                    "type": "content",
                    "content": [
                        "type": "text",
                        "text": truncateForReplay(text)
                    ]
                ]
            ],
            sendJSON: sendJSON
        )
    }
}
