import SwiftUI

/// Everything drawn inside the status item: the Compact eye alone.
///
/// The time entry, countdown and end ring live in the Compact dropdown, so
/// this view's layout never changes width. It reports its width once on
/// install; the controller writes the status item's length from that report.
/// The eye still handles taps, VoiceOver's press and the Workday waiting
/// mark, without taking any extra space.
struct StatusRootView: View {
    let model: MenuBarModel
    let manager: SessionManager
    let onTapIcon: () -> Void
    let onWidthChange: (CGFloat) -> Void
    /// VoiceOver's press on the eye, which has no mouse click. Nil sends it
    /// to `onTapIcon`.
    var onActivateIcon: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotionEnv

    private var reduceMotion: Bool { reduceMotionEnv || Motion.reduceMotion }
    private var isRunning: Bool { manager.isActive }
    /// The eye opens the moment a start is asked for, not when the manager
    /// confirms it; a refused start closes it again.
    private var eyeOpen: Bool { isRunning || model.phase == .starting }
    /// Workday is armed but no session is live yet. The eye stays closed;
    /// `EyeMarkView` draws a small hole inside it.
    private var workdayWaiting: Bool {
        Self.workdayWaiting(
            workdayModeEnabled: manager.workdayModeEnabled,
            isActive: isRunning,
            phase: model.phase
        )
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
    static func workdayWaiting(
        workdayModeEnabled: Bool,
        isActive: Bool,
        phase: MenuBarModel.Phase
    ) -> Bool {
        workdayModeEnabled && !isActive && phase == .idle
    }

    /// The eye opens the moment a start is asked for, not when the manager
    /// confirms it: the blink is the first thing that answers the click.
    /// Static so it can be pinned without a view.
    static func eyeOpen(isRunning: Bool, phase: MenuBarModel.Phase) -> Bool {
        isRunning || phase == .starting
    }

    /// What the countdown reads while a start is pending and a confirmed
    /// session's live text. Compact shows it in the dropdown, but the same
    /// precedence is shared with that panel and pinned by tests.
    static func countdownText(pending: String?, live: String, phase: MenuBarModel.Phase) -> String {
        if let pending { return pending }
        if !live.isEmpty { return live }
        return phase == .starting ? MenuBarModel.startingText : ""
    }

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

    /// A closed eye while idle and an open one while sleep is held. With no
    /// countdown beside it, the eye carries the time left for VoiceOver from
    /// the minute-granularity text, so the bar is not redrawn every second.
    private var icon: some View {
        EyeMarkView(
            isRunning: eyeOpen,
            reduceMotion: reduceMotion,
            size: Self.eyeSize,
            waiting: workdayWaiting
        )
        .contentShape(Rectangle())
        .phaseAnimator([CGFloat(1), reduceMotion ? 1 : 0.86, 1], trigger: model.iconBounce) { content, scale in
            content.scaleEffect(scale)
        } animation: { _ in
            Motion.snappy(reduceMotion: reduceMotion)
        }
        .onTapGesture(perform: onTapIcon)
        .accessibilityAction { (onActivateIcon ?? onTapIcon)() }
        .accessibilityLabel("Insomnia")
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(eyeAccessibilityValue)
        .help("Open Insomnia")
    }

    /// Compact has no countdown in the bar; the dropdown owns it. VoiceOver
    /// still gets a stable state, using the end time when that is the chosen
    /// style so nothing ticks in the menu bar.
    private var eyeAccessibilityValue: String {
        let time = Self.eyeAccessibilityValue(
            showsCountdown: false,
            running: isRunning,
            style: manager.config.countdownStyle,
            remaining: manager.remainingText,
            endTime: manager.countdownText
        )
        if !time.isEmpty { return time }
        return isRunning ? "Keeping awake" : (model.phase == .starting ? "Starting" : "Inactive")
    }

    /// What VoiceOver reads on the eye when the bar shows no countdown.
    /// With the end time nothing ticks, so a time left would go stale; the
    /// end time stays right without a redraw. Static so it can be pinned
    /// without a view.
    static func eyeAccessibilityValue(
        showsCountdown: Bool,
        running: Bool,
        style: CountdownStyle,
        remaining: String,
        endTime: String
    ) -> String {
        guard !showsCountdown, running, !remaining.isEmpty else { return "" }
        if style == .endTime, !endTime.isEmpty { return "Ends at \(endTime)" }
        return StatusMenu.remainingLine(remaining)
    }
}
