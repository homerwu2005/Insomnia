import XCTest
@testable import Insomnia

final class SessionMathTests: XCTestCase {
    let maxDuration: TimeInterval = 30 * 24 * 3600
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testClampFloorAndCeiling() {
        XCTAssertEqual(SessionMath.clamp(0, maxDuration: maxDuration), SessionMath.minimumDuration)
        XCTAssertEqual(SessionMath.clamp(-5, maxDuration: maxDuration), SessionMath.minimumDuration)
        XCTAssertEqual(SessionMath.clamp(3600, maxDuration: maxDuration), 3600)
        XCTAssertEqual(SessionMath.clamp(maxDuration + 1, maxDuration: maxDuration), maxDuration)
        XCTAssertEqual(SessionMath.clamp(40 * 24 * 3600, maxDuration: maxDuration), maxDuration)
    }

    /// Pure functions are checked against a supplied time zone (here a fixed
    /// offset zone with no daylight saving) rather than the host's zone.
    func testWorkdayDurationUsesSuppliedTimeZoneAndSkipsWeekends() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let morning = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 9, minute: 30))!
        let seconds = SessionMath.workdayRemaining(now: morning, endHour: 19, timeZone: zone)
        XCTAssertEqual(try XCTUnwrap(seconds), 9.5 * 3600, accuracy: 1, "09:30 is inside the 07:00-19:00 Workday window")

        // 18 Dec 2026 is a Friday: after 19:00 the next workday is Monday.
        let evening = calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 20))!
        let monday = SessionMath.workdayRemaining(now: evening, endHour: 19, timeZone: zone)
        XCTAssertNil(monday, "after the end hour waits for the next workday")

        // A Saturday morning also lands on Monday, not Sunday.
        let saturday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 9))!
        let fromSaturday = SessionMath.workdayRemaining(now: saturday, endHour: 19, timeZone: zone)
        XCTAssertNil(fromSaturday, "weekends are outside the Workday window")

        let preset = SessionMath.defaultDuration(endsWorkday: false, hour: 19, preset: 3600, now: morning, timeZone: zone)
        XCTAssertEqual(preset, 3600)
    }

    func testWorkdayWindowStartAndNextStart() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let monday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 6, minute: 30))!
        XCTAssertFalse(SessionMath.isWithinWorkday(now: monday, endHour: 19, timeZone: zone))
        let atSeven = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 7, minute: 0))!
        XCTAssertTrue(SessionMath.isWithinWorkday(now: atSeven, endHour: 19, timeZone: zone))
        let next = SessionMath.nextWorkdayStart(after: monday, timeZone: zone)
        XCTAssertEqual(next, atSeven)
        let afterEnd = calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 19, minute: 30))!
        let tuesday = calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 7, minute: 0))!
        XCTAssertEqual(SessionMath.nextWorkdayStart(after: afterEnd, timeZone: zone), tuesday)
    }

    func testEndsAtUsesClampedDuration() {
        let end = SessionMath.endsAt(start: t0, duration: 100 * 24 * 3600, maxDuration: maxDuration)
        XCTAssertEqual(end, t0.addingTimeInterval(maxDuration))
    }

    func testExtendAddsToEndAndRecordsExtension() {
        let s = Session(startedAt: t0, endsAt: t0.addingTimeInterval(3600))
        let e = SessionMath.extended(s, by: 1800, now: t0.addingTimeInterval(600), maxDuration: maxDuration)
        XCTAssertEqual(e.endsAt, t0.addingTimeInterval(5400))
        XCTAssertEqual(e.extensions, [1800])
        XCTAssertEqual(e.startedAt, t0)
    }

    func testExtendIsClampedToMaxFromNow() {
        let s = Session(startedAt: t0, endsAt: t0.addingTimeInterval(29 * 24 * 3600))
        let now = t0.addingTimeInterval(3600)
        let e = SessionMath.extended(s, by: 5 * 24 * 3600, now: now, maxDuration: maxDuration)
        XCTAssertEqual(e.endsAt, now.addingTimeInterval(maxDuration))
    }

    func testExtendExpiredSessionRestartsFromNow() {
        let s = Session(startedAt: t0, endsAt: t0.addingTimeInterval(60))
        let now = t0.addingTimeInterval(3600)
        let e = SessionMath.extended(s, by: 600, now: now, maxDuration: maxDuration)
        XCTAssertEqual(e.endsAt, now.addingTimeInterval(600))
    }

    func testRemainingNeverNegative() {
        XCTAssertEqual(SessionMath.remaining(until: t0, at: t0.addingTimeInterval(10)), 0)
        XCTAssertEqual(SessionMath.remaining(until: t0.addingTimeInterval(90), at: t0), 90)
    }

    func testExpiryBoundary() {
        let s = Session(startedAt: t0, endsAt: t0.addingTimeInterval(60))
        XCTAssertFalse(s.isExpired(at: t0.addingTimeInterval(59.999)))
        XCTAssertTrue(s.isExpired(at: t0.addingTimeInterval(60)))
        XCTAssertTrue(s.isExpired(at: t0.addingTimeInterval(61)))
        XCTAssertEqual(s.remaining(at: t0.addingTimeInterval(60)), 0)
    }

    func testFormatFourShapes() {
        XCTAssertEqual(SessionMath.formatRemaining(3 * 86400 + 2 * 3600 + 5 * 60), "3d 2h")
        XCTAssertEqual(SessionMath.formatRemaining(2 * 3600 + 14 * 60 + 59), "2h 14m")
        XCTAssertEqual(SessionMath.formatRemaining(14 * 60 + 1), "14m")
        XCTAssertEqual(SessionMath.formatRemaining(59), "<1m")
        XCTAssertEqual(SessionMath.formatRemaining(0), "<1m")
        XCTAssertEqual(SessionMath.formatRemaining(-5), "<1m")
    }

    func testFormatDropsZeroSecondaryUnits() {
        XCTAssertEqual(SessionMath.formatRemaining(2 * 3600), "2h")
        XCTAssertEqual(SessionMath.formatRemaining(3 * 86400), "3d")
        XCTAssertEqual(SessionMath.formatRemaining(60), "1m")
    }

    func testNextMinuteBoundary() {
        let d = Date(timeIntervalSinceReferenceDate: 1234.5)
        XCTAssertEqual(SessionMath.nextMinuteBoundary(after: d).timeIntervalSinceReferenceDate, 1260)
        let exact = Date(timeIntervalSinceReferenceDate: 1260)
        XCTAssertEqual(SessionMath.nextMinuteBoundary(after: exact).timeIntervalSinceReferenceDate, 1320)
    }

    func testNextSecondBoundary() {
        let d = Date(timeIntervalSinceReferenceDate: 1234.5)
        XCTAssertEqual(SessionMath.nextSecondBoundary(after: d).timeIntervalSinceReferenceDate, 1235)
        let exact = Date(timeIntervalSinceReferenceDate: 1235)
        XCTAssertEqual(SessionMath.nextSecondBoundary(after: exact).timeIntervalSinceReferenceDate, 1236)
    }

    // MARK: Countdown

    func testCountdownShapeFromInitialDuration() {
        XCTAssertEqual(CountdownShape(initialDuration: 60), .minutes)
        XCTAssertEqual(CountdownShape(initialDuration: 3599), .minutes)
        XCTAssertEqual(CountdownShape(initialDuration: 3600), .hours)
        XCTAssertEqual(CountdownShape(initialDuration: 86399), .hours)
        XCTAssertEqual(CountdownShape(initialDuration: 86400), .days)
        XCTAssertEqual(CountdownShape(initialDuration: 30 * 86400), .days)
    }

    func testCountdownDaysShapeDropsDaysOnceUnderTwentyFourHours() {
        let two = 2 * 86400 + 3 * 3600 + 4 * 60 + 7
        XCTAssertEqual(SessionMath.formatCountdown(remaining: TimeInterval(two), shape: .days), "2d 3:04:07")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 86400, shape: .days), "1d 0:00:00")
        // Rollover: the day component goes away for good, hours stay unpadded.
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 86399, shape: .days), "23:59:59")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 4 * 60 + 7, shape: .days), "0:04:07")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 0, shape: .days), "0:00:00")
    }

    func testCountdownHoursShapeStaysWideUnderAnHour() {
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 4 * 3600, shape: .hours), "4:00:00")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 2 * 3600 + 14 * 60 + 5, shape: .hours), "2:14:05")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 4 * 60 + 7, shape: .hours), "0:04:07")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 9, shape: .hours), "0:00:09")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 0, shape: .hours), "0:00:00")
    }

    func testCountdownMinutesShapeIsAlwaysTwoDigitMinutes() {
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 30 * 60, shape: .minutes), "30:00")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 4 * 60 + 7, shape: .minutes), "04:07")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 9, shape: .minutes), "00:09")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 0, shape: .minutes), "00:00")
    }

    func testCountdownFloorsAtZero() {
        XCTAssertEqual(SessionMath.formatCountdown(remaining: -5, shape: .days), "0:00:00")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: -5, shape: .hours), "0:00:00")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: -5, shape: .minutes), "00:00")
    }

    func testCountdownRoundsPartialSecondsUp() {
        // A fresh session opens on the full duration, not one second short.
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 1799.4, shape: .minutes), "30:00")
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 3599.01, shape: .hours), "1:00:00")
        // Only reads all-zeros once the deadline is actually reached.
        XCTAssertEqual(SessionMath.formatCountdown(remaining: 0.3, shape: .hours), "0:00:01")
    }

    // MARK: End time

    /// Friday 2027-01-15 08:00 UTC, read in a fixed calendar and locale so the
    /// text does not depend on the machine running the test.
    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    private func endTime(after offset: TimeInterval, locale: String = "en_GB") -> String {
        SessionMath.formatEndTime(t0.addingTimeInterval(offset), now: t0, calendar: utc, locale: Locale(identifier: locale))
    }

    func testEndTimeReadsTheShortLocalDateTimeToday() {
        XCTAssertEqual(endTime(after: 9 * 3600 + 40 * 60), "2027-01-15 17:40")
        XCTAssertEqual(endTime(after: 9 * 3600 + 40 * 60 + 59), "2027-01-15 17:40", "seconds are not shown")
    }

    func testEndTimeIncludesTheDateWhenItIsNotToday() {
        XCTAssertEqual(endTime(after: 19 * 3600), "2027-01-16 03:00")
        XCTAssertEqual(endTime(after: 6 * 86400 + 9 * 3600 + 40 * 60), "2027-01-21 17:40")
    }

    func testEndTimeIncludesTheDateFarAhead() {
        XCTAssertEqual(endTime(after: 7 * 86400 + 9 * 3600 + 40 * 60), "2027-01-22 17:40")
    }

    func testEndTimeIgnoresTheInjectedLocale() {
        XCTAssertEqual(endTime(after: 9 * 3600 + 40 * 60, locale: "en_US"), "2027-01-15 17:40")
    }

    func testFormatLocalDateTimeIncludesSecondsWhenAsked() {
        XCTAssertEqual(
            SessionMath.formatLocalDateTime(t0, timeZone: utc.timeZone, includeSeconds: true),
            "2027-01-15 08:00:00"
        )
    }

    func testCountdownTextFollowsTheStyle() {
        let end = t0.addingTimeInterval(4 * 3600)
        XCTAssertEqual(SessionMath.countdownText(endsAt: end, shape: .hours, style: .remaining, now: t0), "4:00:00")
        XCTAssertEqual(
            SessionMath.countdownText(endsAt: end, shape: .hours, style: .endTime, now: t0, calendar: utc, locale: Locale(identifier: "en_GB")),
            "2027-01-15 12:00"
        )
    }
}
