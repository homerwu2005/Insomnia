import Foundation
import XCTest
@testable import Insomnia

/// `Shell.run(timeout:)` classifies a timeout by the deadline it enforced,
/// not by how the child happened to exit.
final class ShellTimeoutTests: XCTestCase {
    func testADeadlineIsReportedEvenWhenTheChildTrapsTermAndExitsZero() async {
        do {
            _ = try await Shell.run(
                "/bin/sh",
                ["-c", "trap 'exit 0' TERM; while :; do /bin/sleep 0.05; done"],
                timeout: 0.4
            )
            XCTFail("expected a timeout error")
        } catch let error as ShellTimeoutError {
            XCTAssertTrue(error.localizedDescription.contains("did not finish"), error.localizedDescription)
        } catch {
            XCTFail("expected a timeout error, got \(error)")
        }
    }

    func testASignalDeathBeforeTheDeadlineIsNotReportedAsATimeout() async {
        do {
            let result = try await Shell.run("/bin/sh", ["-c", "kill -ABRT $$"], timeout: 5)
            XCTAssertNotEqual(result.status, 0)
        } catch is ShellTimeoutError {
            XCTFail("an early signal death is not a timeout")
        } catch {
            XCTFail("unexpected launch error: \(error)")
        }
    }

    func testInheritedOutputCannotOutliveTheDeadline() async {
        let start = ContinuousClock.now
        do {
            _ = try await Shell.run("/bin/sh", ["-c", "/bin/sleep 3 & exit 0"], timeout: 0.3)
            XCTFail("inherited pipes must time out")
        } catch ShellTimeoutError.timedOut {
            XCTAssertLessThan(start.duration(to: .now), .seconds(2))
        } catch { XCTFail("\(error)") }
    }

    func testStreamsAreDrainedSeparatelyAfterOneCloses() async throws {
        let result = try await Shell.run("/bin/sh", ["-c", "echo done; exec 1>&-; /usr/bin/head -c 120000 /dev/zero >&2"], timeout: 5)
        XCTAssertEqual(result.stdout, "done\n")
        XCTAssertEqual(result.stderr.utf8.count, 120000)
        XCTAssertEqual(result.status, 0)
    }

    func testOutputBudgetIsSharedAcrossPipes() async {
        do {
            _ = try await Shell.run("/bin/sh", ["-c", "/usr/bin/head -c 700000 /dev/zero; /usr/bin/head -c 700000 /dev/zero >&2"], timeout: 5)
            XCTFail("expected output limit")
        } catch ShellTimeoutError.outputTooLarge {
        } catch { XCTFail("\(error)") }
    }

    func testClosedPipesStillWaitForExitUnderDeadline() async {
        do {
            _ = try await Shell.run("/bin/sh", ["-c", "exec >/dev/null 2>&1; exec /bin/sleep 3"], timeout: 0.3)
            XCTFail("child is still alive")
        } catch ShellTimeoutError.timedOut {
        } catch { XCTFail("\(error)") }
    }

    func testAQuickExitIsNotATimeout() async throws {
        let result = try await Shell.run("/bin/sh", ["-c", "exit 7"], timeout: 5)
        XCTAssertEqual(result.status, 7)
    }
}
