//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// DateNoteTests.swift
//

import Foundation
import Testing

@testable import Helpers

@Suite("DateNote")
struct DateNoteTests {
    /// The weekday names an index of `Calendar.weekday` (1...7) maps to.
    private static let weekdayNames = [
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
    ]

    /// Builds a UTC calendar, optionally at a fixed offset. Fixed offsets
    /// rather than IANA zone identifiers: swift-corelibs-Foundation does not
    /// resolve named zones on Windows (`TimeZone(identifier:)` returns nil
    /// for them), while production always uses `.current`, which the host
    /// fills from the OS zone.
    private func calendar(secondsFromGMT seconds: Int = 0) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: seconds)!
        return calendar
    }

    /// Builds an instant from components read in a UTC calendar, so the test
    /// data is independent of the host's timezone.
    private func date(
        secondsFromGMT seconds: Int = 0,
        year: Int,
        month: Int,
        day: Int,
        hour: Int = 14
    ) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = 30
        components.second = 0
        return calendar(secondsFromGMT: seconds).date(from: components)!
    }

    /// The weekday name `calendar` reports for `date`.
    private func weekdayName(of date: Date, calendar: Calendar) -> String {
        let weekday = calendar.dateComponents([.weekday], from: date).weekday ?? 1
        return Self.weekdayNames[weekday - 1]
    }

    /// The day and weekday parts of a rendered description.
    private func split(_ described: String) -> (day: String, weekday: String) {
        guard let open = described.firstIndex(of: "("), let close = described.firstIndex(of: ")") else {
            return (described, "")
        }
        return (
            String(described[..<open]).trimmingCharacters(in: .whitespaces),
            String(described[described.index(after: open)..<close])
        )
    }

    @Test func dayKeyIsTheCalendarDay() {
        #expect(DateNote.dayKey(date(year: 2026, month: 7, day: 22), calendar: calendar()) == "2026-07-22")
    }

    @Test func dayKeyFollowsTheCalendarTimeZone() {
        // 02:30 UTC on the 23rd is still the 22nd thirteen hours back.
        let now = date(year: 2026, month: 7, day: 23, hour: 2)
        #expect(
            DateNote.dayKey(now, calendar: calendar(secondsFromGMT: -13 * 3600)) == "2026-07-22"
        )
    }

    @Test func describeRendersDayWeekdayAndOffset() {
        let utc = date(year: 2026, month: 7, day: 22)
        let described = DateNote.describe(utc, calendar: calendar())
        let parts = split(described)
        #expect(parts.day == "2026-07-22")
        #expect(parts.weekday == weekdayName(of: utc, calendar: calendar()))
        #expect(described.hasSuffix("UTC"))
    }

    @Test func describeCarriesANegativeOffset() {
        #expect(
            DateNote.describe(
                date(secondsFromGMT: -8 * 3600, year: 2026, month: 7, day: 22),
                calendar: calendar(secondsFromGMT: -8 * 3600)
            ) == "2026-07-22 (Wednesday) UTC-08:00"
        )
    }

    @Test func describeCarriesAPositiveFractionalOffset() {
        #expect(
            DateNote.describe(
                date(secondsFromGMT: 5 * 3600 + 30 * 60, year: 2026, month: 7, day: 22),
                calendar: calendar(secondsFromGMT: 5 * 3600 + 30 * 60)
            ) == "2026-07-22 (Wednesday) UTC+05:30"
        )
    }

    @Test func describeTakesDayAndWeekdayFromTheSameZone() {
        // Day and weekday are rendered from one calendar, so they always agree
        // with each other and with that zone's day key.
        let now = date(year: 2026, month: 7, day: 23, hour: 2)
        let ahead = calendar(secondsFromGMT: 13 * 3600)
        let parts = split(DateNote.describe(now, calendar: ahead))
        #expect(parts.day == DateNote.dayKey(now, calendar: ahead))
        #expect(parts.weekday == weekdayName(of: now, calendar: ahead))
    }

    @Test func rolloverNoteReportsTheNewDay() throws {
        let utc = calendar()
        let now = date(year: 2026, month: 7, day: 23)
        let yesterday = DateNote.dayKey(utc.date(byAdding: .day, value: -1, to: now)!, calendar: utc)
        let note = try #require(DateNote.rolloverNote(now: now, previousDay: yesterday, calendar: utc))
        #expect(note.contains("2026-07-23"))
        #expect(note.contains(weekdayName(of: now, calendar: utc)))
        #expect(note.contains("supersedes it"))
    }

    @Test func rolloverNoteIsNilOnTheSameDay() {
        let now = date(year: 2026, month: 7, day: 22)
        #expect(
            DateNote.rolloverNote(
                now: now,
                previousDay: DateNote.dayKey(now, calendar: calendar()),
                calendar: calendar()
            ) == nil
        )
    }

    @Test func rolloverNoteIsNilWithoutARecordedDay() {
        #expect(
            DateNote.rolloverNote(
                now: date(year: 2026, month: 7, day: 22),
                previousDay: nil,
                calendar: calendar()
            ) == nil
        )
    }

    @Test func rolloverNoteIsNilWhenTheCalendarZoneHasNotRolledOver() throws {
        // UTC has crossed into the 23rd, but a zone thirteen hours behind is
        // still on the 22nd: nothing changed for the model, so no note.
        let now = date(year: 2026, month: 7, day: 23, hour: 2)
        let behind = calendar(secondsFromGMT: -13 * 3600)
        #expect(
            DateNote.rolloverNote(
                now: now,
                previousDay: DateNote.dayKey(now, calendar: behind),
                calendar: behind
            ) == nil
        )

        // Once that zone's own day advances, the note fires and reports the
        // zone's own date.
        let later = date(year: 2026, month: 7, day: 25, hour: 2)
        let note = try #require(
            DateNote.rolloverNote(
                now: later,
                previousDay: DateNote.dayKey(now, calendar: behind),
                calendar: behind
            )
        )
        #expect(note.contains(DateNote.describe(later, calendar: behind)))
    }
}