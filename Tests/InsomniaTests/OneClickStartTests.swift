import AppKit
import XCTest
@testable import Insomnia

/// Compact's one-click start: a plain eye tap asks for the configured
/// default length, while Option/Control still open the dropdown. A double
/// tap toggles the session when that setting is on.
@MainActor
final class OneClickStartTests: XCTestCase {
    private func controller(_ h: Harness, _ manager: SessionManager) -> StatusItemController {
        let clock = h.clock
        return StatusItemController(
            manager: manager, status: PlaceholderStatus(), showSettings: {},
            clock: { clock.now }, makeStatusItem: TestStatusItem.make,
            configureStatusItem: TestStatusItem.configure, defaults: TestStatusItem.defaults,
            presentation: TestUIPresentation.value
        )
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testPlainTapOpensTheDropdownWhenOneClickStartIsOff() {
        let h = Harness()
        defer { h.home.destroy() }
        let control = controller(h, h.makeManager())
        control.iconTapped(modifiers: [])
        XCTAssertTrue(control.compactModel.isPresented)
        XCTAssertNil(control.sessionRequest)
        control.closeCompactDropdown()
    }

    func testPlainTapStartsTheDefaultLengthWithOneClickStartOn() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.oneClickStart = true
        manager.config.doubleClickToggles = false
        let control = controller(h, manager)
        control.iconTapped(modifiers: [])
        XCTAssertFalse(control.compactModel.isPresented)
        XCTAssertNotNil(control.sessionRequest)
        XCTAssertEqual(control.compactModel.entry.keptRequest?.seconds, manager.config.defaultPreset)
        let started = await waitUntil { manager.isActive }
        XCTAssertTrue(started)
        await manager.end(reason: .user)
    }

    func testOptionAndControlTapsOpenTheDropdownInsteadOfStarting() {
        for modifiers in [NSEvent.ModifierFlags.option, .control] {
            let h = Harness()
            defer { h.home.destroy() }
            let manager = h.makeManager()
            manager.config.oneClickStart = true
        manager.config.doubleClickToggles = false
            let control = controller(h, manager)
            control.iconTapped(modifiers: modifiers)
            XCTAssertTrue(control.compactModel.isPresented)
            XCTAssertNil(control.sessionRequest)
            control.closeCompactDropdown()
        }
    }

    func testWorkdayIsArmedByTheDefaultStart() {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.oneClickStart = true
        manager.config.doubleClickToggles = false
        manager.config.defaultEndsWorkday = true
        let control = controller(h, manager)
        control.iconTapped(modifiers: [])
        XCTAssertTrue(manager.workdayModeEnabled)
        XCTAssertNil(control.sessionRequest)
        XCTAssertFalse(manager.isActive)
    }

    func testARefusedOneClickStartReopensTheDropdownWithTheLengthKept() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.oneClickStart = true
        manager.config.doubleClickToggles = false
        let gate = AsyncGate()
        h.backstop.armGate = gate
        h.backstop.failArm = true
        let control = controller(h, manager)
        control.iconTapped(modifiers: [])
        await gate.waitUntilStarted()
        await gate.open()
        let settled = await waitUntil { !manager.isActive && control.compactModel.error != nil }
        XCTAssertTrue(settled)
        XCTAssertTrue(control.compactModel.isPresented)
        XCTAssertEqual(control.compactModel.entry.keptRequest?.seconds, manager.config.defaultPreset)
        control.closeCompactDropdown()
    }

    func testADoubleTapTogglesTheSession() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let control = controller(h, manager)
        XCTAssertTrue(control.iconDoubleTapped(modifiers: []))
        let started = await waitUntil { manager.isActive }
        XCTAssertTrue(started)
        XCTAssertTrue(control.iconDoubleTapped(modifiers: []))
        let ended = await waitUntil { !manager.isActive }
        XCTAssertTrue(ended)
    }

    func testOptionDoubleTapDoesNotToggleTheSession() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let control = controller(h, manager)
        XCTAssertFalse(control.iconDoubleTapped(modifiers: .option))
        XCTAssertFalse(manager.isActive)
        XCTAssertNil(control.sessionRequest)
    }
}
