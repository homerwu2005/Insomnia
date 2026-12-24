import IOKit.pwr_mgt
import XCTest
@testable import Insomnia

/// Pure logic of the display and keyboard backlight layer. The private
/// frameworks themselves are never called from tests.
final class DisplayPowerTests: XCTestCase {
    func testBrightnessIsClampedToUnitRange() {
        XCTAssertEqual(DisplayPower.clamped(-0.5), 0)
        XCTAssertEqual(DisplayPower.clamped(0), 0)
        XCTAssertEqual(DisplayPower.clamped(0.3), 0.3)
        XCTAssertEqual(DisplayPower.clamped(1), 1)
        XCTAssertEqual(DisplayPower.clamped(1.5), 1)
    }

    /// With an external monitor in clamshell mode the main display is not
    /// the panel: the built-in one is chosen wherever it is in the list.
    func testBuiltInDisplayIsChosenOverMain() {
        let chosen = DisplayPower.builtInDisplay(among: [5, 7, 9], isBuiltIn: { $0 == 7 }, fallback: 5)
        XCTAssertEqual(chosen, 7)
    }

    func testMainDisplayIsTheFallbackWithoutABuiltInOne() {
        XCTAssertEqual(DisplayPower.builtInDisplay(among: [5, 9], isBuiltIn: { _ in false }, fallback: 5), 5)
        XCTAssertEqual(DisplayPower.builtInDisplay(among: [], isBuiltIn: { _ in true }, fallback: 3), 3)
    }

    func testBuiltInKeyboardsAreFilteredById() {
        XCTAssertEqual(DisplayPower.builtInKeyboards(among: [1, 2, 3], isBuiltIn: { $0 != 2 }), [1, 3])
        XCTAssertEqual(DisplayPower.builtInKeyboards(among: [1, 2], isBuiltIn: { _ in false }), [])
        XCTAssertEqual(DisplayPower.builtInKeyboards(among: [], isBuiltIn: { _ in true }), [])
    }

    /// The defaults SessionManager and LidActions fall back on never touch
    /// hardware: reading says "nothing to save", setting does nothing.
    func testNoopControlsSaveNothing() {
        XCTAssertThrowsError(try NoopDisplayDimmer().readBrightness())
        XCTAssertNoThrow(try NoopDisplayDimmer().setBrightness(0))
        XCTAssertNoThrow(try NoopDisplayDimmer().requestSleep())
        XCTAssertNil(try NoopKeyboardBacklight().readBrightness())
        XCTAssertNoThrow(try NoopKeyboardBacklight().setBrightness(0))
    }

    func testErrorDescriptionIsTheDetail() {
        XCTAssertEqual(DisplayPowerError(what: "DisplayServices.framework not found").localizedDescription, "DisplayServices.framework not found")
    }

    /// V3: more than 16 online displays must not hide the built-in panel
    /// behind a fixed-size buffer.
    func testOnlineDisplayListIsSizedFromTheCountBeyondSixteen() {
        let all: [CGDirectDisplayID] = (1...20).map { CGDirectDisplayID($0) }
        var largestBuffer = 0
        let got = DisplayPower.onlineDisplayIDs { maxCount, buffer, count in
            count.pointee = UInt32(all.count)
            if maxCount == 0 { return .success }
            largestBuffer = max(largestBuffer, Int(maxCount))
            guard let buffer else { return .failure }
            for (i, id) in all.prefix(Int(maxCount)).enumerated() { buffer[i] = id }
            return .success
        }
        XCTAssertEqual(got, all)
        XCTAssertEqual(largestBuffer, 20)
        XCTAssertEqual(DisplayPower.builtInDisplay(among: got ?? [], isBuiltIn: { $0 == 19 }, fallback: 1), 19)
    }

    /// A display appearing between the count query and the fill is picked up.
    func testOnlineDisplayListRetriesWhenTheCountGrows() {
        let calls = Locked(0)
        let got = DisplayPower.onlineDisplayIDs { maxCount, buffer, count in
            let call = calls.value
            calls.value += 1
            if maxCount == 0 {
                count.pointee = 2
                return .success
            }
            if call == 1 {
                count.pointee = 3
                return .success
            }
            let all: [CGDirectDisplayID] = [10, 11, 12]
            count.pointee = UInt32(all.count)
            guard let buffer else { return .failure }
            for (i, id) in all.prefix(Int(maxCount)).enumerated() { buffer[i] = id }
            return .success
        }
        XCTAssertEqual(got, [10, 11, 12])
        XCTAssertEqual(calls.value, 3)
    }

    func testOnlineDisplayListReturnsNilWhenTheCountCannotBeRead() {
        XCTAssertNil(DisplayPower.onlineDisplayIDs { _, _, _ in .failure })
        XCTAssertEqual(
            DisplayPower.onlineDisplayIDs { _, _, count in
                count.pointee = 0
                return .success
            },
            []
        )
    }

    /// L21: each wake replaces the previous assertion instead of leaking
    /// one, and the last one goes away with the dimmer.
    func testWakeReleasesThePreviousAssertionAndTheLastOneOnDeinit() {
        let declared = Locked<[IOPMAssertionID]>([])
        let released = Locked<[IOPMAssertionID]>([])
        let next = Locked<IOPMAssertionID>(100)
        var dimmer: DisplayServicesDimmer? = DisplayServicesDimmer(
            osMajorVersion: 26,
            declareWakeAssertion: { _ in
                let id = next.value
                next.value += 1
                declared.value.append(id)
                return id
            },
            releaseWakeAssertion: { released.value.append($0) }
        )
        dimmer?.wake()
        dimmer?.wake()
        dimmer?.wake()
        XCTAssertEqual(declared.value, [100, 101, 102])
        XCTAssertEqual(released.value, [100, 101])

        dimmer = nil
        XCTAssertEqual(released.value, [100, 101, 102])
    }

    /// A failed declaration leaves no assertion behind to release.
    func testAFailedWakeDeclarationReleasesNothing() {
        let declared = Locked(0)
        let released = Locked<[IOPMAssertionID]>([])
        var dimmer: DisplayServicesDimmer? = DisplayServicesDimmer(
            osMajorVersion: 26,
            declareWakeAssertion: { _ in
                declared.value += 1
                return nil
            },
            releaseWakeAssertion: { released.value.append($0) }
        )
        dimmer?.wake()
        dimmer?.wake()
        dimmer = nil
        XCTAssertEqual(declared.value, 2)
        XCTAssertEqual(released.value, [])
    }
}
