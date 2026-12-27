import SwiftUI

/// Everything drawn inside the status item: the eye alone. Its width never
/// changes, including in the Workday waiting state, so the controller writes
/// the item's length once on install. The only interactions are the
/// right-click menu and the double click handled by the controller.
struct StatusRootView: View {
    let manager: SessionManager
    let onTapIcon: () -> Void
    let onWidthChange: (CGFloat) -> Void
    /// VoiceOver's press on the eye, which has no mouse click. Nil sends it
    /// to `onTapIcon`.
    var onActivateIcon: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotionEnv

    private var reduceMotion: Bool { reduceMotionEnv || Motion.reduceMotion }
    private var isRunning: Bool { manager.sessionPhase == .running }
    /// The eye opens with a live session and closes when there is none.
    private var eyeOpen: Bool { isRunning }
    /// Workday is armed but no session is live yet. The eye stays closed;
    /// `EyeMarkView` draws a small hole inside it.
    private var workdayWaiting: Bool {
        manager.sessionPhase == .idle && Self.workdayWaiting(workdayModeEnabled: manager.workdayModeEnabled, isActive: isRunning)
    }

    /// The eye's size in the bar, in points.
    static let eyeSize: CGFloat = 17
    /// Space either side of the eye: the item's highlight sits this far
    /// outside it, as it does around the system's own icons.
    static let sidePadding: CGFloat = 2.5
    /// The item's width with the eye alone: the eye and its padding. Nothing
    /// in the view, including Workday's waiting mark, changes this.
    static let width: CGFloat = eyeSize + 2 * sidePadding

    /// Pure form of the Workday waiting condition, so it can be pinned
    /// without a manager. Waiting is only the armed-but-idle state: a live
    /// session keeps the normal open eye.
    static func workdayWaiting(workdayModeEnabled: Bool, isActive: Bool) -> Bool {
        workdayModeEnabled && !isActive
    }

    /// The eye's open state comes only from a live session. Static so it can
    /// be pinned without a view.
    static func eyeOpen(isRunning: Bool) -> Bool { isRunning }

    var body: some View {
        icon
            .padding(.horizontal, Self.sidePadding)
            .frame(height: NSStatusBar.system.thickness)
            .fixedSize()
            .contentShape(Rectangle())
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { width in
                onWidthChange(width)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A closed eye while idle and an open one while sleep is held. The eye
    /// carries a stable state for VoiceOver; the countdown is only in the
    /// right-click menu, so nothing ticks in the menu bar.
    private var icon: some View {
        EyeMarkView(
            isRunning: eyeOpen,
            reduceMotion: reduceMotion,
            size: Self.eyeSize,
            waiting: workdayWaiting
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTapIcon)
        .accessibilityAction { (onActivateIcon ?? onTapIcon)() }
        .accessibilityLabel("Insomnia")
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(eyeAccessibilityValue)
        .help(L10n.tr("Open Insomnia"))
    }

    private var eyeAccessibilityValue: String {
        Self.eyeAccessibilityValue(
            running: isRunning,
            style: manager.config.countdownStyle,
            // Only subscribe to the 1 Hz text when the chosen style actually
            // uses it. Time left stays in the right-click menu.
            endTime: manager.config.countdownStyle == .endTime ? manager.countdownText : ""
        )
    }

    /// A stable VoiceOver value: an end time does not tick, and a time left
    /// would go stale without a redraw, so the time left is left to the menu.
    static func eyeAccessibilityValue(running: Bool, style: CountdownStyle, endTime: String) -> String {
        guard running else { return L10n.tr("Inactive") }
        if style == .endTime, !endTime.isEmpty { return L10n.tr("Ends at %@", endTime) }
        return L10n.tr("Keeping awake")
    }
}
