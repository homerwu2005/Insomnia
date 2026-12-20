import XCTest
@testable import Insomnia

/// Compact's pending start and extension phases. The projected countdown
/// appears the moment a request is submitted, and the eye opens; a refused
/// request keeps the exact length in the panel for a retry.
@MainActor
final class UIStartupTests: XCTestCase {
    @MainActor
    private struct Rig {
        let h: Harness
        let manager: SessionManager
        let controller: StatusItemController

        init() {
            h = Harness()
            manager = h.makeManager()
            let clock = h.clock
            controller = StatusItemController(
                manager: manager, status: PlaceholderStatus(), showSettings: {},
                clock: { clock.now }, makeStatusItem: TestStatusItem.make,
                configureStatusItem: TestStatusItem.configure, defaults: TestStatusItem.defaults,
                presentation: TestUIPresentation.value
            )
        }

        func type(_ input: DurationInput) {
            controller.compactModel.entry.input = input
        }
    }

    private func waitUntil(_ timeout: TimeInterval = 2, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testAStartShowsTheProjectionUntilTheManagerAnswers() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        rig.type(DurationInput(days: 1))

        rig.controller.compactSubmit()
        await gate.waitUntilStarted()
        XCTAssertFalse(rig.manager.isActive)
        XCTAssertEqual(rig.controller.model.phase, .starting)
        XCTAssertEqual(rig.controller.model.pendingCountdown, "1d 0:00:00")
        XCTAssertTrue(rig.controller.pendingTickArmed)
        XCTAssertEqual(rig.controller.compactModel.entry.input, DurationInput(days: 1))

        await gate.open()
        let started = await waitUntil { rig.manager.isActive && rig.controller.model.phase == .running }
        XCTAssertTrue(started)
        XCTAssertNil(rig.controller.model.pendingCountdown)
        XCTAssertFalse(rig.controller.pendingTickArmed)
        XCTAssertEqual(rig.manager.countdownText, "1d 0:00:00")
    }

    func testAChangeOfCountdownStyleRestylesThePendingStart() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        rig.type(DurationInput(days: 1))
        rig.controller.compactSubmit()
        await gate.waitUntilStarted()
        XCTAssertEqual(rig.controller.model.pendingCountdown, "1d 0:00:00")
        XCTAssertTrue(rig.controller.pendingTickArmed)

        rig.manager.config.countdownStyle = .endTime
        let restyled = await waitUntil { !rig.controller.pendingTickArmed }
        XCTAssertTrue(restyled)
        XCTAssertEqual(
            rig.controller.model.pendingCountdown,
            SessionMath.formatEndTime(
                rig.h.clock.now.addingTimeInterval(86400),
                now: rig.h.clock.now
            )
        )

        rig.manager.config.countdownStyle = .remaining
        let ticking = await waitUntil { rig.controller.pendingTickArmed }
        XCTAssertTrue(ticking)
        XCTAssertEqual(rig.controller.model.pendingCountdown, "1d 0:00:00")

        await gate.open()
        let settled = await waitUntil { rig.controller.model.pendingCountdown == nil }
        XCTAssertTrue(settled)
    }

    func testARefusedStartKeepsTheTypedLength() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        rig.h.backstop.failArm = true
        rig.type(DurationInput(days: 1))

        rig.controller.compactSubmit()
        let refused = await waitUntil { !rig.manager.isActive && rig.controller.compactModel.error != nil }
        XCTAssertTrue(refused)
        XCTAssertEqual(rig.controller.model.phase, .idle)
        XCTAssertEqual(rig.controller.compactModel.entry.input, DurationInput(days: 1))
        XCTAssertNil(rig.controller.model.pendingCountdown)
    }

    func testARetryAfterARefusalSpendsTheKeptLength() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        rig.h.backstop.failArm = true
        rig.type(DurationInput(days: 1))
        rig.controller.compactSubmit()
        let refused = await waitUntil { rig.controller.compactModel.error != nil }
        XCTAssertTrue(refused)

        rig.h.backstop.failArm = false
        rig.controller.compactSubmit()
        let started = await waitUntil { rig.manager.isActive }
        XCTAssertTrue(started)
        XCTAssertEqual(rig.manager.session?.endsAt.timeIntervalSince(rig.manager.session!.startedAt), 86400)
        XCTAssertNil(rig.controller.compactModel.error)
        await rig.manager.end(reason: .user)
    }

    func testASubmitWhileAnExtendIsPendingIsIgnored() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        await rig.manager.start(duration: 3600)
        let running = await waitUntil { rig.controller.model.phase == .running }
        XCTAssertTrue(running)

        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        rig.type(DurationInput(hours: 1))
        rig.controller.compactSubmit()
        let firstSubmitted = await waitUntil { rig.controller.model.pendingCountdown == "2:00:00" }
        XCTAssertTrue(firstSubmitted)

        rig.type(DurationInput(hours: 2))
        rig.controller.compactSubmit()
        XCTAssertEqual(rig.controller.model.pendingCountdown, "2:00:00")

        await gate.open()
        let settled = await waitUntil { rig.controller.model.pendingCountdown == nil }
        XCTAssertTrue(settled)
        XCTAssertEqual(rig.controller.model.phase, .running)
        XCTAssertEqual(rig.manager.countdownText, "2:00:00")
    }

    func testEndingWhileAnExtendIsPendingLeavesTheItemIdle() async {
        let rig = Rig()
        defer { rig.h.home.destroy() }
        await rig.manager.start(duration: 3600)
        let running = await waitUntil { rig.controller.model.phase == .running }
        XCTAssertTrue(running)

        let gate = AsyncGate()
        rig.h.backstop.armGate = gate
        rig.type(DurationInput(hours: 1))
        rig.controller.compactSubmit()
        await gate.waitUntilStarted()
        XCTAssertEqual(rig.controller.model.phase, .running)

        rig.controller.compactEnd()
        await settleQueuedRequests()
        await gate.open()
        let idle = await waitUntil { !rig.manager.isActive && rig.controller.model.phase == .idle }
        XCTAssertTrue(idle)
        XCTAssertNil(rig.controller.model.pendingCountdown)
        XCTAssertNil(rig.controller.compactModel.error)
        XCTAssertEqual(rig.manager.countdownText, "")
    }

    func testOnlyAPhaseWithALiveSessionShowsRunningControls() {
        XCTAssertFalse(MenuBarModel.Phase.starting.showsRunningControls)
        XCTAssertFalse(MenuBarModel.Phase.idle.showsRunningControls)
        XCTAssertTrue(MenuBarModel.Phase.running.showsRunningControls)
        XCTAssertEqual(StatusItemController.phase(forActive: true, phase: .starting), .running)
        XCTAssertEqual(StatusItemController.phase(forActive: false, phase: .running), .idle)
        XCTAssertNil(StatusItemController.phase(forActive: false, phase: .starting))
    }
}
