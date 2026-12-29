import Foundation
import Testing

@testable import SwiftBar

struct CronScheduleTests {
    private func calendar(_ timeZone: String = "UTC") throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: timeZone))
        return calendar
    }

    private func date(_ text: String) throws -> Date {
        try #require(ISO8601DateFormatter().date(from: text))
    }

    private func next(_ expression: String, after start: String, in timeZone: String = "UTC") throws -> String? {
        let schedule = try #require(CronSchedule(expression), "\(expression) must be accepted")
        let result = try schedule.next(after: date(start), calendar: calendar(timeZone))
        let formatter = ISO8601DateFormatter()
        return result.map(formatter.string(from:))
    }

    @Test(arguments: [
        ("* * * * *", "2026-03-10T10:20:05Z", "2026-03-10T10:21:00Z"),
        ("20 10 * * *", "2026-03-10T10:20:00Z", "2026-03-11T10:20:00Z"),
        ("0 0 31 * *", "2026-01-31T00:00:00Z", "2026-03-31T00:00:00Z"),
        ("59 23 31 12 *", "2026-12-30T00:00:00Z", "2026-12-31T23:59:00Z"),
        ("0 0 29 2 *", "2026-01-01T00:00:00Z", "2028-02-29T00:00:00Z"),
        ("0 0 29 2 *", "2096-03-01T00:00:00Z", "2104-02-29T00:00:00Z"),
        ("01,16,31,46 * * * *", "2026-03-10T10:46:00Z", "2026-03-10T11:01:00Z"),
        ("*/20 9-17/4 * * *", "2026-03-10T09:40:00Z", "2026-03-10T13:00:00Z"),
        ("50/4 * * * *", "2026-03-10T10:50:00Z", "2026-03-10T10:54:00Z"),
        ("  0   8\t* JAN,jul  * ", "2026-02-01T00:00:00Z", "2026-07-01T08:00:00Z"),
        ("*/10 * * * * *", "2026-03-10T10:20:05Z", "2026-03-10T10:20:10Z"),
        // 2026-03-10 is a Tuesday.
        ("0 9 * * mon-fri", "2026-03-13T09:00:00Z", "2026-03-16T09:00:00Z"),
        ("0 9 * * 0", "2026-03-10T00:00:00Z", "2026-03-15T09:00:00Z"),
        ("0 9 * * 7", "2026-03-10T00:00:00Z", "2026-03-15T09:00:00Z"),
        ("0 9 * * 5-7", "2026-03-14T10:00:00Z", "2026-03-15T09:00:00Z"),
        ("0 9 * * fri-sun", "2026-03-14T10:00:00Z", "2026-03-15T09:00:00Z"),
        ("0 9 * * 5/2", "2026-03-13T10:00:00Z", "2026-03-20T09:00:00Z"),
    ])
    func findsTheNextRun(expression: String, start: String, expected: String) throws {
        #expect(try next(expression, after: start) == expected)
    }

    @Test func eitherDayFieldMatchesWhenBothAreRestricted() throws {
        #expect(try next("0 0 13 * fri", after: "2026-03-10T00:00:00Z") == "2026-03-13T00:00:00Z")
        #expect(try next("0 0 25 * fri", after: "2026-03-20T00:00:00Z") == "2026-03-25T00:00:00Z")
        #expect(try next("0 0 25 * fri", after: "2026-03-25T00:00:00Z") == "2026-03-27T00:00:00Z")
        // A field starting with * is not a restriction, so both have to match.
        #expect(try next("0 0 */2 * fri", after: "2026-03-14T00:00:00Z") == "2026-03-27T00:00:00Z")
    }

    @Test func usesTheWallClockOfTheTimeZone() throws {
        #expect(try next("0 9 * * *", after: "2026-01-10T00:00:00Z", in: "America/New_York") == "2026-01-10T14:00:00Z")
        #expect(try next("0 9 * * *", after: "2026-07-10T00:00:00Z", in: "America/New_York") == "2026-07-10T13:00:00Z")
        #expect(try next("0 0 1 * *", after: "2026-01-31T12:00:00Z", in: "Asia/Tokyo") == "2026-01-31T15:00:00Z")
        #expect(try next("30 5 * * *", after: "2026-01-10T00:00:00Z", in: "Asia/Kolkata") == "2026-01-11T00:00:00Z")
    }

    // New York skips 02:00-03:00 on 2026-03-08, at 07:00 UTC.
    @Test func runsRightAfterAClockChangeThatSkipsTheTime() throws {
        #expect(try next("30 2 * * *", after: "2026-03-08T05:00:00Z", in: "America/New_York") == "2026-03-08T07:00:00Z")
        #expect(try next("30 2 * * *", after: "2026-03-08T07:00:00Z", in: "America/New_York") == "2026-03-09T06:30:00Z")
        #expect(try next("0 */2 * * *", after: "2026-03-08T05:00:00Z", in: "America/New_York") == "2026-03-08T08:00:00Z")
        #expect(try next("*/30 * * * *", after: "2026-03-08T06:30:00Z", in: "America/New_York") == "2026-03-08T07:00:00Z")
        // Cairo skips midnight itself on 2026-04-24.
        #expect(try next("0 0 * * *", after: "2026-04-23T12:00:00Z", in: "Africa/Cairo") == "2026-04-23T22:00:00Z")
        #expect(try next("0 0 24 4 *", after: "2026-04-23T22:00:00Z", in: "Africa/Cairo") == "2027-04-23T22:00:00Z")
    }

    // New York repeats 01:00-02:00 on 2026-11-01, first from 05:00 UTC and again from 06:00 UTC.
    @Test func fixedTimesRunOnceWhenAnHourRepeats() throws {
        #expect(try next("30 1 * * *", after: "2026-11-01T04:30:00Z", in: "America/New_York") == "2026-11-01T05:30:00Z")
        #expect(try next("30 1 * * *", after: "2026-11-01T05:30:00Z", in: "America/New_York") == "2026-11-02T06:30:00Z")
        #expect(try next("30 * * * *", after: "2026-11-01T05:30:00Z", in: "America/New_York") == "2026-11-01T06:30:00Z")
        #expect(try next("0 2 * * *", after: "2026-11-01T05:30:00Z", in: "America/New_York") == "2026-11-01T07:00:00Z")
    }

    @Test func impossibleDatesEndTheSearch() throws {
        let start = Date()
        #expect(try next("0 0 31 2 *", after: "2026-01-01T00:00:00Z") == nil)
        #expect(try next("0 0 31 4,6,9,11 *", after: "2026-01-01T00:00:00Z", in: "Europe/Berlin") == nil)
        #expect(Date().timeIntervalSince(start) < 1)
    }

    @Test(arguments: ["", "* * * *", "* * * * * * *", "60 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "* * * * 8",
                      "*/0 * * * *", "1,,2 * * * *", "5-1 * * * *", "1-2-3 * * * *", "a * * * *", "* * jan * *", "-1 * * * *", "1/2/3 * * * *"])
    func rejectsInvalidExpressions(expression: String) {
        #expect(CronSchedule(expression) == nil)
    }

    @Test func metadataTakesTheEarliestValidSchedule() throws {
        let metadata = PluginMetadata.parser(script: "<swiftbar.schedule> 0 0 31 2 * | nonsense |  * * * * * </swiftbar.schedule>")
        let next = try #require(metadata.nextDate)
        #expect(next.timeIntervalSinceNow > -1 && next.timeIntervalSinceNow <= 60)
        #expect(PluginMetadata(schedule: "nonsense").nextDate == nil)
        #expect(PluginMetadata(schedule: "").nextDate == nil)
    }

    @Test func metadataFollowsTheCurrentTimeZone() throws {
        let next = try #require(PluginMetadata(schedule: "0 9 * * *").nextDate)
        #expect(Calendar.current.component(.hour, from: next) == 9)
    }
}
