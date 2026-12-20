import XCTest
@testable import Insomnia

final class MinimalConfigTests: XCTestCase {
    func testFreshAndOlderConfigsAlwaysUseCompact() throws {
        XCTAssertEqual(Config().menuBarMode, .compact)
        XCTAssertTrue(Config().compactMode)
        let old = try Store.makeDecoder().decode(Config.self, from: Data("{}".utf8))
        XCTAssertEqual(old.menuBarMode, .compact)
        XCTAssertTrue(old.compactMode)
    }

    /// Every style an older build could write, and any value this build
    /// does not know, reads as Compact and keeps the rest of the file.
    func testAnyOldOrUnknownStyleReadsAsCompactAndKeepsTheRestOfTheConfig() throws {
        for value in ["\"pills\"", "\"minimal\"", "\"popover\"", "\"standard\"", "\"menu\"", "\"\"", "7"] {
            let json = "{\"menuBarMode\": \(value), \"compactMode\": true, \"defaultPreset\": 900, \"hotspotSSID\": \"iPhone\"}"
            let config = try Store.makeDecoder().decode(Config.self, from: Data(json.utf8))
            XCTAssertEqual(config.menuBarMode, .compact, value)
            XCTAssertTrue(config.compactMode, value)
            XCTAssertEqual(config.defaultPreset, 900, value)
            XCTAssertEqual(config.hotspotSSID, "iPhone", value)
        }
    }

    func testCompactIsTheOnlyStoredStyle() throws {
        XCTAssertEqual(Config.MenuBarMode.compact.rawValue, "compact")
        XCTAssertEqual(Array(Config.MenuBarMode.allCases), [.compact])
        let config = try Store.makeDecoder().decode(Config.self, from: Data("{\"menuBarMode\": \"compact\"}".utf8))
        XCTAssertEqual(config.menuBarMode, .compact)
    }

    /// An older build's `compactMode` key is ignored; shared settings still
    /// load unchanged either way.
    func testLegacyCompactChoiceIsIgnoredWithoutChangingSessionSettings() throws {
        for oldChoice in [false, true] {
            let json = "{\"compactMode\": \(oldChoice), \"defaultPreset\": 900, \"maxDuration\": 86400, \"hotspotSSID\": \"iPhone\"}"
            let config = try Store.makeDecoder().decode(Config.self, from: Data(json.utf8))
            XCTAssertEqual(config.menuBarMode, .compact)
            XCTAssertTrue(config.compactMode)
            XCTAssertEqual(config.defaultPreset, 900)
            XCTAssertEqual(config.maxDuration, 86400)
            XCTAssertEqual(config.hotspotSSID, "iPhone")
        }
    }

    func testCompactRoundTripsWithTheSameSharedDurationAndOtherSettings() throws {
        var config = Config()
        config.menuBarMode = .compact
        config.defaultPreset = 95400 // 1d 2h 30m
        config.presets = [900, 3600]
        config.disableAppNapForAgents = true
        config.lidCloseDefaultsNotice = LidCloseDefaultsChange(turnedOffFreezeAll: true, turnedOnMute: false)
        let encoded = try Store.makeEncoder().encode(config)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["menuBarMode"] as? String, "compact")
        XCTAssertNil(json["compactMode"], "write only the current mode, not conflicting representations")
        XCTAssertEqual(try Store.makeDecoder().decode(Config.self, from: encoded), config)
    }

    /// The compatibility property can never replace the selected mode.
    func testCompactModeSetterCannotTurnCompactOff() {
        var config = Config()
        config.compactMode = false
        XCTAssertEqual(config.menuBarMode, .compact)
        XCTAssertTrue(config.compactMode)
        config.compactMode = true
        XCTAssertEqual(config.menuBarMode, .compact)
    }
}
