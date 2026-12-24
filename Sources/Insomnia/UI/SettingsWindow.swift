import AppKit
import SwiftUI

/// The settings window, owned by AppKit instead of SwiftUI's `Settings` scene.
///
/// `LSUIElement` apps have no app menu and, most of the time, no key window.
/// `NSApp.sendAction(Selector(("showSettingsWindow:")))` walks the responder
/// chain looking for whoever SwiftUI registered for that action and finds
/// nobody, so the scene never opens. (Quit works from the same menu because
/// `NSApplication.terminate` needs no responder chain at all.) Holding the
/// window ourselves removes the private selector and the guesswork.
@MainActor
final class SettingsWindow {
    private var window: NSWindow?
    private let content: () -> SettingsView

    init(content: @escaping () -> SettingsView) {
        self.content = content
    }

    /// Bring the window up, creating it the first time. An accessory app has
    /// to activate itself first or the window opens behind whatever is front.
    func show() {
        let window = window ?? make()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        if !window.isVisible, let form = window.contentView {
            // The form's full height, for the rows it shows now. AppKit
            // fits a resizable window to a shorter screen, and the form
            // scrolls the rest.
            window.setContentSize(form.fittingSize)
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
    }

    func make() -> NSWindow {
        let ref = WindowRef()
        let host = NSHostingController(rootView: SettingsHeightObserver(content: content()) { [ref] in
            // A language, Workday picker or notice change alters the form's
            // rows while the window is open. Refit on the next runloop turn,
            // outside SwiftUI's layout pass.
            DispatchQueue.main.async { [weak ref] in
                guard let window = ref?.window, window.isVisible,
                      let form = window.contentView else { return }
                window.setContentSize(form.fittingSize)
            }
        })
        let window = NSWindow(contentViewController: host)
        ref.window = window
        window.title = "Insomnia Settings"
        // Resizable only so it can fit the screen (the form fixes the
        // width). HIG Settings: minimize and zoom dimmed; the menu bar icon
        // reopens it.
        window.styleMask = [.titled, .closable, .resizable]
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        // Closing settings must not deallocate the window: the status item
        // keeps a reference and reopens the same one.
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        return window
    }
}

private final class WindowRef {
    weak var window: NSWindow?
}

/// Changes to the form's visible rows, carried up as a SwiftUI preference so
/// `SettingsWindow` can refit a visible window.
struct SettingsContentSignatureKey: PreferenceKey {
    static var defaultValue: String { "" }
    static func reduce(value: inout String, nextValue: () -> String) {
        value = nextValue()
    }
}

private struct SettingsHeightObserver<Content: View>: View {
    let content: Content
    let onContentChange: @MainActor () -> Void

    var body: some View {
        content.onPreferenceChange(SettingsContentSignatureKey.self) { _ in
            onContentChange()
        }
    }
}
