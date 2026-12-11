import XCTest
@testable import TsumugiRPC

final class ProtocolVersionTests: XCTestCase {
    func testProtocolVersionIsOne() {
        XCTAssertEqual(TsumugiRPC.protocolVersion, 1)
    }
}
