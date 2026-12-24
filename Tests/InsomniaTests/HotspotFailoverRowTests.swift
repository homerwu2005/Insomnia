import XCTest
@testable import Insomnia
import Security

/// The hotspot password check behind the status warning: prompt-free reads
/// that only answer for the hotspot configured now.
@MainActor
final class HotspotFailoverRowTests: XCTestCase {
    private func reading(_ ssid: String = "Phone", saved: Bool = true, notice: String? = nil) -> HotspotPasswordCheck.Reading {
        .init(ssid: ssid, saved: saved, notice: notice)
    }

    func testTheCheckReadsWithoutAPromptAndOnlyAnswersForItsSSID() async {
        let check = HotspotPasswordCheck()
        await check.refresh(ssid: " Phone ", peek: { "secret" })
        XCTAssertEqual(check.reading(for: "Phone"), reading())
        XCTAssertNil(check.reading(for: "Other"))

        await check.refresh(ssid: "Phone", peek: { nil })
        XCTAssertEqual(check.reading(for: "Phone"), reading(saved: false))

        await check.refresh(ssid: "Phone", peek: { throw KeychainError(status: errSecAuthFailed) })
        XCTAssertEqual(check.reading(for: "Phone"), reading(saved: false, notice: HotspotPasswordProblem.unreadable.settingsNotice))
    }

    /// The right-click menu shows the hotspot password warning only while
    /// the report is about the configured SSID.
    func testTheMenuShowsTheHotspotWarningOnlyForTheConfiguredSSID() {
        let h = Harness()
        defer { h.home.destroy() }
        let manager = h.makeManager()
        manager.config.hotspotSSID = "Phone"
        let status = RecordingStatusSource()
        func warnings() -> [String] {
            StatusItemController.menuItems(manager: manager, status: status)
                .filter { $0.kind == .warning && $0.title.contains("Hotspot password") }
                .map(\.title)
        }

        XCTAssertEqual(warnings(), [])
        status.hotspotPasswordReport = HotspotPasswordReport(ssid: "Phone", problem: .missing)
        XCTAssertEqual(warnings(), ["\u{26A0} \(HotspotPasswordProblem.missing.menuLine)"])
        manager.config.hotspotSSID = "Other Phone"
        XCTAssertEqual(warnings(), [])
    }
}
