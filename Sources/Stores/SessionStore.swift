//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// SessionStore.swift
//

import Foundation
import Logger

public actor SessionStore {
    private var workingDirs: [String: String] = [:]
    private var histories: [String: [ChatMessage]] = [:]
    // Last observed network state per session, used to inject a note into
    // the conversation when the machine goes offline or the connection is
    // restored.
    private var networkStates: [String: Bool] = [:]
    // Last observed local calendar day per session. Lets a turn notice the
    // day rolling over mid-session and inject the corrected date, since the
    // system prompt's date is fixed when the session's history is created.
    private var lastDates: [String: String] = [:]
    // The context window the agent believes the model has, recorded per
    // session so the persisted file shows what compaction was tuned to.
    private var contextWindows: [String: Int] = [:]
    // Last known context occupancy of the saved history, in tokens: measured
    // by the server when it reports usage, estimated after compaction. Lets
    // a new turn decide compaction from real numbers on its first check.
    private var lastUsageTokens: [String: Int] = [:]
    // The agent's current working plan per session, reported through the
    // update_plan tool. Re-injected into the history on compaction.
    private var plans: [String: [PlanEntry]] = [:]
    // Per-session model and reasoning-level selections (ACP session config
    // options), set via session/set_config_option. Nil means "use the
    // configured default".
    private var selectedModels: [String: String] = [:]
    private var selectedReasoningLevels: [String: String] = [:]
    private let sessionsDirectory: URL
    private let logger: Loggable
    
    public init(logger: Loggable, sessionsDirectory: URL? = nil) {
        self.logger = logger
        self.sessionsDirectory = sessionsDirectory ?? TerrapinPaths.sessionsDirectory
    }

    /// Retention period for persisted sessions, in days. Mirrors Claude
    /// Code's cleanupPeriodDays (default 30): sessions not updated within
    /// this window are removed.
    public static let sessionRetentionDays = 30
    
    private func normalizePath(_ rawPath: String) -> String {
        var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Strip file:// URI scheme if present
        if path.hasPrefix("file://") {
            if let url = URL(string: path) {
                path = url.path
            } else {
                path = String(path.dropFirst(7))
            }
        }

        // 2. Expand tilde (~) paths
        path = (path as NSString).expandingTildeInPath

        // 3. Strip SPM metadata directories
        if path.hasSuffix("/.swiftpm/xcode") {
            path = String(path.dropLast("/.swiftpm/xcode".count))
        } else if let index = path.range(of: "/.swiftpm/")?.lowerBound {
            path = String(path[..<index])
        }

        // 4. Strip .xcodeproj / .xcworkspace bundle paths if passed as CWD
        if path.hasSuffix(".xcodeproj") || path.hasSuffix(".xcworkspace") {
            path = (path as NSString).deletingLastPathComponent
        }

        // 5. Standardize path and resolve symlinks (/var -> /private/var)
        let fileURL = URL(filePath: path).standardizedFileURL.resolvingSymlinksInPath()
        path = fileURL.path

        // 6. Ensure NFC Unicode normalization for APFS filesystem compatibility
        return path.precomposedStringWithCanonicalMapping
    }
    
    // Set CWD when session/new or prompt comes in
    public func setCWD(_ cwd: String, for sessionId: String) {
        workingDirs[sessionId] = normalizePath(cwd)
        persist(sessionId)
    }
    
    // Retrieve CWD for a given session
    public func getCWD(for sessionId: String) -> String? {
        return workingDirs[sessionId]
    }
    
    // Last observed network state for a session (nil when never observed).
    public func networkState(for sessionId: String) -> Bool? {
        return networkStates[sessionId]
    }
    
    // Records the session's network state so the next turn can detect a
    // transition and notify the model.
    public func setNetworkState(_ online: Bool, for sessionId: String) {
        networkStates[sessionId] = online
        persist(sessionId)
    }
    
    // Last observed local calendar day for a session (nil when never
    // observed, including sessions persisted before this existed).
    public func lastDate(for sessionId: String) -> String? {
        return lastDates[sessionId]
    }

    // Records the session's calendar day so the next turn can detect the day
    // rolling over and notify the model.
    public func setLastDate(_ day: String, for sessionId: String) {
        lastDates[sessionId] = day
        persist(sessionId)
    }

    // The context window the agent believes the model has, so the persisted
    // session records the basis for its compaction threshold.
    public func contextWindow(for sessionId: String) -> Int? {
        return contextWindows[sessionId]
    }
    
    public func setContextWindow(_ window: Int, for sessionId: String) {
        contextWindows[sessionId] = window
        persist(sessionId)
    }
    
    // Last known context occupancy of the saved history (nil when the server
    // has not reported usage and no compaction has happened yet).
    public func lastUsageTokens(for sessionId: String) -> Int? {
        return lastUsageTokens[sessionId]
    }
    
    public func setLastUsageTokens(_ tokens: Int, for sessionId: String) {
        lastUsageTokens[sessionId] = tokens
        persist(sessionId)
    }

    // The agent's current working plan for the session, if it has reported
    // one through the update_plan tool.
    public func currentPlan(for sessionId: String) -> [PlanEntry]? {
        plans[sessionId]
    }

    public func setPlan(_ plan: [PlanEntry], for sessionId: String) {
        plans[sessionId] = plan
        persist(sessionId)
    }

    // The session's model selection, or nil to use the configured default.
    public func selectedModel(for sessionId: String) -> String? {
        selectedModels[sessionId]
    }

    public func setSelectedModel(_ model: String?, for sessionId: String) {
        selectedModels[sessionId] = model
        persist(sessionId)
    }

    // The session's reasoning-level selection, or nil to use the configured
    // default (no reasoning parameter sent to the server).
    public func selectedReasoningLevel(for sessionId: String) -> String? {
        selectedReasoningLevels[sessionId]
    }

    public func setSelectedReasoningLevel(_ level: String?, for sessionId: String) {
        selectedReasoningLevels[sessionId] = level
        persist(sessionId)
    }
    
    // Get chat history or fallback to standard system prompt
    public func getHistory(for sessionId: String, defaultSystemPrompt: String) -> [ChatMessage] {
        return histories[sessionId] ?? [
            ChatMessage(role: "system", content: defaultSystemPrompt)
        ]
    }
    
    // Save updated conversation history. Image attachments are stripped on
    // the way in: they are only useful to the model for the turn that
    // produced them, and persisting megabytes of base64 would bloat the
    // session file and re-send the image on every later turn.
    public func saveHistory(_ history: [ChatMessage], for sessionId: String) {
        histories[sessionId] = history.map { $0.strippingImages() }
        persist(sessionId)
    }

    /// Restores a session from disk (used by session/load). Returns true when
    /// the session was loaded into memory, either from disk or because it is
    /// already active in this process.
    public func loadSession(for sessionId: String) -> Bool {
        // Already active in this process (e.g. created via session/new earlier).
        if workingDirs[sessionId] != nil || histories[sessionId] != nil {
            return true
        }
        guard
            let data = try? Data(contentsOf: fileURL(for: sessionId)),
            let record = try? JSONDecoder().decode(SessionRecord.self, from: data)
        else {
            return false
        }
        if let cwd = record.cwd {
            workingDirs[sessionId] = cwd
        }
        if let state = record.networkState {
            networkStates[sessionId] = state
        }
        if let day = record.lastDate {
            lastDates[sessionId] = day
        }
        if let window = record.contextWindow {
            contextWindows[sessionId] = window
        }
        if let tokens = record.lastUsageTokens {
            lastUsageTokens[sessionId] = tokens
        }
        if let model = record.model {
            selectedModels[sessionId] = model
        }
        if let level = record.reasoningLevel {
            selectedReasoningLevels[sessionId] = level
        }
        plans[sessionId] = record.plan
        histories[sessionId] = record.history
        return true
    }

    /// Raw stored history for a session, or nil when the session has none.
    public func history(for sessionId: String) -> [ChatMessage]? {
        return histories[sessionId]
    }

    /// Removes session files not modified within the retention period.
    /// Called once per process start so stale sessions don't accumulate
    /// (the same startup sweep Claude Code performs).
    public func cleanupStaleSessions() {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else {
            return // No sessions directory yet; nothing to clean.
        }
        let cutoff = Date().addingTimeInterval(
            -Double(Self.sessionRetentionDays) * 86_400
        )
        for url in entries where url.pathExtension == "json" {
            let modified = try? url.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate
            if let modified, modified < cutoff {
                try? fileManager.removeItem(at: url)
                logger.debug("Removed stale session file \(url.lastPathComponent)")
            }
        }
    }

    /// Deletes a session's persisted state (used by session/delete). Silently
    /// succeeds when the session does not exist, per the ACP spec.
    public func deleteSession(for sessionId: String) {
        workingDirs[sessionId] = nil
        histories[sessionId] = nil
        networkStates[sessionId] = nil
        lastDates[sessionId] = nil
        contextWindows[sessionId] = nil
        lastUsageTokens[sessionId] = nil
        plans[sessionId] = nil
        selectedModels[sessionId] = nil
        selectedReasoningLevels[sessionId] = nil
        do {
            try FileManager.default.removeItem(at: fileURL(for: sessionId))
        } catch let error as NSError where
            error.domain == NSCocoaErrorDomain
            && error.code == NSFileNoSuchFileError
        {
            // Expected for unknown or already-deleted sessions.
        } catch {
            logger.debug("Failed to delete session \(sessionId): \(error)")
        }
    }

    // MARK: - Persistence

    /// On-disk representation of a session: working directory + chat history.
    private struct SessionRecord: Codable {
        var cwd: String?
        var history: [ChatMessage]
        var networkState: Bool?
        var lastDate: String?
        var contextWindow: Int?
        var lastUsageTokens: Int?
        var plan: [PlanEntry]?
        var model: String?
        var reasoningLevel: String?
    }

    /// File for a session. Session IDs are normally UUIDs, but clients may
    /// send arbitrary strings (e.g. "debug1" or "../escape"), so keep the
    /// file inside the sessions directory no matter what arrives.
    private func fileURL(for sessionId: String) -> URL {
        return sessionsDirectory.appendingPathComponent("\(sanitizeSessionId(sessionId)).json")
    }

    /// Maps a session id to a safe file name: only alphanumerics, '_', '-'
    /// survive, with anything else collapsed to '_'. Over-long ids are
    /// truncated with a stable hash of the full id so distinct ids don't
    /// collide. Windows reserved names (CON, PRN, AUX, NUL, COM1-9, LPT1-9)
    /// are prefixed with '_' so the file can be created at all.
    private func sanitizeSessionId(_ sessionId: String) -> String {
        var safe = ""
        safe.reserveCapacity(64)
        for c in sessionId {
            if c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-") {
                safe.append(c)
            } else {
                safe.append("_")
            }
        }
        if safe.isEmpty { safe = "unnamed" }
        if safe.count > 64 {
            // Long ids get truncated with a stable hash of the full id to
            // avoid collisions.
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in sessionId.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x100000001b3
            }
            safe = String(safe.prefix(56)) + "-" + String(hash, radix: 16)
        }
        let windowsReserved: Set<String> = [
            "CON", "PRN", "AUX", "NUL",
            "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
            "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
        ]
        guard !windowsReserved.contains(safe.uppercased()) else {
            return "_" + safe
        }
        return safe
    }

    /// Writes the session's current state to disk so a restarted process can
    /// restore it via session/load.
    private func persist(_ sessionId: String) {
        let record = SessionRecord(
            cwd: workingDirs[sessionId],
            history: histories[sessionId] ?? [],
            networkState: networkStates[sessionId],
            lastDate: lastDates[sessionId],
            contextWindow: contextWindows[sessionId],
            lastUsageTokens: lastUsageTokens[sessionId],
            plan: plans[sessionId],
            model: selectedModels[sessionId],
            reasoningLevel: selectedReasoningLevels[sessionId]
        )
        do {
            try FileManager.default.createDirectory(
                at: sessionsDirectory,
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(record)
            try data.write(to: fileURL(for: sessionId), options: .atomic)
        } catch {
            logger.debug("Failed to persist session \(sessionId): \(error)")
        }
    }
}
