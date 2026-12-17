//
// Terrapin
// Copyright (C) 2026 Blue Turtle Corporation
// Author: David Gill
// DateNote.swift
//

import Foundation

/// Renders the machine's local date for the system prompt, and the note that
/// corrects it when the day rolls over mid-session.
///
/// The system prompt captures the date once, when a session starts, and the
/// stored history keeps that first system message for the life of the session
/// (replayed verbatim across turns and process restarts). A session that runs
/// past midnight would otherwise keep answering date-relative questions from
/// yesterday, so `rolloverNote` supplies the correction as a fresh user
/// message: appending to the history extends it, while rewriting the head
/// message would invalidate the server's cached context prefix.
///
/// Dates are formatted from calendar components rather than through
/// `DateFormatter`: on Windows, the formatter family traps the process for
/// zones whose historical offsets are not whole minutes (swift-corelibs-
/// foundation #5463), and `Calendar`/`TimeZone` handle those zones fine.
public enum DateNote {
    /// The weekday names an index of 1...7 (`Calendar.weekday`) maps to.
    private static let weekdayNames = [
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
    ]

    /// The session's local calendar day (`2026-07-22`): the identity a
    /// rollover compares against. Local-time based, so a timezone change
    /// reads as a new day too.
    public static func dayKey(_ date: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = dayComponents(date, calendar: calendar)
        return String(format: "%04d-%02d-%02d", parts.year, parts.month, parts.day)
    }

    /// The date as the model sees it: ISO day, weekday, and the local UTC
    /// offset — e.g. `2026-07-22 (Wednesday) UTC-07:00`. Day and weekday come
    /// from the same date and zone, so they can never disagree.
    public static func describe(_ date: Date = Date(), calendar: Calendar = .current) -> String {
        let parts = dayComponents(date, calendar: calendar)
        let weekday = weekdayName(parts.weekday)
        let offset = utcOffset(calendar.timeZone, for: date)
        return String(format: "%04d-%02d-%02d (%@) %@", parts.year, parts.month, parts.day, weekday, offset)
    }

    /// Returns a note to inject into the conversation when the day has rolled
    /// over since the previous turn, or nil when nothing changed. `previousDay`
    /// is the session's last recorded day; nil means none was recorded (the
    /// first turn for a fresh session, or a session persisted before day
    /// tracking existed), which never counts as a change — the caller seeds
    /// the recorded day in that case.
    public static func rolloverNote(
        now: Date = Date(),
        previousDay: String?,
        calendar: Calendar = .current
    ) -> String? {
        guard let previousDay, previousDay != dayKey(now, calendar: calendar) else { return nil }
        return """
        System Note: The current date is now \(describe(now, calendar: calendar)). Use this date for anything date-relative. The date in the system prompt is the one captured when this session started, so it may be stale; this message supersedes it.
        """
    }

    /// The year, month, and day of `date` in `calendar`, with its weekday
    /// number (1...7 per `Calendar.weekday`).
    private static func dayComponents(_ date: Date, calendar: Calendar) -> (year: Int, month: Int, day: Int, weekday: Int) {
        let parts = calendar.dateComponents([.year, .month, .day, .weekday], from: date)
        return (parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.weekday ?? 1)
    }

    /// The name for a `Calendar.weekday` number, falling back to the numeric
    /// value if it is somehow out of range.
    private static func weekdayName(_ weekday: Int) -> String {
        guard weekday >= 1, weekday <= weekdayNames.count else { return "\(weekday)" }
        return weekdayNames[weekday - 1]
    }

    /// The zone's UTC offset for `date` (DST considered), e.g. `UTC-07:00`.
    private static func utcOffset(_ timeZone: TimeZone, for date: Date) -> String {
        let seconds = timeZone.secondsFromGMT(for: date)
        guard seconds != 0 else { return "UTC" }
        let magnitude = abs(seconds)
        let sign = seconds < 0 ? "-" : "+"
        return "UTC" + sign + String(format: "%02d:%02d", magnitude / 3600, (magnitude % 3600) / 60)
    }
}