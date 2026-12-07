//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// ClientKindTests.swift
//

import Foundation
import Testing
import Stores

@Suite("ClientKind detection")
struct ClientKindTests {
    @Test("clientInfo naming Android Studio selects the androidstudio client")
    func androidStudioName() {
        let kind = ClientKind.detect(
            clientInfo: ["name": "Android Studio", "title": "Android Studio"],
            environment: [:]
        )
        #expect(kind == .androidstudio)
    }

    @Test("clientInfo with android in the title selects the androidstudio client")
    func androidStudioTitle() {
        let kind = ClientKind.detect(
            clientInfo: ["name": "Studio", "title": "Android Studio"],
            environment: [:]
        )
        #expect(kind == .androidstudio)
    }

    @Test("clientInfo naming Snail selects the snail client")
    func snailName() {
        let kind = ClientKind.detect(
            clientInfo: ["name": "snail", "title": "Snail"],
            environment: [:]
        )
        #expect(kind == .snail)
    }

    @Test("xcode detection takes precedence over android")
    func xcodePrecedence() {
        // Xcode never runs on Windows, so detection skips the Xcode checks
        // there (see ClientKind.detect).
        #if os(Windows)
        return
        #endif
        let kind = ClientKind.detect(
            clientInfo: ["name": "Xcode", "title": "Xcode"],
            environment: [:]
        )
        #expect(kind == .xcode)
    }

    @Test("unrecognized names stay generic")
    func genericName() {
        let kind = ClientKind.detect(
            clientInfo: ["name": "Zed"],
            environment: [:]
        )
        #expect(kind == .generic(name: "Zed"))
    }

    @Test("an unidentified client uses the configured fallback")
    func fallback() {
        // On Windows, an unidentified client coerces the fallback to generic
        // so the generic (non-Xcode) system prompt is used.
        #if os(Windows)
        return
        #endif
        let kind = ClientKind.detect(
            clientInfo: nil,
            environment: [:],
            fallback: .androidstudio
        )
        #expect(kind == .androidstudio)
    }
}
