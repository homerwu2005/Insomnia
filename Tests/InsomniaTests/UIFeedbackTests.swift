import AppKit
import XCTest
@testable import Insomnia

/// The start and end sounds from Compact's own start and end path. Each
/// test records the cues the controller asks the app to play; none plays
/// audio. The switch is off by default, so it is turned on where a cue is
/// expected.
@MainActor
final class UIFeedbackTests: XCTestCase {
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

    func testACompactStartAndEndPlayAfterTheyComplete() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.sessionSounds = true
        let recorder = CueRecorder()
        let controller = recorder.controller(manager)
        let gate = AsyncGate()
        h.backstop.armGate = gate

        controller.compactSubmit()
        await gate.waitUntilStarted()
        XCTAssertTrue(recorder.cues.isEmpty, "the start sound waits for activation")
        await gate.open()
        await settle { recorder.cues == [.activated] }
        XCTAssertTrue(manager.isActive)
        XCTAssertEqual(recorder.cues, [.activated])

        let restoreGate = AsyncGate()
        h.guardFake.restoreGate = restoreGate
        controller.compactEnd()
        await restoreGate.waitUntilStarted()
        XCTAssertEqual(recorder.cues, [.activated], "the end sound waits for restoration")
        await restoreGate.open()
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
        controller.compactSubmit()
        await settle { manager.isActive && recorder.cues == [.activated] }
        h.guardFake.throwOn = ["disablesleep 0"]
        controller.compactEnd()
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
        controller.compactSubmit()
        await settle { controller.model.phase != .starting }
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
        controller.compactSubmit()
        await settle { manager.isActive && !controller.compactModel.isBusy }
        controller.compactEnd()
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
            controller.compactSubmit()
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
            controller.compactSubmit()
            await settle { manager.isActive && !controller.compactModel.isBusy }
            controller.compactEnd()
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
