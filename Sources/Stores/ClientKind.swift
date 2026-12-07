//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ClientKind.swift
//

import Foundation

/// Identifies the ACP client connected to the server so the agent can adapt
/// its system prompt and toolset (e.g. Xcode MCP tools only make sense when
/// Xcode is driving the session).
public enum ClientKind: Sendable, Hashable {
    /// Xcode 27, which declares its own MCP server per session.
    case xcode
    /// Android Studio, which drives sessions in Android/Gradle projects.
    case androidstudio
    /// Snail, the Rust TUI ACP client.
    case snail
    /// Any other ACP client (VS Code, Zed, JetBrains, ...).
    case generic(name: String)

    /// Detects the connecting client from the `initialize` request's
    /// `clientInfo` field, falling back to Xcode-specific environment
    /// variables, then to `fallback`.
    public static func detect(
        clientInfo: [String: Any]?,
        environment: [String: String],
        fallback: ClientKind = .xcode
    ) -> ClientKind {
        let name = clientInfo?["name"] as? String ?? ""
        let title = clientInfo?["title"] as? String ?? ""
        let identity = (name + " " + title).lowercased()

        // Xcode only runs on Apple platforms, so on Windows the client can
        // never be Xcode: skip the Xcode checks and coerce the fallback to
        // generic, so the generic (non-Xcode) system prompt is used.
        // Android Studio runs everywhere, so its check is not platform-gated.
        #if os(Windows)
        let effectiveFallback: ClientKind = .generic(name: "unknown")
        #else
        let effectiveFallback = fallback
        if identity.contains("xcode") {
            return .xcode
        }

        // Xcode injects XCODE_* variables into the agent process environment.
        if environment.keys.contains(where: { $0.uppercased().contains("XCODE") }) {
            return .xcode
        }
        #endif

        if identity.contains("android") {
            return .androidstudio
        }

        // Snail runs everywhere (its CI covers macOS, Linux, and Windows),
        // so its check is not platform-gated.
        if identity.contains("snail") {
            return .snail
        }

        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard !trimmedName.isEmpty else { return effectiveFallback }
        return .generic(name: trimmedName)
    }
}
