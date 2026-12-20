import AppKit
import SwiftUI
import XCTest
@testable import Insomnia

/// The Compact status item is the eye alone. Its insets are fixed, and no
/// session state or Workday waiting mark may change the reported width.
final class MenuBarSpacingTests: XCTestCase {
    @MainActor
    private func measuredRoot(_ model: MenuBarModel, manager: SessionManager) -> NSSize {
        let root = StatusRootView(
            model: model, manager: manager,
            onTapIcon: {}, onWidthChange: { _ in }
        )
        return StatusItemController.makeHostingView(root).fittingSize
    }

    @MainActor
    func testIdleItemKeepsMainIconInsets() {
        _ = NSApplication.shared
        let harness = Harness()
        defer { harness.home.destroy() }
        let size = measuredRoot(MenuBarModel(), manager: harness.makeManager())
        XCTAssertEqual(size.width, StatusRootView.width, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(size.height, 17)
    }

    @MainActor
    func testRunningAndStartingKeepTheSameWidth() async {
        _ = NSApplication.shared
        let harness = Harness()
        defer { harness.home.destroy() }
        let manager = harness.makeManager()
        let model = MenuBarModel()
        let idle = measuredRoot(model, manager: manager).width

        model.phase = .starting
        model.pendingCountdown = "1:00:00"
        XCTAssertEqual(measuredRoot(model, manager: manager).width, idle, accuracy: 0.001)

        await manager.start(duration: 3600)
        model.phase = .running
        XCTAssertEqual(measuredRoot(model, manager: manager).width, idle, accuracy: 0.001)
        await manager.end(reason: .user)
    }
}
