import Foundation
import XCTest
@testable import TsumugiCore

final class TimeoutTests: XCTestCase {
    func testFastOperationReturnsValue() async {
        let value = await withTimeout(seconds: 1) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testTimeoutDoesNotWaitForNonCooperativeWork() async {
        let start = Date()
        let value = await withTimeout(seconds: 0.05) {
            // Deliberately ignore cancellation: the helper must still return.
            let until = Date().addingTimeInterval(0.3)
            while Date() < until {}
            return 9
        }
        XCTAssertNil(value)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
    }
}
