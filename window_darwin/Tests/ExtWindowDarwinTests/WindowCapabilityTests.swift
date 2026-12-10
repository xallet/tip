import XCTest
@testable import ExtWindowDarwin

final class WindowCapabilityTests: XCTestCase {
    private typealias Features = WindowDescription.Features

    func testMissingWindowScopeBridgeIsUnsupportedEvenWithGrants() {
        let features = Features(capture: .available, windowScopeAvailable: false,
                                accessibilityGranted: true, eventPostingGranted: true)
        XCTAssertEqual(features.capture, .available)
        XCTAssertEqual(features.pointer, .unsupported)
        XCTAssertEqual(features.accessibility, .unsupported)
        XCTAssertEqual(features.keyboard, .unsupported)
    }

    func testWindowScopeAvailabilityFollowsTheRelevantGrants() {
        let cases: [(ax: Bool, posting: Bool, pointer: Features.Availability, accessibility: Features.Availability)] = [
            (false, false, .denied, .denied),
            (false, true, .denied, .denied),
            (true, false, .denied, .available),
            (true, true, .available, .available),
        ]
        for entry in cases {
            let features = Features(capture: .denied, windowScopeAvailable: true,
                                    accessibilityGranted: entry.ax, eventPostingGranted: entry.posting)
            XCTAssertEqual(features.pointer, entry.pointer)
            XCTAssertEqual(features.accessibility, entry.accessibility)
            XCTAssertEqual(features.capture, .denied)
            XCTAssertEqual(features.keyboard, .unsupported)
        }
    }
}
