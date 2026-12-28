import XCTest
@testable import Insomnia

/// The end time countdown has no timer, so a time zone, clock, day or
/// locale change formats it again.
@MainActor
final class TimeChangeTests: XCTestCase {
    var h: Harness!

    override func setUp() async throws { h = Harness() }
    override func tearDown() async throws { h.home.destroy() }

    /// The end time carries the full date now, so crossing midnight does not
    /// change how it reads when the deadline's date is unchanged.
    func testAtMidnightTheEndTimeKeepsItsDate() async throws {
        let m = h.makeManager()
        m.config.countdownStyle = .endTime
        let calendar = Calendar.autoupdatingCurrent
        let midnight = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: h.clock.now)))
        let endsAt = midnight.addingTimeInterval(3 * 3600)
        await m.start(duration: endsAt.timeIntervalSince(h.clock.now))
        XCTAssertEqual(m.session?.endsAt, endsAt)
        let center = NotificationCenter()
        let observer = TimeChangeObserver(center: center) { _ in m.refreshCountdown() }
        let before = m.countdownText
        XCTAssertEqual(before, SessionMath.formatEndTime(endsAt, now: h.clock.now))
        XCTAssertEqual(before, SessionMath.formatLocalDateTime(endsAt))

        h.clock.now = midnight.addingTimeInterval(60)
        XCTAssertEqual(m.countdownText, before, "no timer redraws it")
        center.post(name: .NSCalendarDayChanged, object: nil)
        XCTAssertEqual(m.countdownText, SessionMath.formatEndTime(endsAt, now: h.clock.now))
        XCTAssertEqual(m.countdownText, before)
        withExtendedLifetime(observer) {}
    }

    func testEndCannotUndoReplacementWithIdenticalDates() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let first = try XCTUnwrap(h.store.loadSession())
        XCTAssertNotNil(first.id)
        let next = Session(startedAt: first.startedAt, endsAt: first.endsAt, id: UUID())
        try h.store.saveSession(next)
        let calls = h.guardFake.calls
        XCTAssertNil(m.reminderDeadline)
        let outcome = await m.end(reason: .user)
        XCTAssertEqual(outcome, .superseded)
        XCTAssertNil(m.session)
        XCTAssertEqual(try h.store.loadSession(), next)
        XCTAssertEqual(h.guardFake.calls, calls)
        XCTAssertTrue(m.state.sleepDisabledByUs)
        await m.start(duration: 3600)
        XCTAssertNil(m.session)
        XCTAssertEqual(try h.store.loadSession(), next)
    }

    func testUnreadableJournalCannotReviveAnEndedSessionAfterClockCorrection() async throws {
        for duringLaunch in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            let m = h.makeManager()
            await m.start(duration: 3600)
            let session = try Data(contentsOf: h.home.paths.sessionFile)
            let state = try Data(contentsOf: h.home.paths.stateFile)
            let damaged = Data("{".utf8)
            try damaged.write(to: h.home.paths.stateFile)
            h.clock.advance(-600)
            if duringLaunch { await h.makeManager().reconcile() }
            else { await m.checkSleepHeld() }
            XCTAssertTrue(h.store.sessionRetired)
            XCTAssertEqual(try Data(contentsOf: h.home.paths.sessionFile), session)
            XCTAssertEqual(try Data(contentsOf: h.home.paths.stateFile), damaged)
            XCTAssertEqual(h.guardFake.calls, ["disablesleep 1"])
            h.clock.advance(600)
            try state.write(to: h.home.paths.stateFile)
            let restarted = h.makeManager()
            await restarted.reconcile()
            XCTAssertFalse(restarted.isActive)
            XCTAssertFalse(h.store.sessionRetired)
            XCTAssertEqual(h.guardFake.calls.filter { $0.hasPrefix("disablesleep") }, ["disablesleep 1", "disablesleep 0"])
        }
    }

    func testAppRetiresImmutableSessionBeforeUndoAndRestart() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        let file = h.home.paths.sessionFile
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path) }
        h.clock.advance(-600)
        await m.checkSleepHeld()
        XCTAssertTrue(h.store.sessionRetired)
        h.clock.advance(600)
        XCTAssertThrowsError(try h.store.loadSession(validatingAt: h.clock.now))
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
        let restarted = h.makeManager()
        await restarted.reconcile()
        XCTAssertNil(restarted.session)
        XCTAssertFalse(h.store.sessionRetired)
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 1" }.count, 1)
    }

    func testLiveClockRollbackUsesDiskToleranceAndPreservesRejectedSession() async throws {
        h.clock.now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 0.8)
        let m = h.makeManager()
        await m.start(duration: 3600)
        let bytes = try Data(contentsOf: h.home.paths.sessionFile)
        let center = NotificationCenter()
        let observer = TimeChangeObserver(center: center) { name in m.timeZoneChanged(wallClockChanged: name == .NSSystemClockDidChange) }
        defer { withExtendedLifetime(observer) {} }

        h.clock.advance(-300.5) // Still exactly 300 seconds in persisted precision.
        center.post(name: .NSSystemClockDidChange, object: nil)
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)
        XCTAssertEqual(m.sessionPhase, .running)
        XCTAssertNotNil(try h.store.loadSession(validatingAt: h.clock.now))
        h.clock.advance(-1)
        XCTAssertThrowsError(try h.store.loadSession(validatingAt: h.clock.now))
        center.post(name: .NSSystemClockDidChange, object: nil)
        center.post(name: .NSSystemClockDidChange, object: nil)
        for _ in 0..<1000 where m.isActive { await Task.yield() }
        await m.waitForQueuedWork()
        XCTAssertNil(m.session)
        XCTAssertNil(m.scheduledDeadline)
        XCTAssertEqual(m.commandStatus, "no session is running")
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 0" }.count, 1)
        XCTAssertEqual(try h.store.loadState(), .clean)
        let files = try FileManager.default.contentsOfDirectory(at: h.home.paths.appSupport, includingPropertiesForKeys: nil)
        let saved = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix(Paths.unreadableSessionPrefix) })
        XCTAssertEqual(try Data(contentsOf: saved), bytes)
    }

    func testRollbackWhileStartingOrResumingCannotPublishALiveSession() async throws {
        for resume in [false, true] {
            for writing in [false, true] {
                let h = Harness()
                defer { h.home.destroy() }
                let m = h.makeManager()
                if resume {
                    try h.store.saveSession(Session(startedAt: h.clock.now, endsAt: h.clock.now.addingTimeInterval(3600)))
                }
                let gate = AsyncGate()
                if writing { h.guardFake.sleepGate = gate } else { h.backstop.armGate = gate }
                let task = Task {
                    if resume { await m.reconcile() } else { await m.start(duration: 3600) }
                }
                await gate.waitUntilStarted()
                h.clock.advance(-600)
                m.timeZoneChanged()
                await gate.open()
                await task.value
                XCTAssertNil(m.session)
                XCTAssertNil(try h.store.loadSession())
                XCTAssertEqual(h.guardFake.calls.contains("disablesleep 1"), writing)
                XCTAssertFalse(h.guardFake.sleepDisabled)
            }
        }
    }

    func testMissedClockNotificationEndsAtPeriodicCheckEvenIfSleepStillHeld() async throws {
        let m = h.makeManager()
        await m.start(duration: 3600)
        h.clock.advance(-600)
        await m.checkSleepHeld()
        XCTAssertNil(m.session)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(try h.store.loadSession())
    }

    func testEachTimeChangeIsReported() {
        final class Seen { var count = 0 }
        let center = NotificationCenter()
        let seen = Seen()
        let observer = TimeChangeObserver(center: center) { _ in seen.count += 1 }
        for name in TimeChangeObserver.names { center.post(name: name, object: nil) }
        XCTAssertEqual(Set(TimeChangeObserver.names).count, 4)
        XCTAssertEqual(seen.count, 4)
        withExtendedLifetime(observer) {}
    }
}
