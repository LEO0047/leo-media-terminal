import XCTest
@testable import GetTheFile

final class BatchAdmissionTests: XCTestCase {
    func testBackgroundBatchFillsFiveDistinctSlotsAndStopsAtCapacity() {
        let cap = BatchAdmission.backgroundLimit(5)
        let allowed = (0...6).filter { BatchAdmission.canOpen(active: $0, limit: cap, paused: false,
                                                              resourcePressure: false, eligibleAt: .distantPast) }
        XCTAssertEqual(allowed, [0, 1, 2, 3, 4])
        XCTAssertEqual(BatchAdmission.backgroundLimit(3), 3)
        XCTAssertEqual(BatchAdmission.backgroundLimit(90), 5)
        XCTAssertEqual(BatchAdmission.backgroundLimit(0), 1)
    }

    func testAdmissionHoldsExistingRecordingsWhileUnderPressureOrVerifying() {
        XCTAssertFalse(BatchAdmission.canOpen(active: 2, limit: 5, paused: false, resourcePressure: true, eligibleAt: .distantPast))
        XCTAssertFalse(BatchAdmission.canOpen(active: 2, limit: 5, paused: true, resourcePressure: false, eligibleAt: .distantPast))
        XCTAssertFalse(BatchAdmission.canOpen(active: 2, limit: 5, paused: false, resourcePressure: false, eligibleAt: .distantFuture))
    }

    func testQueueLimitRespectsDesktopPreferenceAndHardCap() {
        XCTAssertEqual(BatchAdmission.backgroundLimit(5, requested: 2), 2)
        XCTAssertEqual(BatchAdmission.backgroundLimit(1, requested: 5), 1)
        XCTAssertEqual(BatchAdmission.backgroundLimit(8, requested: 9), 5)
        XCTAssertEqual(BatchAdmission.backgroundLimit(5, requested: 0), 1)
    }
}
