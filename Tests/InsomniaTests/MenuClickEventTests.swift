import AppKit
import XCTest
@testable import Insomnia

/// Compact click delivery: right clicks and Control-clicks open the
/// contextual menu only, Option-click opens the dropdown, and a plain click
/// starts the default length when that setting is on. The host keeps a
/// click's keys until the eye's tap, including a macOS 27 click whose flags
/// were lost by the time it was handled.
@MainActor
final class MenuClickEventTests: XCTestCase {
    private final class Counts {
        var menus = 0
        var held: NSEvent.ModifierFlags = []
    }

    @MainActor
    private struct Rig {
        let h: Harness
        let manager: SessionManager
        let controller: StatusItemController
        let window: NSWindow
        let host: StatusHostingView
        let counts: Counts

        var middle: NSPoint { NSPoint(x: window.frame.width / 2, y: window.frame.height / 2) }

        func tearDown() {
            window.orderOut(nil)
            controller.closeCompactDropdown(returnFocus: false)
            h.home.destroy()
        }
    }

    private func makeRig(osMajorVersion: Int = 26, oneClick: Bool = true) async -> Rig {
        _ = NSApplication.shared
        let h = Harness()
        let manager = h.makeManager()
        manager.config.oneClickStart = oneClick
        manager.config.doubleClickToggles = false
        let counts = Counts()
        var presentation = TestUIPresentation.value
        presentation.popUpMenu = { _, _, _ in counts.menus += 1 }
        let controller = StatusItemController(
            manager: manager, status: PlaceholderStatus(), showSettings: {},
            heldModifiers: { counts.held },
            makeStatusItem: TestStatusItem.make,
            configureStatusItem: TestStatusItem.configure,
            defaults: TestStatusItem.defaults,
            presentation: presentation
        )
        let host = controller.nativeStatusItem.button!.subviews.compactMap { $0 as? StatusHostingView }.first!
        host.removeFromSuperview()
        host.osMajorVersion = osMajorVersion
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.pointerInWindow = { _ in NSPoint(x: size.width / 2, y: size.height / 2) }
        host.buttonIsDown = { false }
        host.heldModifiers = { counts.held }
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: size.width, height: size.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        try? await Task.sleep(for: .milliseconds(100))
        return Rig(h: h, manager: manager, controller: controller, window: window, host: host, counts: counts)
    }

    private func post(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = [],
                      age: TimeInterval = 0, at point: NSPoint? = nil, _ rig: Rig) {
        let event = NSEvent.mouseEvent(
            with: type, location: point ?? rig.middle, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime - age,
            windowNumber: rig.window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
        )!
        NSApp.sendEvent(event)
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testRightAndControlClicksOnlyOpenTheMenu() async {
        for os in [26, 27] {
            let rig = await makeRig(osMajorVersion: os)
            post(.rightMouseDown, at: rig.middle, rig)
            post(.rightMouseUp, at: rig.middle, rig)
            post(.leftMouseDown, modifiers: .control, at: rig.middle, rig)
            post(.leftMouseUp, modifiers: .control, at: rig.middle, rig)
            XCTAssertEqual(rig.counts.menus, 2, "macOS \(os)")
            XCTAssertFalse(rig.controller.compactModel.isPresented, "macOS \(os)")
            XCTAssertNil(rig.controller.sessionRequest, "macOS \(os)")
            rig.tearDown()
        }
    }

    func testOptionClickOpensTheDropdownAndStartsNothing() async {
        for os in [26, 27] {
            let rig = await makeRig(osMajorVersion: os)
            post(.leftMouseDown, modifiers: .option, at: rig.middle, rig)
            post(.leftMouseUp, modifiers: .option, at: rig.middle, rig)
            XCTAssertTrue(rig.controller.compactModel.isPresented, "macOS \(os)")
            XCTAssertNil(rig.controller.sessionRequest, "macOS \(os)")
            XCTAssertEqual(rig.counts.menus, 0, "macOS \(os)")
            rig.tearDown()
        }
    }

    func testPlainClickStartsTheDefaultLengthWithOneClickStartOn() async {
        let rig = await makeRig()
        post(.leftMouseDown, at: rig.middle, rig)
        post(.leftMouseUp, at: rig.middle, rig)
        let started = await eventually { rig.manager.isActive }
        XCTAssertTrue(started)
        XCTAssertFalse(rig.controller.compactModel.isPresented)
        await rig.manager.end(reason: .user)
        rig.tearDown()
    }

    /// On macOS 27 the status item's event can arrive with no flags after a
    /// stall, by which time Option is up. The host counts that as an
    /// Option-click: the controls open, and the default length is not asked
    /// for.
    func testAClickHandledLateOnMacOS27OpensTheDropdown() async {
        let rig = await makeRig(osMajorVersion: 27)
        post(.leftMouseDown, age: 0.2, at: rig.middle, rig)
        post(.leftMouseUp, age: 0.2, at: rig.middle, rig)
        let opened = await eventually { rig.controller.compactModel.isPresented }
        XCTAssertTrue(opened)
        XCTAssertNil(rig.controller.sessionRequest)
        rig.tearDown()
    }

}
