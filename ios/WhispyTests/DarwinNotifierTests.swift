import XCTest
@testable import Whispy

final class DarwinNotifierTests: XCTestCase {
    func testAllNotificationNamesAreUniqueAndNamespaced() {
        let names = DarwinNotificationName.allCases.map(\.rawValue)
        XCTAssertEqual(Set(names).count, names.count)
        for name in names {
            XCTAssertTrue(name.hasPrefix("com.whispy."), "Unexpected notification name: \(name)")
        }

        XCTAssertEqual(DarwinNotificationName.cmdStart.rawValue, "com.whispy.cmd.start")
        XCTAssertEqual(DarwinNotificationName.cmdStop.rawValue, "com.whispy.cmd.stop")
        XCTAssertEqual(DarwinNotificationName.cmdCancel.rawValue, "com.whispy.cmd.cancel")
        XCTAssertEqual(DarwinNotificationName.cmdPing.rawValue, "com.whispy.cmd.ping")
        XCTAssertEqual(DarwinNotificationName.stateChanged.rawValue, "com.whispy.state.changed")
        XCTAssertEqual(DarwinNotificationName.transcriptChanged.rawValue, "com.whispy.transcript.changed")
        XCTAssertEqual(DarwinNotificationName.hostPong.rawValue, "com.whispy.host.pong")
    }

    func testPostDeliversToObserverAndInvalidateStopsDelivery() {
        let receivedExpectation = expectation(description: "Darwin notification received")
        var receivedCount = 0

        let token = DarwinNotifier.observe(.hostPong) {
            receivedCount += 1
            if receivedCount == 1 {
                receivedExpectation.fulfill()
            }
        }

        DarwinNotifier.post(.hostPong)
        wait(for: [receivedExpectation], timeout: 2.0)
        XCTAssertEqual(receivedCount, 1)

        token.invalidate()
        DarwinNotifier.post(.hostPong)

        let settleExpectation = expectation(description: "No delivery after invalidate")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            settleExpectation.fulfill()
        }
        wait(for: [settleExpectation], timeout: 1.0)
        XCTAssertEqual(receivedCount, 1)
    }

    func testInvalidateSuppressesAlreadyQueuedDelivery() {
        var receivedCount = 0
        let token = DarwinNotifier.observe(.cmdPing) {
            receivedCount += 1
        }

        // Post and immediately invalidate before main queue drains.
        DarwinNotifier.post(.cmdPing)
        token.invalidate()

        let settleExpectation = expectation(description: "Main queue drained")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            settleExpectation.fulfill()
        }
        wait(for: [settleExpectation], timeout: 1.0)
        XCTAssertEqual(receivedCount, 0)
    }
}
