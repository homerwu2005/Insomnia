import SwiftUI
import XCTest
@testable import Insomnia

/// Workday's armed-but-idle state is a tiny hole inside the closed eye. It
/// is drawn in the same 17 pt mark, so the status item's width never moves,
/// and an open (running) eye is untouched.
@MainActor
final class WorkdayWaitingIconTests: XCTestCase {
    func testWaitingOnlyAppliesToTheArmedIdleState() {
        XCTAssertTrue(StatusRootView.workdayWaiting(
            workdayModeEnabled: true, isActive: false, phase: .idle
        ))
        XCTAssertFalse(StatusRootView.workdayWaiting(
            workdayModeEnabled: true, isActive: true, phase: .running
        ))
        XCTAssertFalse(StatusRootView.workdayWaiting(
            workdayModeEnabled: true, isActive: false, phase: .starting
        ))
        XCTAssertFalse(StatusRootView.workdayWaiting(
            workdayModeEnabled: false, isActive: false, phase: .idle
        ))
    }

    func testTheHoleOnlyShowsOnAClosedEyeAndStaysInsideTheMark() {
        XCTAssertTrue(EyeMarkView.showsWaitingHole(waiting: true, progress: 0))
        XCTAssertTrue(EyeMarkView.showsWaitingHole(waiting: true, progress: 0.5))
        XCTAssertFalse(EyeMarkView.showsWaitingHole(waiting: true, progress: 0.51))
        XCTAssertFalse(EyeMarkView.showsWaitingHole(waiting: true, progress: 1))
        XCTAssertFalse(EyeMarkView.showsWaitingHole(waiting: false, progress: 0))

        let size: CGFloat = 17
        let hole = EyeMarkView.waitingHoleDiameter(size: size)
        XCTAssertGreaterThan(hole, 0)
        XCTAssertLessThan(hole, size / 4)
    }

    func testWaitingDoesNotChangeTheStatusItemWidthOrTheRunningEye() async {
        let h = Harness()
        defer { h.home.destroy() }
        let early = Calendar(identifier: .gregorian).date(from: DateComponents(
            timeZone: TimeZone(identifier: "Asia/Shanghai"),
            year: 2026, month: 12, day: 21, hour: 6
        ))!
        h.clock.now = early
        let manager = h.makeManager()
        manager.updateConfig { $0.defaultEndsWorkday = true }
        let model = MenuBarModel()
        func width() -> CGFloat {
            StatusItemController.makeHostingView(
                StatusRootView(model: model, manager: manager, onTapIcon: {}, onWidthChange: { _ in })
            ).fittingSize.width
        }
        func markSize(waiting: Bool, progress: CGFloat) -> NSSize {
            NSHostingView(rootView: EyeMarkView(
                progress: progress, reduceMotion: true, waiting: waiting
            )).fittingSize
        }

        let idle = width()
        XCTAssertFalse(manager.workdayModeEnabled)
        manager.startWorkdayMode()
        XCTAssertTrue(StatusRootView.workdayWaiting(
            workdayModeEnabled: manager.workdayModeEnabled,
            isActive: manager.isActive,
            phase: model.phase
        ))
        XCTAssertEqual(width(), idle, accuracy: 0.001)
        XCTAssertEqual(markSize(waiting: true, progress: 0), markSize(waiting: false, progress: 0))

        // The hole is gated off for an open eye: its mark is the same as one
        // drawn without waiting, at the same size.
        let openSize = markSize(waiting: true, progress: 1)
        XCTAssertEqual(openSize, markSize(waiting: false, progress: 1))
        XCTAssertEqual(openSize, markSize(waiting: false, progress: 0))

        await manager.start(duration: 3600)
        model.phase = .running
        XCTAssertFalse(StatusRootView.workdayWaiting(
            workdayModeEnabled: manager.workdayModeEnabled,
            isActive: manager.isActive,
            phase: model.phase
        ))
        XCTAssertEqual(width(), idle, accuracy: 0.001)
        await manager.end(reason: .user)
    }
}
