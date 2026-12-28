import AppKit
import XCTest
@testable import Insomnia

/// The start and end sounds from the menu's Start/End and the eye's double
/// click. Each test records the cues the controller asks the app to play;
/// none plays audio. The switch is off by default, so it is turned on where
/// a cue is expected.
@MainActor
final class UIFeedbackTests: XCTestCase {
    @MainActor
    func testOldReminderCannotClearReplacementEvenAtSameDeadline() {
        let end = Date().addingTimeInterval(600)
        let reminder = ReminderScheduler { end }
        reminder.sync(endsAt: end)
        let old = reminder.generation
        let due = end.addingTimeInterval(-ReminderScheduler.lead)
        reminder.cancel()
        XCTAssertFalse(reminder.consume(old, endsAt: end, now: due))
        reminder.sync(endsAt: end)
        XCTAssertFalse(reminder.consume(old, endsAt: end, now: due))
        XCTAssertEqual(reminder.scheduledFor, due)
        let current = reminder.generation
        XCTAssertTrue(reminder.consume(current, endsAt: end, now: due.addingTimeInterval(5)))
        XCTAssertFalse(reminder.consume(current, endsAt: end, now: due))
    }

    func testReminderRejectsChangedSessionAndLateWake() {
        let end = Date().addingTimeInterval(600)
        let due = end.addingTimeInterval(-ReminderScheduler.lead)
        for (live, now) in [(end.addingTimeInterval(60), due), (end, due.addingTimeInterval(60)), (end, end)] {
            let reminder = ReminderScheduler { live }
            reminder.sync(endsAt: end)
            XCTAssertFalse(reminder.consume(reminder.generation, endsAt: end, now: now))
            XCTAssertNil(reminder.scheduledFor)
        }
    }

    @MainActor
    private final class CueRecorder {
        var cues: [SessionSoundCue] = []
        /// What the registry says of the lid when a cue would play: true is
        /// closed. Nil, as on a Mac with no lid, leaves `status.lidClosed`.
        var lid: Bool?
        var lidReads = 0

        func controller(_ manager: SessionManager, status: PlaceholderStatus = PlaceholderStatus()) -> StatusItemController {
            StatusItemController(
                manager: manager, status: status, showSettings: {},
                readLid: { [weak self] in
                    self?.lidReads += 1
                    return self?.lid
                },
                playSessionSound: { [weak self] in self?.cues.append($0) },
                makeStatusItem: TestStatusItem.make,
                configureStatusItem: TestStatusItem.configure,
                defaults: TestStatusItem.defaults,
                presentation: TestUIPresentation.value
            )
        }
    }

    private func settle(_ complete: () -> Bool) async {
        let deadline = Date().addingTimeInterval(2)
        while !complete(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testReminderReschedulesWhenSessionBecomesReadableAgain() async throws {
        let h = Harness(now: Date())
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        await manager.start(duration: 3600)
        await settle { controller.reminder.scheduledFor != nil }
        let file = h.home.paths.sessionFile
        let data = try Data(contentsOf: file)
        try Data("{".utf8).write(to: file)
        controller.reminder.sync(endsAt: manager.reminderDeadline)
        XCTAssertNil(controller.reminder.scheduledFor)
        try data.write(to: file)
        await manager.checkSleepHeld()
        await settle { controller.reminder.scheduledFor != nil }
        XCTAssertNotNil(controller.reminder.scheduledFor)
        await manager.end(reason: .user)
    }

    func testReminderStopsWhileBlockedEndKeepsSessionInMemory() async throws {
        let h = Harness(now: Date())
        defer { h.home.destroy() }
        let manager = h.makeManager(lockTimeout: 0.03)
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        await manager.start(duration: 3600)
        await settle { controller.reminder.scheduledFor != nil }
        let due = try XCTUnwrap(controller.reminder.scheduledFor)
        let token = controller.reminder.generation
        let deadline = try XCTUnwrap(manager.session?.endsAt)
        let lock = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        await manager.end(reason: .user)
        lock.release()
        XCTAssertNotNil(manager.session)
        XCTAssertNil(manager.reminderDeadline)
        XCTAssertEqual(manager.sessionPhase, .recoveryPending)
        XCTAssertFalse(controller.reminder.consume(token, endsAt: deadline, now: due))
        XCTAssertNil(controller.reminder.scheduledFor)
        _ = await manager.retryRecovery()
    }

    func testAMenuStartAndEndPlayAfterTheyComplete() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.sessionSounds = true
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        let gate = AsyncGate()
        h.backstop.armGate = gate

        controller.performMenuAction(.startSession)
        await gate.waitUntilStarted()
        XCTAssertTrue(recorder.cues.isEmpty, "the start sound waits for activation")
        await gate.open()
        await settle { recorder.cues == [.activated] }
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(recorder.cues, [.activated])

        let restoreGate = AsyncGate()
        h.guardFake.restoreGate = restoreGate
        controller.performMenuAction(.endSession)
        await restoreGate.waitUntilStarted()
        XCTAssertEqual(recorder.cues, [.activated], "the end sound waits for restoration")
        await restoreGate.open()
        await settle { recorder.cues.count == 2 }
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(recorder.cues, [.activated, .deactivated])
    }

    func testDoubleClickCancelsManualStartWaitingForLock() async throws {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager(lockTimeout: 5)
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        let lock = try XCTUnwrap(try RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        controller.iconDoubleTapped()
        await settle { manager.sessionPhase == .starting }
        XCTAssertEqual(manager.commandStatus, "session starting")
        let ticket = manager.endTicket
        controller.iconDoubleTapped()
        await settle { manager.endTicket != ticket }
        XCTAssertNotEqual(manager.endTicket, ticket)
        lock.release()
        await controller.sessionRequest?.value
        XCTAssertEqual(manager.sessionPhase, .idle)
        XCTAssertNil(try h.store.loadSession())
        XCTAssertFalse(h.guardFake.calls.contains("disablesleep 1"))
        XCTAssertTrue(recorder.cues.isEmpty)
    }

    func testADoubleClickStartAndEndPlayToo() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.sessionSounds = true
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)

        controller.iconDoubleTapped()
        await settle { recorder.cues == [.activated] }
        XCTAssertTrue(manager.isActive)

        controller.iconDoubleTapped()
        await settle { recorder.cues.count == 2 }
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(recorder.cues, [.activated, .deactivated])
    }

    func testIncompleteRestorationDoesNotPlayASuccessSound() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.sessionSounds = true
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        controller.performMenuAction(.startSession)
        await settle { manager.isActive && recorder.cues == [.activated] }
        h.guardFake.throwOn = ["disablesleep 0"]
        controller.performMenuAction(.endSession)
        await settle { manager.lastError != nil }
        XCTAssertTrue(h.guardFake.sleepDisabled)
        XCTAssertEqual(recorder.cues, [.activated])
        h.guardFake.throwOn = []
        await manager.end(reason: .user)
    }

    func testFailedStartIsSilent() async {
        let h = Harness()
        defer { h.home.destroy() }
        h.backstop.failArm = true
        let manager = h.makeManager()
        manager.config.sessionSounds = true
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        controller.performMenuAction(.startSession)
        await controller.sessionRequest?.value
        XCTAssertFalse(manager.isActive)
        XCTAssertNotNil(manager.lastError)
        XCTAssertTrue(recorder.cues.isEmpty)
    }

    func testNothingPlaysWithTheSwitchOff() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        XCTAssertFalse(manager.config.sessionSounds)
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        controller.performMenuAction(.startSession)
        await controller.sessionRequest?.value
        controller.performMenuAction(.endSession)
        await controller.sessionRequest?.value
        XCTAssertFalse(manager.isActive)
        XCTAssertEqual(recorder.cues, [])
        XCTAssertEqual(recorder.lidReads, 0, "with the switch off, nothing reads the lid")
    }

    func testAnEndTheUserDidNotAskForIsSilent() async {
        for reason in [EndReason.timer, .backstop, .quit, .batteryFloor] {
            let h = Harness()
            defer { h.home.destroy() }
            let manager = h.makeManager()
            manager.config.sessionSounds = true
            let recorder = CueRecorder()
            let controller = recorder.controller(manager)
            controller.performMenuAction(.startSession)
            await settle { recorder.cues == [.activated] }
            XCTAssertTrue(manager.isActive, "\(reason)")
            await manager.end(reason: reason)
            await settleQueuedRequests()
            XCTAssertFalse(manager.isActive, "\(reason)")
            XCTAssertEqual(recorder.cues, [.activated], "\(reason)")
        }
    }

    func testNothingPlaysWhileTheDisplaysSleepOrTheLidIsClosed() async {
        for lid in [false, true] {
            let h = Harness()
            defer { h.home.destroy() }
            let manager = h.makeManager()
            manager.config.sessionSounds = true
            let status = PlaceholderStatus()
            if lid {
                status.lidClosed = true
            } else {
                manager.displaysAsleepChanged(true)
            }
            let recorder = CueRecorder()
            let controller = recorder.controller(manager, status: status)
            controller.performMenuAction(.startSession)
            await controller.sessionRequest?.value
            controller.performMenuAction(.endSession)
            await controller.sessionRequest?.value
            XCTAssertFalse(manager.isActive)
            XCTAssertEqual(recorder.cues, [], lid ? "lid closed" : "displays asleep")
        }
    }

    func testBothCuesDecodeAsDistinctShortSoundsWithoutPlayingAudio() throws {
        let start = SessionSoundCue.activated.waveData
        let end = SessionSoundCue.deactivated.waveData
        XCTAssertNotEqual(start, end)
        for data in [start, end] {
            let sound = try XCTUnwrap(NSSound(data: data))
            XCTAssertEqual(sound.duration, 0.14, accuracy: 0.002)
        }
    }
}

extension UIFeedbackTests {
    func testDoubleClickDuringLaunchRecoveryResumesSavedSession() async throws {
        let h = Harness(now: Date())
        defer { h.home.destroy() }
        let first = h.makeManager()
        await first.start(duration: 3600)
        let lock = try XCTUnwrap(RecoveryLock(url: h.home.paths.recoveryLock).tryAcquire())
        let manager = h.makeManager(lockTimeout: 0.03)
        manager.config.doubleClickToggles = true
        manager.config.sessionSounds = true
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        await manager.reconcile()
        XCTAssertEqual(manager.commandStatus, "recovery pending")
        lock.release()
        XCTAssertTrue(controller.iconDoubleTapped())
        await controller.sessionRequest?.value
        let saved = try XCTUnwrap(h.store.loadSession())
        XCTAssertTrue(try XCTUnwrap(manager.session).matches(saved))
        XCTAssertEqual(manager.sessionPhase, .running)
        XCTAssertTrue(recorder.cues.isEmpty, "resuming the existing session must not play a start or end cue")
        XCTAssertFalse(h.guardFake.calls.contains("disablesleep 0"))
        await manager.end(reason: .user)
    }

    func testDueReminderRetriesOnlyForOriginalSessionWithinItsMinute() async throws {
        let h = Harness(now: Date())
        defer { h.home.destroy() }
        let m = h.makeManager()
        await m.start(duration: 3600)
        let end = try XCTUnwrap(m.reminderDeadline)
        let due = end.addingTimeInterval(-ReminderScheduler.lead)
        let reminder = ReminderScheduler(candidate: { m.reminderCandidate }) { m.reminderDeadline }
        reminder.sync(endsAt: end)
        let original = reminder.generation
        let file = h.home.paths.sessionFile
        let data = try Data(contentsOf: file)
        try Data("{".utf8).write(to: file)
        XCTAssertFalse(reminder.consume(original, endsAt: end, now: due))
        XCTAssertEqual(reminder.scheduledFor, due)
        let retry = reminder.generation
        try data.write(to: file)
        XCTAssertTrue(reminder.consume(retry, endsAt: end, now: due.addingTimeInterval(4)))
        XCTAssertFalse(reminder.consume(retry, endsAt: end, now: due.addingTimeInterval(6)))
        reminder.sync(endsAt: end)
        XCTAssertNil(reminder.scheduledFor)

        let replaced = ReminderScheduler(candidate: { m.reminderCandidate }) { m.reminderDeadline }
        replaced.sync(endsAt: end)
        let saved = try XCTUnwrap(h.store.loadSession())
        try h.store.saveSession(Session(startedAt: saved.startedAt, endsAt: saved.endsAt, id: UUID()))
        XCTAssertFalse(replaced.consume(replaced.generation, endsAt: end, now: due))
        XCTAssertNil(replaced.scheduledFor)
        try data.write(to: file)
        await m.end(reason: .user)
    }
}
