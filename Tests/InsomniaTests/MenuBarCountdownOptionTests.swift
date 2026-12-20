import AppKit
import XCTest
@testable import Insomnia

/// The countdown style is chosen in Settings and read from the manager's
/// `countdownText`. Compact keeps the countdown in its dropdown, so the
/// right-click menu is where a configured end time becomes visible.
@MainActor
final class MenuBarCountdownOptionTests: XCTestCase {
    override func setUp() {
        resetTestGlobals()
    }

    /// The menu's running line is named for what it carries, not for one
    /// style: it reads "Countdown: …" in both languages.
    func testTheMenuNamesTheCountdownLine() {
        let items = StatusMenu.items(
            sessionActive: true,
            sleepHeld: true,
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
    /// time changes the menu row as well as the dropdown countdown.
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
    /// ticks then, so a time left would go stale.
    func testTheEyeReadsTheEndTimeWhenTheBarIsSetToIt() {
        func value(shows: Bool = false, running: Bool = true, style: CountdownStyle) -> String {
            StatusRootView.eyeAccessibilityValue(
                showsCountdown: shows, running: running, style: style,
                remaining: "2h 14m", endTime: "6:30 PM"
            )
        }
        XCTAssertEqual(value(style: .remaining), "Time left: 2h 14m")
        XCTAssertEqual(value(style: .endTime), "Ends at 6:30 PM")
        XCTAssertEqual(value(shows: true, style: .endTime), "", "the dropdown shows it")
        XCTAssertEqual(value(running: false, style: .endTime), "")
        XCTAssertEqual(
            StatusRootView.eyeAccessibilityValue(
                showsCountdown: false, running: true, style: .endTime,
                remaining: "2h 14m", endTime: ""
            ),
            "Time left: 2h 14m"
        )
    }

    /// The style never changes the status item's width: the eye alone is
    /// drawn in the bar, and the countdown lives in the dropdown.
    @MainActor
    func testTheCountdownStyleDoesNotChangeTheBarWidth() async {
        _ = NSApplication.shared
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        let model = MenuBarModel()
        func width() -> CGFloat {
            StatusItemController.makeHostingView(
                StatusRootView(model: model, manager: manager, onTapIcon: {}, onWidthChange: { _ in })
            ).fittingSize.width
        }
        let idle = width()
        manager.config.countdownStyle = .endTime
        XCTAssertEqual(width(), idle, accuracy: 0.001)

        model.phase = .starting
        model.pendingCountdown = "1:00:00"
        XCTAssertEqual(width(), idle, accuracy: 0.001)

        await manager.start(duration: 3600)
        model.phase = .running
        XCTAssertEqual(width(), idle, accuracy: 0.001)
        await manager.end(reason: .user)
    }
}
