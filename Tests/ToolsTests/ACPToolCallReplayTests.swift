//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ACPToolCallReplayTests.swift
//

import Foundation
import Stores
import Testing

@testable import Tools

/// Collects the `update` payloads of every session/update notification.
private final class UpdateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _updates: [[String: Any]] = []

    func record(_ json: [String: Any]) {
        guard json["method"] as? String == "session/update",
            let params = json["params"] as? [String: Any],
            let update = params["update"] as? [String: Any]
        else { return }
        lock.lock()
        defer { lock.unlock() }
        _updates.append(update)
    }

    var updates: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return _updates
    }
}

@Suite("ACP tool-call replay")
struct ACPToolCallReplayTests {
    private func makeCall(
        id: String = "call_1",
        name: String = "read_file",
        arguments: String = "{\"path\": \"foo.swift\"}"
    ) -> ToolCall {
        ToolCall(
            id: id,
            function: FunctionCall(name: name, arguments: arguments)
        )
    }

    @Test("Replayed tool calls carry inferred kind, settled status, and rawInput")
    func replayToolCall() {
        let recorder = UpdateRecorder()
        ACPClientTools.sendReplayToolCall(
            sessionId: "s1",
            call: makeCall(),
            sendJSON: recorder.record
        )

        let updates = recorder.updates
        #expect(updates.count == 1)
        let update = try! #require(updates.first)
        #expect(update["sessionUpdate"] as? String == "tool_call")
        #expect(update["toolCallId"] as? String == "call_1")
        #expect(update["name"] as? String == "read_file")
        #expect(update["kind"] as? String == "read")
        #expect(update["status"] as? String == "completed")
        #expect(update["title"] as? String == "Reading foo.swift")
        #expect((update["rawInput"] as? [String: Any])?["path"] as? String == "foo.swift")
    }

    @Test("Kind inference mirrors the built-in tools' live presentation")
    func kindInference() {
        #expect(ACPClientTools.replayKind(for: "read_file") == "read")
        #expect(ACPClientTools.replayKind(for: "list_directory") == "read")
        #expect(ACPClientTools.replayKind(for: "edit_file") == "edit")
        #expect(ACPClientTools.replayKind(for: "write_file") == "edit")
        #expect(ACPClientTools.replayKind(for: "move_file") == "edit")
        #expect(ACPClientTools.replayKind(for: "delete_file") == "edit")
        #expect(ACPClientTools.replayKind(for: "grep_file") == "search")
        #expect(ACPClientTools.replayKind(for: "web_search") == "fetch")
        #expect(ACPClientTools.replayKind(for: "web_fetch") == "fetch")
        #expect(ACPClientTools.replayKind(for: "update_plan") == "think")
        #expect(ACPClientTools.replayKind(for: "run_command") == "execute")
        #expect(ACPClientTools.replayKind(for: "some_mcp_tool") == "execute")
    }

    @Test("Replay titles mirror the built-in tools' live presentation")
    func replayTitles() {
        #expect(
            ACPClientTools.replayTitle(name: "read_file", arguments: ["path": "src/foo.swift"])
                == "Reading foo.swift"
        )
        #expect(
            ACPClientTools.replayTitle(name: "write_file", arguments: ["path": "foo.swift"])
                == "Writing foo.swift"
        )
        #expect(
            ACPClientTools.replayTitle(name: "edit_file", arguments: ["path": "foo.swift"])
                == "Editing foo.swift"
        )
        #expect(
            ACPClientTools.replayTitle(name: "delete_file", arguments: ["path": "foo.swift"])
                == "Deleting foo.swift"
        )
        #expect(
            ACPClientTools.replayTitle(name: "list_directory", arguments: ["path": "src"])
                == "Listing src"
        )
        #expect(
            ACPClientTools.replayTitle(
                name: "move_file",
                arguments: ["path": "a.swift", "newPath": "b.swift"]
            ) == "Moving a.swift to b.swift"
        )
        #expect(
            ACPClientTools.replayTitle(
                name: "grep_file",
                arguments: ["query": "foo", "caseSensitive": true]
            ) == "grep -E -e foo"
        )
        #expect(
            ACPClientTools.replayTitle(name: "web_search", arguments: ["query": "swift"])
                == "Searching for 'swift'"
        )
        #expect(
            ACPClientTools.replayTitle(
                name: "web_fetch",
                arguments: ["url": "https://example.com"]
            ) == "Fetching URL https://example.com"
        )
        #expect(
            ACPClientTools.replayTitle(
                name: "run_command",
                arguments: ["command": "git", "args": ["status", "-s"]]
            ) == "git status -s"
        )
        #expect(
            ACPClientTools.replayTitle(name: "run_command", arguments: ["command": "ls"])
                == "ls"
        )
    }

    @Test("Title falls back to the tool name plus primary argument when the nice form does not apply")
    func titleFallback() {
        #expect(
            ACPClientTools.replayTitle(name: "update_plan", arguments: ["entries": []])
                == "update_plan"
        )
        #expect(ACPClientTools.replayTitle(name: "web_search", arguments: nil) == "web_search")
        #expect(
            ACPClientTools.replayTitle(name: "read_file", arguments: [:]) == "read_file"
        )
        #expect(
            ACPClientTools.replayTitle(name: "some_mcp_tool", arguments: ["pattern": "x"])
                == "some_mcp_tool x"
        )
    }

    @Test("Unparsable arguments are dropped from rawInput")
    func unparsableArguments() {
        #expect(ACPClientTools.parseToolArguments("not json") == nil)
        #expect(ACPClientTools.parseToolArguments("[1, 2]") == nil)
        #expect(ACPClientTools.parseToolArguments("{\"a\": 1}")?["a"] as? Int == 1)
    }

    @Test("Replayed tool results carry the truncated result text")
    func replayToolResult() {
        let recorder = UpdateRecorder()
        ACPClientTools.sendReplayToolResult(
            sessionId: "s1",
            callId: "call_1",
            text: "file contents",
            sendJSON: recorder.record
        )

        let updates = recorder.updates
        #expect(updates.count == 1)
        let update = try! #require(updates.first)
        #expect(update["sessionUpdate"] as? String == "tool_call_update")
        #expect(update["toolCallId"] as? String == "call_1")
        #expect(update["status"] as? String == "completed")
        let block = try! #require(update["content"] as? [[String: Any]])
        #expect(block.first?["type"] as? String == "content")
        let content = try! #require(block.first?["content"] as? [String: Any])
        #expect(content["type"] as? String == "text")
        #expect(content["text"] as? String == "file contents")
    }

    @Test("Result text over the replay limit is truncated with a note")
    func truncation() {
        let short = String(repeating: "a", count: ACPClientTools.replayContentLimit)
        #expect(ACPClientTools.truncateForReplay(short) == short)

        let long = String(repeating: "a", count: ACPClientTools.replayContentLimit + 100)
        let truncated = ACPClientTools.truncateForReplay(long)
        #expect(truncated.hasSuffix("\n… [truncated for replay]"))
        #expect(truncated.count == ACPClientTools.replayContentLimit + "\n… [truncated for replay]".count)
    }
}