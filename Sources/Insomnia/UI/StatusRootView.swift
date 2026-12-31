import SwiftUI

/// The status item's hit target and VoiceOver surface. The eye itself is
/// drawn into `NSStatusBarButton.image` as a template image by
/// `StatusItemController`, so macOS applies its own light/dark appearance and
/// per-display focus dimming to each menu bar independently. SwiftUI here
/// only carries clicks, right-click routing and accessibility.
struct StatusRootView: View {
    let manager: SessionManager
    let onTapIcon: () -> Void
    let onWidthChange: (CGFloat) -> Void
    /// VoiceOver's press on the eye, which has no mouse click. Nil sends it
    /// to `onTapIcon`.
    var onActivateIcon: (() -> Void)? = nil

    /// The eye's size in the bar, in points.
    static let eyeSize: CGFloat = 17
    /// Space either side of the eye: the item's highlight sits this far
    /// outside it, as it does around the system's own icons.
    static let sidePadding: CGFloat = 2.5
    /// The item's width with the eye alone: the eye and its padding. Nothing
    /// in the view changes this.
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

    private var icon: some View {
        Color.clear
            .frame(width: Self.eyeSize, height: Self.eyeSize)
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
            running: manager.sessionPhase == .running,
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
