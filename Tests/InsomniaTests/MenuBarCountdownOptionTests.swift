import AppKit
import XCTest
@testable import Insomnia

/// The countdown style is chosen in Settings and read from the manager's
/// `countdownText`. The right-click menu is where a configured end time
/// becomes visible; the eye itself never ticks.
@MainActor
final class MenuBarCountdownOptionTests: XCTestCase {
    override func setUp() async throws {
        resetTestGlobals()
    }

    /// The menu's running line is named for what it carries, not for one
    /// style: it reads "Countdown: …" in both languages.
    func testTheMenuNamesTheCountdownLine() {
        let items = StatusMenu.items(
            phase: .running,
            sleepStatus: .held,
            machine: "Lid: open · 82%",
            actions: nil,
            throttledBrowsers: [],
            error: nil,
            remaining: "2h 14m"
        )
        XCTAssertEqual(items[0].title, "Countdown: 2h 14m")
        XCTAssertEqual(items[0].kind, .info)
        XCTAssertEqual(StatusMenu.countdownLine("2h 14m"), "Countdown: 2h 14m")

        L10n.language = .chinese
        defer { L10n.language = .english }
        XCTAssertEqual(StatusMenu.countdownLine("2h 14m"), "倒计时：2h 14m")
    }

    /// The right-click menu carries the manager's text, so choosing the end
    /// time changes the menu row.
    @MainActor
    func testTheMenuUsesTheManagerCountdownTextForBothStyles() async {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let status = PlaceholderStatus()
        await manager.start(duration: 3600)

        for style in [CountdownStyle.remaining, .endTime] {
            manager.config.countdownStyle = style
            manager.countdownStyleChanged()
            let titles = StatusItemController.menuItems(manager: manager, status: status).map(\.title)
            XCTAssertTrue(titles.contains(StatusMenu.countdownLine(manager.countdownText)), "\(style)")
            XCTAssertFalse(titles.contains { $0.hasPrefix("Time left:") }, "\(style)")
        }
        await manager.end(reason: .user)
    }

    /// With no session the menu carries neither a countdown nor End session.
    @MainActor
    func testTheMenuHasNoCountdownWithoutASession() {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let titles = StatusItemController.menuItems(manager: manager, status: PlaceholderStatus()).map(\.title)
        XCTAssertFalse(titles.contains { $0.hasPrefix("Countdown:") })
        XCTAssertFalse(titles.contains(StatusMenu.endSessionTitle))
    }

    /// VoiceOver reads the end time when that is the chosen style: nothing
    /// ticks then, so a time left would go stale. An idle eye says so.
    func testTheEyeReadsTheEndTimeWhenTheBarIsSetToIt() {
        XCTAssertEqual(
            StatusRootView.eyeAccessibilityValue(running: true, style: .remaining, endTime: ""),
            "Keeping awake")
        XCTAssertEqual(
            StatusRootView.eyeAccessibilityValue(running: true, style: .endTime, endTime: "2027-01-15 18:30"),
            "Ends at 2027-01-15 18:30")
        XCTAssertEqual(
            StatusRootView.eyeAccessibilityValue(running: true, style: .endTime, endTime: ""),
            "Keeping awake", "no stale time to read")
        XCTAssertEqual(
            StatusRootView.eyeAccessibilityValue(running: false, style: .endTime, endTime: "2027-01-15 18:30"),
            "Inactive")
    }

    /// The style never changes the status item's width: the eye alone is
    /// drawn in the bar, and the countdown lives in the right-click menu.
    @MainActor
    func testTheCountdownStyleDoesNotChangeTheBarWidth() async {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        func width() -> CGFloat {
            StatusItemController.makeHostingView(
                StatusRootView(manager: manager, onTapIcon: {}, onWidthChange: { _ in })
            ).fittingSize.width
        }
        let idle = width()
        manager.config.countdownStyle = .endTime
        XCTAssertEqual(width(), idle, accuracy: 0.001)

        await manager.start(duration: 3600)
        XCTAssertEqual(width(), idle, accuracy: 0.001)
        await manager.end(reason: .user)
        XCTAssertEqual(width(), idle, accuracy: 0.001)
    }
}
