import Dispatch
import ExtSystem
import XCTest
@testable import ExtWindowDarwin

final class WindowRequestDeadlineTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)

    func testElapsedPreparationConsumesTheOriginalBudget() throws {
        let deadline = WindowRequestDeadline(start: start, seconds: 0.2)
        XCTAssertEqual(try deadline.remaining(at: start + .milliseconds(50)), 0.15, accuracy: 0.000_001)
        XCTAssertEqual(try deadline.remaining(at: start + .milliseconds(175)), 0.025, accuracy: 0.000_001)
    }

    func testCompletionAtTheDeadlineIsRejected() throws {
        let deadline = WindowRequestDeadline(start: start, seconds: 0.2)
        XCTAssertNoThrow(try deadline.remaining(at: start + .milliseconds(199)))
        XCTAssertThrowsError(try deadline.remaining(at: deadline.end)) { error in
            XCTAssertEqual(error as? SurfaceControlError, .timeout)
        }
    }

    func testCancellationIsRejectedWhileTimeRemains() async {
        let time = start
        let deadline = WindowRequestDeadline(start: time, seconds: 0.2)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return Result { try deadline.remaining(at: time) }
        }
        let result = await task.value
        XCTAssertThrowsError(try result.get()) { error in
            XCTAssertEqual(error as? SurfaceControlError, .canceled)
        }
    }
}
