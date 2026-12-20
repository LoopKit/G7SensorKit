//
//  G7SensorKitTests.swift
//  G7SensorKitTests
//
//  Created by Pete Schwamb on 11/11/22.
//

import XCTest
@testable import G7SensorKit

class G7SensorKitTests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    func testExample() throws {
        // This is an example of a functional test case.
        // Use XCTAssert and related functions to verify your tests produce the correct results.
        // Any test you write for XCTest can be annotated as throws and async.
        // Mark your test throws to produce an unexpected failure when your test encounters an uncaught error.
        // Mark your test async to allow awaiting for asynchronous code to complete. Check the results with assertions afterwards.
    }

    func testPerformanceExample() throws {
        // This is an example of a performance test case.
        self.measure {
            // Put the code you want to measure the time of here.
        }
    }

}

class QueueActivityTests: XCTestCase {

    func testOutermostBlockIsTrackedAndReported() {
        let activity = QueueActivity("test queue", slowAfter: 0)
        var reports: [String] = []
        activity.onSlow { reports.append($0) }

        XCTAssertEqual(activity.summary, "test queue: idle")
        let outer = activity.begin("outer")
        let inner = activity.begin("inner")
        XCTAssertTrue(activity.summary.hasPrefix("test queue: in outer since "))
        inner()
        XCTAssertTrue(reports.isEmpty)
        outer()
        XCTAssertEqual(activity.summary, "test queue: idle")
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports[0].hasPrefix("test queue held by outer for "))
    }

    func testFastBlockIsNotReported() {
        let activity = QueueActivity("test queue", slowAfter: 60)
        var reports: [String] = []
        activity.onSlow { reports.append($0) }
        activity.begin("quick")()
        XCTAssertTrue(reports.isEmpty)
    }

    func testDelayNotedOnlyWhenLate() {
        let queuedAt = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(G7Sensor.noteDelay("line", queuedAt: queuedAt, now: queuedAt.addingTimeInterval(1)), "line")
        XCTAssertEqual(G7Sensor.noteDelay("line", queuedAt: queuedAt, now: queuedAt.addingTimeInterval(27_547)),
                       "line [queued 1970-01-12 13:46:40 +0000, 27547.0 s earlier]")
    }
}
