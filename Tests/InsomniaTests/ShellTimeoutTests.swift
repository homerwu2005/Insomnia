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

    func testAQuickExitIsNotATimeout() async throws {
        let result = try await Shell.run("/bin/sh", ["-c", "exit 7"], timeout: 5)
        XCTAssertEqual(result.status, 7)
    }
}
