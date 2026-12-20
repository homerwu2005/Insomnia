import AppKit
import SwiftUI

/// AppKit owns pointer delivery inside the compact panel's native window.
/// A transparent hit area avoids relying on SwiftUI gesture recognition in
/// a panel that shares the status item's controls, while the outer SwiftUI
/// view owns accessibility.
struct StatusItemPressArea: NSViewRepresentable {
    let isEnabled: Bool
    let sessionActive: Bool
    let onTap: () -> Void
    let onHold: () -> Void
    let onPressedChange: (Bool) -> Void
    /// Whether the left button is physically down, and where the pointer is
    /// in screen points. Read again when a hold completes.
    var isPressed: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }

    func makeNSView(context: Context) -> StatusItemPressView {
        StatusItemPressView()
    }

    func updateNSView(_ view: StatusItemPressView, context: Context) {
        view.update(
            isEnabled: isEnabled, sessionActive: sessionActive,
            onTap: onTap, onHold: onHold, onPressedChange: onPressedChange,
            isPressed: isPressed, pointer: pointer
        )
    }

    static func dismantleNSView(_ view: StatusItemPressView, coordinator: ()) {
        view.stopTracking()
    }
}

/// The native hit area behind the hold-to-end ring. One physical press
/// produces at most one command; the small state machine below is shared
/// with tests so a release delayed beyond the hold threshold is predictable.
@MainActor
final class StatusItemPressView: NSView {
    private var isEnabled = false
    private var sessionActive = false
    private var onTap: () -> Void = {}
    private var onHold: () -> Void = {}
    private var onPressedChange: (Bool) -> Void = { _ in }
    private var isPressed: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    private var pointer: () -> CGPoint = { NSEvent.mouseLocation }
    private var press = StatusItemPress()
    private var initialLocation: CGPoint = .zero
    /// The pointer in screen points when the press began.
    private var startPointer: CGPoint = .zero
    /// The distance `StatusItemPress.move` cancels at.
    private let cancelDistance: CGFloat = 12
    /// Read once more in `deinit`, which does not run on the main actor;
    /// cancelling a task is safe from any thread.
    nonisolated(unsafe) private var holdTask: Task<Void, Never>?
    private let holdDuration: TimeInterval
    private let clock: () -> TimeInterval

    init(holdDuration: TimeInterval = Motion.holdDuration,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.holdDuration = holdDuration
        self.clock = clock
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { return nil }

    deinit { holdTask?.cancel() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func update(isEnabled: Bool, sessionActive: Bool,
                onTap: @escaping () -> Void, onHold: @escaping () -> Void,
                onPressedChange: @escaping (Bool) -> Void,
                isPressed: @escaping () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 },
                pointer: @escaping () -> CGPoint = { NSEvent.mouseLocation }) {
        let shouldCancel = !isEnabled || self.sessionActive != sessionActive
        self.isEnabled = isEnabled
        self.sessionActive = sessionActive
        self.onTap = onTap
        self.onHold = onHold
        self.onPressedChange = onPressedChange
        self.isPressed = isPressed
        self.pointer = pointer
        if shouldCancel {
            press.cancel()
            cancelHoldTask()
            // updateNSView runs during SwiftUI reconciliation. Publish its
            // visual feedback on the next turn, not from inside that update.
            reportPressedLater()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            stopTracking()
            nextResponder?.mouseDown(with: event)
            return
        }
        guard isEnabled else { return }
        // A new press means the last one ended, even if its release never
        // came: on macOS 27 a release held back for the poll is dropped when
        // the next press arrives. A stale press would swallow this one.
        if press.isPressed {
            cancelHoldTask()
            press = StatusItemPress()
        }
        initialLocation = convert(event.locationInWindow, from: nil)
        startPointer = pointer()
        press.begin(at: clock(), sessionActive: sessionActive)
        press.move(to: initialLocation, translation: .zero)
        reportPressed()
        guard !press.isCancelled else { return }
        cancelHoldTask()
        holdTask = Task { @MainActor [weak self] in
            guard let duration = self?.holdDuration else { return }
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled, let self else { return }
            guard isEnabled, !NSEvent.modifierFlags.contains(.control), isStillHeld() else {
                cancelPress()
                return
            }
            let action = press.holdElapsed(sessionActive: sessionActive)
            holdTask = nil
            perform(action)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isEnabled, !event.modifierFlags.contains(.control) else {
            cancelPress()
            return
        }
        movePress(with: event)
        if press.isCancelled { cancelHoldTask() }
        reportPressed()
    }

    override func mouseUp(with event: NSEvent) {
        movePress(with: event)
        cancelHoldTask()
        let action = press.release(at: clock(), sessionActive: sessionActive, holdDuration: holdDuration)
        reportPressed()
        guard isEnabled, !event.modifierFlags.contains(.control) else { return }
        perform(action)
    }

    override func rightMouseDown(with event: NSEvent) {
        stopTracking()
        nextResponder?.rightMouseDown(with: event)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { stopTracking() }
        super.viewWillMove(toWindow: newWindow)
    }

    func stopTracking() {
        cancelHoldTask()
        press = StatusItemPress()
        reportPressedLater()
    }

    /// The last check before a hold ends a session. On macOS 27 the release
    /// and drags reach this view from a poll, so a release or a slide just
    /// before the deadline may not have arrived yet: read the button and the
    /// pointer. A hold that fails it ends nothing, and its release adds no time.
    private func isStillHeld() -> Bool {
        let now = pointer()
        return isPressed() && hypot(now.x - startPointer.x, now.y - startPointer.y) <= cancelDistance
    }

    private func movePress(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        press.move(to: location, translation: CGSize(
            width: location.x - initialLocation.x, height: location.y - initialLocation.y
        ))
    }

    private func perform(_ action: StatusItemPress.Action) {
        switch action {
        case .none: break
        case .tap: onTap()
        case .end: onHold()
        }
    }

    private func cancelPress() {
        press.cancel()
        cancelHoldTask()
        reportPressed()
    }

    private func cancelHoldTask() {
        holdTask?.cancel()
        holdTask = nil
    }

    private func reportPressed() { onPressedChange(press.isPressed && !press.isCancelled) }

    private func reportPressedLater() {
        Task { @MainActor [weak self] in self?.reportPressed() }
    }
}

/// One physical press produces at most one command. Keeping this small
/// state machine separate also lets tests cover a release delayed beyond
/// the hold threshold without relying on real-time gesture scheduling.
struct StatusItemPress {
    enum Action: Equatable { case none, tap, end }

    private(set) var isPressed = false
    private(set) var isCancelled = false
    private var beganAt: TimeInterval = 0
    private var beganActive = false
    private var completedHold = false

    mutating func begin(at time: TimeInterval, sessionActive: Bool) {
        guard !isPressed else { return }
        isPressed = true
        isCancelled = false
        beganAt = time
        beganActive = sessionActive
        completedHold = false
    }

    mutating func move(to location: CGPoint, translation: CGSize) {
        guard isPressed else { return }
        if location.x < 0 || location.x > 20 || location.y < 0 || location.y > 20 ||
            hypot(translation.width, translation.height) > 12 {
            cancel()
        }
    }

    mutating func cancel() {
        // Keep the press claimed until mouse-up; dragging back in, or an
        // operation finishing while the pointer stays down, cannot rearm it.
        if isPressed { isCancelled = true }
    }

    mutating func holdElapsed(sessionActive: Bool) -> Action {
        guard isPressed, !isCancelled, !completedHold else { return .none }
        completedHold = true
        return beganActive && sessionActive ? .end : .none
    }

    mutating func release(at time: TimeInterval, sessionActive: Bool, holdDuration: TimeInterval) -> Action {
        defer { self = StatusItemPress() }
        guard isPressed, !isCancelled, !completedHold, beganActive == sessionActive else { return .none }
        if time - beganAt >= holdDuration { return .none }
        return .tap
    }
}
