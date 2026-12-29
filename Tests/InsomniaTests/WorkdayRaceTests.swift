import Foundation
@testable import Insomnia
import XCTest

/// Records the single Workday timer and lets a test fire it on demand.
@MainActor
private final class RecordingWorkdayScheduler: WorkdayScheduling {
    private(set) var scheduled: [(date: Date, body: @MainActor () -> Void)] = []
    private(set) var cancelCount = 0
    var scheduledDates: [Date] { scheduled.map(\.date) }
    var isScheduled: Bool { !scheduled.isEmpty }

    func schedule(at date: Date, _ body: @escaping @MainActor () -> Void) {
        scheduled.append((date, body))
    }

    func cancel() {
        cancelCount += 1
        scheduled.removeAll()
    }

    @discardableResult
    func fireFirst() -> Bool {
        guard !scheduled.isEmpty else { return false }
        let next = scheduled.removeFirst()
        next.body()
        return true
    }
}

private final class ZoneBox: @unchecked Sendable {
    var value: TimeZone
    init(_ value: TimeZone) { self.value = value }
}

@MainActor
final class WorkdayRaceTests: XCTestCase {
    /// A supplied time zone injected into the manager so these tests do not
    /// depend on the machine's OS time zone.
    nonisolated private static let workdayZone = TimeZone(identifier: "Asia/Shanghai")!

    private static func monday(_ hour: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: workdayZone, year: 2026, month: 12, day: 21, hour: hour
        ))!
    }

    /// Same wiring as `Harness.makeManager`, with a workday scheduler the
    /// test can inspect and fire.
    private func makeManager(
        h: Harness,
        scheduler: RecordingWorkdayScheduler,
        watcher: (any LidWatching)? = nil,
        zone: @escaping @Sendable () -> TimeZone = { WorkdayRaceTests.workdayZone }
    ) -> SessionManager {
        let c = h.clock
        let lid = h.clamshell
        let table = h.processes
        return SessionManager(
            paths: h.home.paths,
            sleepGuard: h.guardFake,
            processControl: h.procs,
            backstop: h.backstop,
            audio: h.audio,
            display: h.display,
            keyboard: h.keyboard,
            appNap: h.appNap,
            displayAssertions: NoopDisplayAssertions(),
            notifier: h.notifier,
            clamshell: { lid.closed },
            closedLidSleep: h.lidSleep,
            closedLidWatcher: h.lidWatcher,
            workdayLidWatcher: watcher ?? h.workdayLidWatcher,
            workdayScheduler: scheduler,
            externalDisplay: { lid.externalDisplay },
            clock: { c.now },
            workdayTimeZone: zone,
            processLookup: { table.lookup($0) },
            recoveryLockTimeout: 0.3,
            recoveryRetryDelay: 60,
            closedLidSleepConfirmDelay: 0,
            displayNotifications: h.displayCenter,
            reassertDelay: .seconds(3600),
            keptRecheckDelay: .seconds(3600),
            keptRecheckSlowDelay: .seconds(3600),
            bootSession: SignalProcessControl.bootSession
        )
    }

    private func waitUntil(_ timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
    }

    /// A system time-zone change reschedules Workday's next 07:00 in the new
    /// local time zone instead of leaving the old timer armed.
    func testTimeZoneChangeReschedulesTheWorkdayWindow() {
        let h = Harness()
        defer { h.home.destroy() }
        let zone = ZoneBox(Self.workdayZone)
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler, zone: { zone.value })
        m.updateConfig { $0.defaultEndsWorkday = true }
        h.clock.now = Self.monday(6)
        m.startWorkdayMode()
        let original = try! XCTUnwrap(scheduler.scheduledDates.first)

        let utc = TimeZone(identifier: "UTC")!
        zone.value = utc
        m.timeZoneChanged()
        let changed = try! XCTUnwrap(scheduler.scheduledDates.first)
        XCTAssertGreaterThan(scheduler.cancelCount, 0)
        XCTAssertNotEqual(changed, original)
        XCTAssertEqual(changed, SessionMath.nextWorkdayStart(after: h.clock.now, timeZone: utc))
    }

    /// Switching Run Mode to Hours while Workday's automatic start is waiting
    /// in `pmset disablesleep 1` must abort that start, leave sleep enabled,
    /// and schedule nothing.
    func testStoppingWorkdayDuringSleepSettleCancelsInFlightStart() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clock.now = Self.monday(10)
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }

        let settle = AsyncGate()
        h.guardFake.sleepGate = settle
        m.startWorkdayMode()
        await settle.waitUntilStarted()
        XCTAssertTrue(h.guardFake.calls.contains("disablesleep 1"))
        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)

        m.updateConfig { $0.defaultEndsWorkday = false }
        XCTAssertFalse(m.workdayModeEnabled)
        await settle.open()
        let restored = await waitUntil { h.guardFake.calls.contains("disablesleep 0") }
        XCTAssertTrue(restored, "the cancelled start must undo the sleep it disabled")
        await m.waitForQueuedWork()
        for _ in 0..<5 { await Task.yield() }

        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(try h.store.loadState(), RuntimeState.clean)
        XCTAssertFalse(scheduler.isScheduled, "no next 07:00 must be scheduled")
    }

    /// A failed automatic start while today's window is still open retries
    /// shortly instead of giving up until the next workday 07:00.
    func testFailedWorkdayStartRetriesWithinWindowAndSucceeds() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let monday = Self.monday(10)
        h.clock.now = monday
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        h.backstop.failArm = true

        m.startWorkdayMode()
        let retried = await waitUntil { !scheduler.scheduledDates.isEmpty }
        XCTAssertTrue(retried, "a failed start must schedule a short retry")
        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertEqual(scheduler.scheduledDates.first, monday.addingTimeInterval(SessionManager.workdayStartRetryDelay))
        XCTAssertEqual(m.commandStatus, "workday start failed; retry at 2026-12-21 10:00")
        withLanguage(.chinese) {
            XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: monday),
                           "工作日启动失败 · 将于 2026-12-21 10:00 重试")
        }
        withLanguage(.english) {
            XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: monday),
                           "Workday start failed · retry at 2026-12-21 10:00")
        }
        XCTAssertNotEqual(
            scheduler.scheduledDates.first,
            SessionMath.nextWorkdayStart(after: monday, timeZone: Self.workdayZone))

        h.backstop.failArm = false
        h.clock.advance(SessionManager.workdayStartRetryDelay)
        XCTAssertTrue(scheduler.fireFirst())
        let next = SessionMath.nextWorkdayStart(after: h.clock.now, timeZone: Self.workdayZone)
        let settled = await waitUntil { m.isActive && scheduler.scheduledDates.first == next }
        XCTAssertTrue(settled, "the retry must start a session and arm the next 07:00")
        XCTAssertEqual(m.workdayCheck, .start(next))
        XCTAssertTrue(m.commandStatus.hasPrefix("running until"))
        withLanguage(.english) {
            XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: h.clock.now),
                           "Workday on · next 2026-12-22 07:00")
        }
    }

    /// A manual start while a Workday retry is pending must not leave a
    /// stale "retry at" line in the menu or CLI, even before the retry timer
    /// has fired or after its time has passed.
    func testManualStartHidesPendingWorkdayRetry() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clock.now = Self.monday(10)
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        h.backstop.failArm = true
        m.startWorkdayMode()
        let retry = h.clock.now.addingTimeInterval(SessionManager.workdayStartRetryDelay)
        let retried = await waitUntil { m.workdayCheck == .retry(retry) }
        XCTAssertTrue(retried)

        h.backstop.failArm = false
        await m.start(duration: 3600)
        XCTAssertNotNil(m.session)
        XCTAssertEqual(m.workdayStatus(at: h.clock.now), .waiting)
        XCTAssertTrue(m.commandStatus.hasPrefix("running until"))
        withLanguage(.english) {
            XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: h.clock.now),
                           "Workday waiting")
        }

        h.clock.advance(SessionManager.workdayStartRetryDelay + 1)
        XCTAssertEqual(m.workdayStatus(at: h.clock.now), .waiting)
        XCTAssertTrue(m.commandStatus.hasPrefix("running until"))
    }

    /// Exhausting the short-retry budget gives up on today's window, but the
    /// next workday 07:00 must get a fresh budget rather than one attempt per
    /// day.
    func testWorkdayRetryCountResetsAtNextWorkdayStart() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let monday = Self.monday(10)
        h.clock.now = monday
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        h.backstop.failArm = true

        m.startWorkdayMode()
        // limit short retries plus the initial attempt = limit + 1 failures
        // before today's window is given up.
        for attempt in 1...SessionManager.workdayStartRetryLimit {
            let armed = await waitUntil { !scheduler.scheduledDates.isEmpty }
            XCTAssertTrue(armed, "attempt \(attempt) must arm the next short retry")
            let fire = try XCTUnwrap(scheduler.scheduledDates.first)
            XCTAssertEqual(fire, monday.addingTimeInterval(SessionManager.workdayStartRetryDelay * Double(attempt)))
            h.clock.advance(fire.timeIntervalSince(h.clock.now))
            XCTAssertTrue(scheduler.fireFirst())
            await m.waitForQueuedWork()
        }
        let nextDay = SessionMath.nextWorkdayStart(after: monday, timeZone: Self.workdayZone)
        let exhausted = await waitUntil { scheduler.scheduledDates.first == nextDay }
        XCTAssertTrue(exhausted, "after the retry limit the next workday 07:00 must be armed")

        h.clock.advance(nextDay.timeIntervalSince(h.clock.now))
        XCTAssertTrue(scheduler.fireFirst())
        await m.waitForQueuedWork()
        let freshRetry = await waitUntil { !scheduler.scheduledDates.isEmpty }
        XCTAssertTrue(freshRetry, "the next workday must get a fresh short-retry budget")
        XCTAssertEqual(scheduler.scheduledDates.first, nextDay.addingTimeInterval(SessionManager.workdayStartRetryDelay))
    }

    /// Once Workday mode is closed, a retry scheduled by an earlier failure
    /// must not start a session or schedule another attempt.
    func testFailedWorkdayStartDoesNotRetryAfterModeClosed() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clock.now = Self.monday(10)
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        h.backstop.failArm = true

        m.startWorkdayMode()
        let retried = await waitUntil { !scheduler.scheduledDates.isEmpty }
        XCTAssertTrue(retried)
        let staleRetry = scheduler.scheduled[0].body

        m.updateConfig { $0.defaultEndsWorkday = false }
        XCTAssertFalse(scheduler.isScheduled, "stopping the mode must cancel the retry")

        // Even if a stale timer callback got through, the mode check stops it.
        staleRetry()
        await m.waitForQueuedWork()
        for _ in 0..<5 { await Task.yield() }

        XCTAssertFalse(m.isActive)
        XCTAssertFalse(h.guardFake.sleepDisabled)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertFalse(scheduler.isScheduled)
    }
}

extension WorkdayRaceTests {
    func testConsumedWorkdayTimerRearmsAfterClockStep() async {
        let h = Harness(now: Self.monday(6))
        defer { h.home.destroy() }
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        h.clock.now = Self.monday(7).addingTimeInterval(-1)
        XCTAssertTrue(scheduler.fireFirst())
        XCTAssertEqual(scheduler.scheduledDates, [Self.monday(7)])
        h.clock.advance(1)
        XCTAssertTrue(scheduler.fireFirst())
        let active = await waitUntil { m.isActive }
        XCTAssertTrue(active)
        await m.end(reason: .user)
    }

    func testRetryAfterTimerEndPreservesWorkdayAndIgnoresStaleRetry() async throws {
        let h = Harness(now: Self.monday(10))
        defer { h.home.destroy() }
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        let active = await waitUntil { m.isActive }
        XCTAssertTrue(active)
        await m.waitForQueuedWork()
        let lock = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        h.clock.now = Self.monday(23)
        await m.end(reason: .timer)
        lock.release()
        XCTAssertEqual(m.sessionPhase, .recoveryPending)
        _ = await m.retryRecovery()
        XCTAssertEqual(m.sessionPhase, .idle)
        XCTAssertTrue(m.workdayModeEnabled)
        XCTAssertEqual(scheduler.scheduledDates, [Self.monday(7).addingTimeInterval(86400)])
        await m.start(duration: 3600)
        _ = await m.retryRecovery()
        XCTAssertTrue(m.isActive)
        await m.end(reason: .user)
    }

    func testWorkdayQueuedStartUsesCurrentWindow() async throws {
        for hour in [11, 20] {
            let h = Harness()
            defer { h.home.destroy() }
            let scheduler = RecordingWorkdayScheduler()
            let m = makeManager(h: h, scheduler: scheduler)
            h.clock.now = Self.monday(10)
            m.updateConfig { $0.defaultEndsWorkday = true }
            m.startWorkdayMode()
            XCTAssertEqual(m.commandStatus, "workday starting")
            withLanguage(.english) {
                XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: h.clock.now), "Workday starting")
            }
            withLanguage(.chinese) {
                XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: h.clock.now), "工作日会话启动中")
            }
            // The MainActor start task has not yet entered the transaction.
            h.clock.now = Self.monday(hour)
            let settled = await waitUntil { scheduler.isScheduled }
            XCTAssertTrue(settled)
            if hour == 11 {
                XCTAssertEqual(m.session?.endsAt, Self.monday(19))
                await m.end(reason: .user)
            } else {
                XCTAssertFalse(m.isActive)
                XCTAssertFalse(h.guardFake.calls.contains("disablesleep 1"))
                XCTAssertNil(try h.store.loadSession())
            }
        }
    }

    func testSevenAMDuringAFlapStartsTodayWithoutADeliveredOpen() async throws {
        let opening = Self.monday(7)
        let h = Harness(now: opening.addingTimeInterval(-60))
        defer { h.home.destroy() }
        let scheduler = RecordingWorkdayScheduler()
        let watcher = LidObserver(read: { h.clamshell.closed == true ? .closed : .open },
                                  register: { true }, physicalOnly: true)
        let m = makeManager(h: h, scheduler: scheduler, watcher: watcher)
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        defer { m.stopWorkdayMode() }
        XCTAssertEqual(scheduler.scheduledDates, [opening])
        h.clock.now = opening
        h.clamshell.closed = true
        watcher.handleInterest()
        XCTAssertTrue(scheduler.fireFirst())
        let confirmation = opening.addingTimeInterval(LidObserver.debounce)
        XCTAssertEqual(m.workdayCheck, .confirmClose(confirmation))
        XCTAssertEqual(m.commandStatus, "workday waiting")
        withLanguage(.english) {
            XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: opening), "Workday waiting")
        }
        withLanguage(.chinese) {
            XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: opening), "工作日等待中")
        }
        h.clock.advance(1)
        m.systemDidWake()
        XCTAssertEqual(scheduler.scheduledDates, [confirmation], "a wake cannot postpone confirmation")
        h.clamshell.closed = false
        watcher.handleInterest() // drops a short close, so no onChange(false)
        XCTAssertFalse(m.isActive)
        h.clock.now = confirmation
        XCTAssertTrue(scheduler.fireFirst())
        let active = await waitUntil { m.sessionPhase == .running && scheduler.isScheduled }
        XCTAssertTrue(active)
        XCTAssertEqual(m.session?.endsAt, Self.monday(19))
        XCTAssertEqual(h.guardFake.calls.filter { $0 == "disablesleep 1" }.count, 1)
        await m.end(reason: .user)
    }

    func testCloseConfirmationAfterAbortedStartCannotStartAReplacementWorkday() async throws {
        let h = Harness(now: Self.monday(10))
        defer { h.home.destroy() }
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        let gate = AsyncGate()
        h.backstop.armGate = gate
        m.startWorkdayMode()
        await gate.waitUntilStarted()
        h.clamshell.closed = true
        await gate.open()
        let check = SessionManager.WorkdayCheck.confirmClose(h.clock.now.addingTimeInterval(LidObserver.debounce))
        let settled = await waitUntil { m.workdayCheck == check }
        XCTAssertTrue(settled)
        let old = try XCTUnwrap(scheduler.scheduled.first?.body)
        m.stopWorkdayMode()
        m.startWorkdayMode()
        XCTAssertEqual(m.workdayCheck, check)
        h.clamshell.closed = false
        old()
        XCTAssertEqual(m.workdayCheck, check)
        XCTAssertFalse(m.isActive)
        XCTAssertEqual(m.commandStatus, "workday waiting")
        m.stopWorkdayMode()
    }

    func testAutomaticStartRechecksLidBeforeAndAfterChangingSleep() async throws {
        for changingSleep in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            let scheduler = RecordingWorkdayScheduler()
            let m = makeManager(h: h, scheduler: scheduler)
            h.clock.now = Self.monday(10)
            m.updateConfig { $0.defaultEndsWorkday = true }
            let gate = AsyncGate()
            if changingSleep { h.guardFake.sleepGate = gate } else { h.backstop.armGate = gate }
            m.startWorkdayMode()
            await gate.waitUntilStarted()
            h.clamshell.closed = true
            await gate.open()
            let settled = await waitUntil { scheduler.isScheduled && !m.isActive }
            XCTAssertTrue(settled)
            XCTAssertFalse(h.guardFake.sleepDisabled)
            XCTAssertEqual(h.guardFake.calls.contains("disablesleep 1"), changingSleep)
            XCTAssertNil(try h.store.loadSession())
            XCTAssertFalse(try h.store.loadState()?.sleepDisabledByUs ?? false)
            XCTAssertTrue(m.workdayModeEnabled)
        }
    }

    func testEndHourChangeWhileArmingDiscardsOldDeadlineAndRetries() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        h.clock.now = Self.monday(10)
        m.updateConfig { $0.defaultEndsWorkday = true }
        let gate = AsyncGate()
        h.backstop.armGate = gate
        m.startWorkdayMode()
        await gate.waitUntilStarted()
        m.updateConfig { $0.workdayEndHour = 14 }
        await gate.open()
        let settled = await waitUntil { scheduler.isScheduled }
        XCTAssertTrue(settled)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertFalse(h.guardFake.sleepDisabled)
        h.backstop.armGate = nil
        h.clock.advance(SessionManager.workdayStartRetryDelay)
        XCTAssertTrue(scheduler.fireFirst())
        let started = await waitUntil { m.isActive }
        XCTAssertTrue(started)
        XCTAssertEqual(m.session?.endsAt, Self.monday(14))
        await m.end(reason: .user)
    }
}

extension WorkdayRaceTests {
    func testUnknownLidRetriesWithoutAnOpenEvent() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clock.now = Self.monday(10)
        h.clamshell.closed = nil
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        let retry = h.clock.now.addingTimeInterval(SessionManager.workdayStartRetryDelay)
        XCTAssertEqual(scheduler.scheduledDates, [retry])
        XCTAssertEqual(m.commandStatus, "workday lid state unknown; retry at 2026-12-21 10:00")
        withLanguage(.chinese) {
            XCTAssertEqual(StatusItemController.workdayStatus(manager: m, now: h.clock.now),
                           "无法读取开合盖状态 · 将于 2026-12-21 10:00 重试")
        }
        h.clock.advance(5)
        m.displaysAsleepChanged(false)
        XCTAssertEqual(scheduler.scheduledDates, [retry])
        XCTAssertTrue(h.guardFake.calls.isEmpty)
        XCTAssertNil(try h.store.loadSession())

        h.clamshell.closed = false
        h.clock.now = retry
        XCTAssertTrue(scheduler.fireFirst())
        let started = await waitUntil { m.isActive && scheduler.isScheduled }
        XCTAssertTrue(started)
        XCTAssertEqual(m.session?.endsAt, Self.monday(19))
        await m.end(reason: .user)
    }

    func testUnknownLidRetriesAreBoundedAndCanBeCancelled() {
        let h = Harness()
        defer { h.home.destroy() }
        h.clock.now = Self.monday(10)
        h.clamshell.closed = nil
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        for _ in 1...SessionManager.workdayStartRetryLimit {
            h.clock.advance(SessionManager.workdayStartRetryDelay)
            XCTAssertEqual(scheduler.scheduledDates, [h.clock.now])
            XCTAssertTrue(scheduler.fireFirst())
        }
        XCTAssertEqual(scheduler.scheduledDates, [SessionMath.nextWorkdayStart(after: h.clock.now, timeZone: Self.workdayZone)])
        XCTAssertTrue(h.guardFake.calls.isEmpty)
        m.stopWorkdayMode()
        m.startWorkdayMode()
        XCTAssertEqual(scheduler.scheduledDates, [h.clock.now.addingTimeInterval(30)])
        m.updateConfig { $0.defaultEndsWorkday = false }
        XCTAssertTrue(scheduler.scheduledDates.isEmpty)
        XCTAssertFalse(m.workdayModeEnabled)
    }

    func testScheduleEditReplacesPendingLidCheckAndIgnoresOldCallback() throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clock.now = Self.monday(10)
        h.clamshell.closed = nil
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        m.startWorkdayMode()
        let stale = try XCTUnwrap(scheduler.scheduled.first?.body)
        m.updateConfig { $0.workdayEndHour = 9 }
        let next = SessionMath.nextWorkdayStart(after: h.clock.now, timeZone: Self.workdayZone)
        XCTAssertEqual(scheduler.scheduledDates, [next])
        let cancellations = scheduler.cancelCount
        stale()
        XCTAssertEqual(scheduler.cancelCount, cancellations)
        XCTAssertEqual(m.workdayCheck, .start(next))
        XCTAssertTrue(h.guardFake.calls.isEmpty)
        m.stopWorkdayMode()
    }

    func testManualStartExpiringDuringArmOrDisableIsUndone() async throws {
        for changingSleep in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            let m = h.makeManager()
            let gate = AsyncGate()
            if changingSleep { h.guardFake.sleepGate = gate } else { h.backstop.armGate = gate }
            let start = Task { await m.tryStart(duration: 60) }
            await gate.waitUntilStarted()
            h.clock.now.addTimeInterval(60)
            await gate.open()
            let started = await start.value
            XCTAssertFalse(started)
            XCTAssertNil(m.session)
            XCTAssertNil(try h.store.loadSession())
            XCTAssertEqual(h.guardFake.calls, changingSleep ? ["disablesleep 1", "disablesleep 0"] : [])
            XCTAssertFalse(h.guardFake.sleepDisabled)
        }
    }

    func testUnknownLidWhileStartingRollsBackThenRetries() async throws {
        for changingSleep in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            h.clock.now = Self.monday(10)
            let scheduler = RecordingWorkdayScheduler()
            let m = makeManager(h: h, scheduler: scheduler)
            m.updateConfig { $0.defaultEndsWorkday = true }
            let gate = AsyncGate()
            if changingSleep { h.guardFake.sleepGate = gate } else { h.backstop.armGate = gate }
            m.startWorkdayMode()
            await gate.waitUntilStarted()
            h.clamshell.closed = nil
            await gate.open()
            let retry = h.clock.now.addingTimeInterval(30)
            let settled = await waitUntil { m.workdayCheck == .lidRetry(retry) }
            XCTAssertTrue(settled)
            XCTAssertEqual(scheduler.scheduledDates, [retry])
            XCTAssertFalse(h.guardFake.sleepDisabled)
            XCTAssertNil(try h.store.loadSession())
            h.clock.now = retry
            h.clamshell.closed = true
            XCTAssertTrue(scheduler.fireFirst())
            let confirmation = retry.addingTimeInterval(LidObserver.debounce)
            XCTAssertEqual(scheduler.scheduledDates, [confirmation])
            h.clock.now = confirmation
            XCTAssertTrue(scheduler.fireFirst())
            XCTAssertEqual(scheduler.scheduledDates, [SessionMath.nextWorkdayStart(after: confirmation, timeZone: Self.workdayZone)])
            m.stopWorkdayMode()
        }
    }

    func testUnrelatedSettingsPreserveFailedStartRetry() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        h.clock.now = Self.monday(10)
        let scheduler = RecordingWorkdayScheduler()
        let m = makeManager(h: h, scheduler: scheduler)
        m.updateConfig { $0.defaultEndsWorkday = true }
        h.backstop.failArm = true
        m.startWorkdayMode()
        let retried = await waitUntil { scheduler.isScheduled }
        XCTAssertTrue(retried)
        let cancellations = scheduler.cancelCount
        let retry = h.clock.now.addingTimeInterval(30)
        h.backstop.failArm = false
        h.clock.advance(10)
        m.updateConfig { $0.muteOnLidClose.toggle() }
        m.updateConfig { $0.darkenDisplayOnLidClose.toggle() }
        m.updateConfig { $0.addApp("example.app") }
        await m.waitForQueuedWork()
        XCTAssertFalse(m.isActive)
        XCTAssertEqual(m.workdayCheck, .retry(retry))
        XCTAssertEqual(scheduler.cancelCount, cancellations)
        XCTAssertEqual(scheduler.scheduledDates, [retry])
        XCTAssertEqual(try h.store.loadConfig()?.rule(for: "example.app"), .keepRunning)
        h.clock.now = retry
        XCTAssertTrue(scheduler.fireFirst())
        let started = await waitUntil { m.isActive }
        XCTAssertTrue(started)
        await m.end(reason: .user)
    }
}

extension WorkdayRaceTests {
    func testPhysicalOpenAtDeskStartsTodaysWorkday() async throws {
        let h = Harness(now: Self.monday(7).addingTimeInterval(-300))
        defer { h.home.destroy() }
        let observer = LidObserver(read: {
            h.clamshell.closed.map { $0 ? .closedAtDesk : .open }
        }, debounce: 0.01, register: { true }, physicalOnly: true)
        defer { observer.stop() }
        let manager = h.makeManager(workdayTimeZone: { Self.workdayZone }, workdayWatcher: observer)
        manager.updateConfig { $0.defaultEndsWorkday = true }
        manager.startWorkdayMode()
        h.clamshell.closed = true
        h.clamshell.atDesk = true
        observer.handleInterest()
        let settled = expectation(description: "physical close at desk")
        observer.whenSettled { delivered in
            XCTAssertTrue(delivered)
            settled.fulfill()
        }
        await fulfillment(of: [settled], timeout: 2)
        h.clock.now = Self.monday(7).addingTimeInterval(300)
        manager.evaluateWorkdayMode()
        XCTAssertNil(manager.session)
        h.clamshell.closed = false
        observer.handleInterest()
        let active = await waitUntil { manager.isActive }
        XCTAssertTrue(active)
        XCTAssertEqual(manager.session?.endsAt, Self.monday(19))
        await manager.end(reason: .user)
    }
}
