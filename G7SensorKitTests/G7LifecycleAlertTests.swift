//
//  G7LifecycleAlertTests.swift
//  G7SensorKitTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import CoreBluetooth
import LoopKit
@testable import G7SensorKit

private class TestBluetoothManager: G7BluetoothManager {
    override func makeCentralManager(queue: DispatchQueue) -> CBCentralManager {
        return CBCentralManager(delegate: self, queue: queue)
    }
}

/// Records what the manager asks Loop to do with alerts. Main-actor bound,
/// like the issuing calls themselves.
@MainActor
private final class RecordingDelegate: CGMManagerDelegate {
    var issued: [Alert] = []
    var retracted: [Alert.Identifier] = []
    /// Ordered record of what happened, for ordering assertions.
    var events: [String] = []

    func issueAlert(_ alert: Alert) async {
        issued.append(alert)
        events.append("issue:" + alert.identifier.alertIdentifier)
    }

    func retractAlert(identifier: Alert.Identifier) async {
        retracted.append(identifier)
        events.append("retract:" + identifier.alertIdentifier)
    }

    func cgmManagerWantsDeletion(_ manager: CGMManager) async {
        events.append("delete")
    }

    nonisolated func doesIssuedAlertExist(identifier: Alert.Identifier) async throws -> Bool { false }
    nonisolated func lookupAllUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }
    nonisolated func lookupAllUnacknowledgedUnretracted(managerIdentifier: String) async throws -> [PersistedAlert] { [] }
    nonisolated func recordRetractedAlert(_ alert: Alert, at date: Date) async throws {}
    nonisolated func deviceManager(_ manager: DeviceManager, logEventForDeviceIdentifier deviceIdentifier: String?, type: DeviceLogEntryType, message: String, completion: ((Error?) -> Void)?) {}
    nonisolated func cgmManager(_ manager: CGMManager, didUpdate status: CGMManagerStatus) {}
    nonisolated func startDateToFilterNewData(for manager: CGMManager) -> Date? { nil }
    nonisolated func cgmManager(_ manager: CGMManager, hasNew readingResult: CGMReadingResult) {}
    var cgmEvents: [PersistedCgmEvent] = []
    func cgmManager(_ manager: CGMManager, hasNew events: [PersistedCgmEvent]) async {
        cgmEvents.append(contentsOf: events)
    }
    nonisolated func cgmManagerDidUpdateState(_ manager: CGMManager) {}
    nonisolated func credentialStoragePrefix(for manager: CGMManager) -> String { "test" }
}

class G7LifecycleAlertScheduleTests: XCTestCase {

    private let day = TimeInterval(hours: 24)

    func testFreshSensorSchedulesEverything() {
        let now = Date()
        let expires = now.addingTimeInterval(10 * day)
        let ends = expires.addingTimeInterval(12 * 3600)
        let delays = G7LifecycleAlertSchedule.delays(sensorExpiresAt: expires, sensorEndsAt: ends, now: now)

        XCTAssertEqual(delays[.sensorExpiringSoon] ?? -1, 9 * day, accuracy: 1)
        XCTAssertEqual(delays[.sensorExpiringImminently] ?? -1, 10 * day - 2 * 3600, accuracy: 1)
        XCTAssertEqual(delays[.sensorExpired] ?? -1, 10 * day, accuracy: 1)
        XCTAssertEqual(delays[.sessionEnded] ?? -1, 10 * day + 12 * 3600, accuracy: 1)
    }

    /// Adopting a sensor that is already most of the way through its
    /// session must not fire warnings for moments that have passed.
    func testPastMomentsAreSkipped() {
        let now = Date()
        let expires = now.addingTimeInterval(3600) // an hour left
        let ends = expires.addingTimeInterval(12 * 3600)
        let delays = G7LifecycleAlertSchedule.delays(sensorExpiresAt: expires, sensorEndsAt: ends, now: now)

        XCTAssertNil(delays[.sensorExpiringSoon])
        XCTAssertNil(delays[.sensorExpiringImminently])
        XCTAssertEqual(delays[.sensorExpired] ?? -1, 3600, accuracy: 1)
        XCTAssertNotNil(delays[.sessionEnded])
    }

    func testEverySessionTimedAlertHasAScheduleEntry() {
        let now = Date()
        let delays = G7LifecycleAlertSchedule.delays(
            sensorExpiresAt: now.addingTimeInterval(10 * day),
            sensorEndsAt: now.addingTimeInterval(10.5 * day),
            now: now
        )
        XCTAssertEqual(Set(delays.keys), Set(G7LifecycleAlert.sessionTimed))
    }

    func testAlertContentIsComplete() {
        for alert in G7LifecycleAlert.allCases {
            let loopAlert = alert.alert(managerIdentifier: "G7CGMManager")
            XCTAssertEqual(loopAlert.identifier.alertIdentifier, alert.rawValue)
            XCTAssertFalse(loopAlert.foregroundContent?.title.isEmpty ?? true)
            XCTAssertFalse(loopAlert.foregroundContent?.body.isEmpty ?? true)
        }
        XCTAssertEqual(G7LifecycleAlert.sensorFailed.interruptionLevel, .critical)
    }
}

@MainActor
class G7LifecycleAlertManagerTests: XCTestCase {

    private var recorder: RecordingDelegate!

    private func makeManager(state: G7CGMManagerState = G7CGMManagerState()) -> G7CGMManager {
        let sensor = G7Sensor(mode: state.sessionMode, credentials: state.sensorCredentials, bluetoothManager: TestBluetoothManager())
        let manager = G7CGMManager(state: state, sensor: sensor)
        recorder = RecordingDelegate()
        manager.cgmManagerDelegate = recorder
        return manager
    }

    /// Delegate calls are dispatched; give them a moment to land.
    private func settle() {
        let expectation = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { expectation.fulfill() }
        wait(for: [expectation], timeout: 2)
    }

    private var okReading: G7GlucoseMessage {
        G7GlucoseMessage(data: Data(hexadecimalString: "4e00c35501002601000106008a00060187000f")!)!
    }

    /// `okReading` with another algorithm state, at `minutes` past its time so it isn't a duplicate.
    private func reading(state: UInt8, minutes: UInt32) -> G7GlucoseMessage {
        var data = okReading.data
        data.replaceSubrange(2..<6, with: withUnsafeBytes(of: (0x0155c3 + minutes * 60).littleEndian, Array.init))
        data[14] = state
        return G7GlucoseMessage(data: data)!
    }

    private func sensorIssueManager() -> G7CGMManager {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM99"
        state.activatedAt = Date(timeIntervalSinceNow: -3600)
        return makeManager(state: state)
    }

    func testSensorIssueIsRecordedOncePerState() {
        let manager = sensorIssueManager()
        for (minutes, state) in [(1, 2), (6, 2), (11, 6), (16, 18), (21, 18), (26, 2)] as [(UInt32, UInt8)] {
            manager.sensor(manager.sensor, didRead: reading(state: state, minutes: minutes))
        }
        settle()

        XCTAssertEqual(recorder.cgmEvents.map(\.type), [.sensorIssue, .sensorIssue, .sensorIssue])
        XCTAssertEqual(recorder.cgmEvents.map(\.error?.code), ["warmup", "temporarySensorIssue", "warmup"])
        XCTAssertEqual(recorder.cgmEvents.map(\.deviceIdentifier), ["DXCM99", "DXCM99", "DXCM99"])
        XCTAssertFalse(recorder.cgmEvents.contains { $0.error?.isFatal == true })
        XCTAssertEqual(manager.state.reportedSensorIssue, "warmup")
    }

    func testFailedSensorIssueIsFatalAndPrecedesTheSensorEnd() {
        let manager = sensorIssueManager()
        manager.sensor(manager.sensor, didRead: reading(state: 25, minutes: 1))
        settle()

        XCTAssertEqual(recorder.cgmEvents.first?.type, .sensorIssue)
        XCTAssertEqual(recorder.cgmEvents.first?.error, CgmEventError(code: "sensorFailed", isFatal: true))
        XCTAssertTrue(recorder.cgmEvents.dropFirst().contains { $0.type == .sensorEnd })
    }

    func testSensorIssueStartsOverForANewSensor() {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM99"
        state.activatedAt = Date(timeIntervalSinceNow: -3600)
        state.sensorIssueReportedFor = "DXCM98"
        state.reportedSensorIssue = "warmup"
        let manager = makeManager(state: state)

        manager.sensor(manager.sensor, didRead: reading(state: 2, minutes: 1))
        settle()

        XCTAssertEqual(recorder.cgmEvents.map(\.error?.code), ["warmup"])
        XCTAssertEqual(manager.state.sensorIssueReportedFor, "DXCM99")
    }

    func testDiscoveringASensorSchedulesTheSessionTimedAlerts() {
        let manager = makeManager()
        _ = manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM99", activatedAt: Date(), peripheralIdentifier: UUID())
        settle()

        let scheduled = recorder.issued.filter { alert in
            if case .delayed = alert.trigger { return true }
            return false
        }
        XCTAssertEqual(
            Set(scheduled.map(\.identifier.alertIdentifier)),
            Set(G7LifecycleAlert.sessionTimed.map(\.rawValue))
        )
        XCTAssertNotNil(manager.state.lifecycleAlertsScheduledFor)
    }

    func testReschedulingIsIdempotentPerSensorAndLifetime() {
        let manager = makeManager()
        _ = manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM99", activatedAt: Date(), peripheralIdentifier: UUID())
        settle()
        let issuedOnce = recorder.issued.count

        // Same sensor, same lifetime: a relaunch-style repeat must not
        // duplicate notifications Loop already holds.
        _ = manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM99", activatedAt: manager.state.activatedAt!, peripheralIdentifier: UUID())
        settle()
        XCTAssertEqual(recorder.issued.count, issuedOnce)

        // A 15-day sensor reports a longer session: the alerts move.
        let fifteenDay = ExtendedVersionMessage(data: Data(hexadecimalString: "5200406f1400880e00010a04ff1100")!)!
        manager.sensor(manager.sensor, didReceive: fifteenDay)
        settle()
        XCTAssertGreaterThan(recorder.issued.count, issuedOnce)
        XCTAssertTrue(recorder.retracted.contains { $0.alertIdentifier == G7LifecycleAlert.sensorExpired.rawValue })
    }

    func testReadingsDoNotScheduleSignalLoss() {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM99"
        state.activatedAt = Date(timeIntervalSinceNow: -3600)
        let manager = makeManager(state: state)

        manager.sensor(manager.sensor, didRead: okReading)
        settle()

        XCTAssertFalse(recorder.issued.contains { $0.identifier.alertIdentifier == G7LifecycleAlert.signalLoss.rawValue }, "Loop's not-looping alert covers a stop in readings")
        XCTAssertTrue(recorder.retracted.contains { $0.alertIdentifier == G7LifecycleAlert.signalLoss.rawValue }, "one left by an earlier build is taken back")
    }

    func testRefusalRaisesOnceAndClearsOnReading() {
        var state = G7CGMManagerState()
        state.sessionMode = .direct
        state.sensorID = "DXCM99"
        state.activatedAt = Date(timeIntervalSinceNow: -3600)
        state.pairingCode = "1155"
        let manager = makeManager(state: state)

        manager.sensor(manager.sensor, didError: G7AuthenticatorError.rejected(authStatus: 2, failureCode: .deviceTypeRestriction))
        manager.sensor(manager.sensor, didError: G7AuthenticatorError.rejected(authStatus: 2, failureCode: .deviceTypeRestriction))
        settle()
        XCTAssertEqual(recorder.issued.filter { $0.identifier.alertIdentifier == G7LifecycleAlert.connectionRefused.rawValue }.count, 1)

        manager.sensor(manager.sensor, didRead: okReading)
        settle()
        XCTAssertTrue(recorder.retracted.contains { $0.alertIdentifier == G7LifecycleAlert.connectionRefused.rawValue })
    }

    /// LibreLoop #13: alerts left standing when the CGM is deleted are
    /// replayed by Loop at every launch until acknowledged. Deleting must
    /// retract every alert this manager can issue, and must do so before the
    /// deletion notification that makes Loop release the manager.
    func testDeletingTheCGMRetractsEveryAlertBeforeNotifying() async {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM99"
        state.activatedAt = Date()
        state.lifecycleAlertsScheduledFor = "scheduled"
        let manager = makeManager(state: state)

        await manager.delete()

        XCTAssertEqual(recorder.events.last, "delete", "delete() returns once Loop has been told to delete")
        XCTAssertEqual(
            Set(recorder.retracted.map(\.alertIdentifier)),
            Set(G7LifecycleAlert.allCases.map(\.rawValue)),
            "every alert the manager can issue must be retracted"
        )
        let deleteIndex = recorder.events.firstIndex(of: "delete")
        XCTAssertNotNil(deleteIndex)
        for (index, event) in recorder.events.enumerated() where event.hasPrefix("retract:") {
            XCTAssertLessThan(index, deleteIndex ?? -1, "\(event) must land before Loop is told to delete")
        }
    }

    /// A manager passed its configuration schedules the same alerts, so deleting it retracts them.
    func testDeletingAPassedConfigurationRetractsEveryAlert() async {
        var shared = G7CGMManagerState()
        shared.sensorID = "DXCM99"
        shared.activatedAt = Date()
        var state = G7CGMManagerState.adopted(from: shared.rawValue)
        state.lifecycleAlertsScheduledFor = "scheduled"
        let manager = makeManager(state: state)

        await manager.delete()

        XCTAssertEqual(Set(recorder.retracted.map(\.alertIdentifier)), Set(G7LifecycleAlert.allCases.map(\.rawValue)))
    }

    func testForgettingTheSensorRetractsEverything() {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM99"
        state.activatedAt = Date()
        state.lifecycleAlertsScheduledFor = "stale"
        let manager = makeManager(state: state)

        manager.scanForNewSensor()
        settle()

        XCTAssertEqual(
            Set(recorder.retracted.map(\.alertIdentifier)),
            Set(G7LifecycleAlert.allCases.map(\.rawValue))
        )
        XCTAssertNil(manager.state.lifecycleAlertsScheduledFor)
    }

    private var transmitterVersion: TransmitterVersionMessage {
        TransmitterVersionMessage(data: Data(hexadecimalString: "4a002cc069489c37000031474141c03e55bcb300")!)!
    }

    func testSensorStartWaitsForTheSerialNumber() {
        let manager = makeManager()
        let activatedAt = Date().addingTimeInterval(-.hours(1))
        _ = manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM99", activatedAt: activatedAt, peripheralIdentifier: UUID())
        settle()
        XCTAssertTrue(recorder.cgmEvents.isEmpty)

        manager.sensor(manager.sensor, didReceive: transmitterVersion)
        settle()

        XCTAssertEqual(recorder.cgmEvents.count, 1)
        let start = recorder.cgmEvents.first
        XCTAssertEqual(start?.type, .sensorStart)
        XCTAssertEqual(start?.deviceIdentifier, transmitterVersion.serialNumberString)
        XCTAssertEqual(start?.date, activatedAt)

        manager.sensor(manager.sensor, didReceive: transmitterVersion)
        settle()
        XCTAssertEqual(recorder.cgmEvents.count, 1)
    }

    func testSensorStartIsRecordedWithoutASerialAfterWaiting() {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM99"
        state.activatedAt = Date().addingTimeInterval(-.hours(1))
        state.sensorStartPendingFor = "DXCM99"
        state.sensorStartPendingSince = Date().addingTimeInterval(-G7CGMManager.sensorStartSerialWait - 1)
        let manager = makeManager(state: state)

        manager.sensor(manager.sensor, didRead: okReading)
        settle()

        XCTAssertEqual(recorder.cgmEvents.map(\.type), [.sensorStart])
        XCTAssertEqual(recorder.cgmEvents.first?.deviceIdentifier, "DXCM99")
        XCTAssertNil(manager.state.sensorStartPendingFor)
    }

    func testPendingSensorStartIsRecordedBeforeTheSensorEnds() {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM99"
        state.activatedAt = Date().addingTimeInterval(-.hours(1))
        state.sensorStartPendingFor = "DXCM99"
        state.sensorStartPendingSince = Date()
        let manager = makeManager(state: state)

        manager.scanForNewSensor()
        settle()

        XCTAssertEqual(recorder.cgmEvents.map(\.type), [.sensorStart, .sensorEnd])
    }

    private func sensorFailedAlerts() -> Int {
        recorder.issued.filter { $0.identifier.alertIdentifier == G7LifecycleAlert.sensorFailed.rawValue }.count
    }

    func testAFailedSensorFoundAgainIsNotAdopted() {
        let manager = sensorIssueManager()
        let activatedAt = manager.state.activatedAt!
        manager.sensor(manager.sensor, didRead: reading(state: 25, minutes: 1))
        settle()

        XCTAssertEqual(sensorFailedAlerts(), 1)
        XCTAssertFalse(recorder.retracted.contains { $0.alertIdentifier == G7LifecycleAlert.sensorFailed.rawValue },
                       "the failure alert stays up until a new sensor is adopted")
        XCTAssertEqual(manager.state.previousSensor?.endReason, .failed)
        XCTAssertNotNil(manager.state.previousSensor?.failureMessage)
        let eventCount = recorder.cgmEvents.count

        // The scan for a replacement finds the failed sensor again, every reading.
        for _ in 0..<3 {
            XCTAssertFalse(manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM99", activatedAt: activatedAt.addingTimeInterval(1), peripheralIdentifier: UUID()))
        }
        settle()

        XCTAssertEqual(sensorFailedAlerts(), 1)
        XCTAssertNil(manager.state.sensorID)
        XCTAssertEqual(manager.state.previousSensor?.endReason, .failed)
        XCTAssertEqual(recorder.cgmEvents.count, eventCount, "no sensor start or end for the failed sensor")
    }

    func testANewSensorRetractsTheFailureAlert() {
        let manager = sensorIssueManager()
        manager.sensor(manager.sensor, didRead: reading(state: 25, minutes: 1))
        settle()

        XCTAssertTrue(manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM98", activatedAt: Date(), peripheralIdentifier: UUID()))
        settle()

        XCTAssertTrue(recorder.retracted.contains { $0.alertIdentifier == G7LifecycleAlert.sensorFailed.rawValue })
        XCTAssertEqual(manager.state.sensorID, "DXCM98")
        XCTAssertNil(manager.state.sensorFailedAlertIssuedFor)
    }

    func testAFailedSensorStaysTheStatusUntilReplaced() {
        let manager = sensorIssueManager()
        manager.sensor(manager.sensor, didRead: reading(state: 25, minutes: 1))
        settle()

        XCTAssertNil(manager.state.sensorID)
        XCTAssertEqual(manager.lifecycleState, .failed)
        XCTAssertFalse(manager.cgmManagerStatus.hasValidSensorSession)

        XCTAssertTrue(manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM98", activatedAt: Date(), peripheralIdentifier: UUID()))
        settle()

        XCTAssertNotEqual(manager.lifecycleState, .failed)
    }

    func testADirectFailedSensorStaysTheStatusUntilANewOneIsPaired() {
        var state = G7CGMManagerState()
        state.sessionMode = .direct
        state.sensorID = "DXCM99"
        state.activatedAt = Date(timeIntervalSinceNow: -3600)
        state.pairingCode = "1234"
        let manager = makeManager(state: state)
        manager.sensor(manager.sensor, didRead: reading(state: 25, minutes: 1))
        settle()

        XCTAssertNil(manager.state.pairingCode)
        XCTAssertEqual(manager.lifecycleState, .failed)

        var pairing = manager.state
        pairing.pairingCode = "5678"
        let pairingManager = makeManager(state: pairing)
        XCTAssertEqual(pairingManager.lifecycleState, .connecting)
    }

    func testASensorWhoseSessionEndedIsNotAdoptedAgain() {
        let manager = sensorIssueManager()
        let activatedAt = manager.state.activatedAt!
        manager.sensor(manager.sensor, didRead: reading(state: 26, minutes: 1))
        settle()

        XCTAssertEqual(manager.state.previousSensor?.endReason, .sessionEnded)
        XCTAssertFalse(manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM99", activatedAt: activatedAt, peripheralIdentifier: UUID()))
        XCTAssertNil(manager.state.sensorID)
    }

    func testAReplacedSensorCanBeAdoptedAgain() {
        let manager = sensorIssueManager()
        let activatedAt = manager.state.activatedAt!
        manager.scanForNewSensor()
        settle()

        XCTAssertTrue(manager.sensor(manager.sensor, didDiscoverNewSensor: "DXCM99", activatedAt: activatedAt, peripheralIdentifier: UUID()))
        XCTAssertEqual(manager.state.sensorID, "DXCM99")
    }

    // MARK: - The watch's pairing request

    /// The only alert a watch raises for its sensor, withdrawn when the pairing is accepted.
    func testAWatchRaisesThePairingRequestAndWithdrawsItOncePaired() {
        var phone = G7CGMManagerState()
        phone.sensorID = "DXCM01"
        phone.pairingCode = "1234"
        let manager = makeManager(state: G7CGMManagerState.adopted(from: phone.sharedState))

        manager.sensorDidConnect(manager.sensor, name: "DXCM01")
        manager.sensorIsAwaitingPairingAcceptance(manager.sensor)
        settle()
        XCTAssertEqual(recorder.events, ["issue:pairingRequest"])

        manager.sensor(manager.sensor, bondIsConfirmed: true)
        settle()
        XCTAssertEqual(recorder.events, ["issue:pairingRequest", "retract:pairingRequest"])

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: false)
        settle()
        XCTAssertEqual(recorder.events.count, 2, "nothing left to withdraw")
    }

    /// Unanswered, the sensor closes the link: withdrawn, and raised again at the next connection.
    func testAnUnansweredPairingRequestIsWithdrawnWithTheLink() {
        var phone = G7CGMManagerState()
        phone.sensorID = "DXCM01"
        phone.pairingCode = "1234"
        let manager = makeManager(state: G7CGMManagerState.adopted(from: phone.sharedState))

        for _ in 0..<2 {
            manager.sensorDidConnect(manager.sensor, name: "DXCM01")
            manager.sensorIsAwaitingPairingAcceptance(manager.sensor)
            manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: false)
        }
        settle()
        XCTAssertEqual(recorder.events, ["issue:pairingRequest", "retract:pairingRequest", "issue:pairingRequest", "retract:pairingRequest"])
    }

    /// A phone pairs in its own settings: it raises no pairing request.
    func testAPhoneRaisesNoPairingRequest() {
        var state = G7CGMManagerState()
        state.sensorID = "DXCM01"
        let manager = makeManager(state: state)
        manager.sensorIsAwaitingPairingAcceptance(manager.sensor)
        manager.sensor(manager.sensor, bondIsConfirmed: true)
        settle()
        XCTAssertFalse(recorder.events.contains { $0.hasSuffix("pairingRequest") })
    }

    /// The phone raises the sensor's lifecycle alerts; the watch reading the same sensor does not repeat them.
    func testAWatchLeavesTheSensorsLifecycleAlertsToThePhone() {
        var phone = G7CGMManagerState()
        phone.sensorID = "DXCM01"
        phone.activatedAt = Date()
        phone.pairingCode = "1234"
        let manager = makeManager(state: G7CGMManagerState.adopted(from: phone.sharedState))
        manager.sensorPairingDidNotFinish(manager.sensor)
        manager.sensor(manager.sensor, didError: G7AuthenticatorError.challengeMismatch)
        settle()
        XCTAssertTrue(recorder.issued.isEmpty)
    }

    // MARK: - A sensor session on a device passed its sensor

    func testADevicePassedItsSensorHasNoSessionUntilItHasAKeyAndABond() {
        var state = G7CGMManagerState()
        state.sessionMode = .direct
        state.configuredByAnotherController = true
        state.sensorID = "DXCM01"
        state.pairingCode = "1234"
        XCTAssertFalse(makeManager(state: state).cgmManagerStatus.hasValidSensorSession, "a code alone is not a pairing")
        state.sharedKey = Data(repeating: 1, count: 16)
        XCTAssertTrue(makeManager(state: state).cgmManagerStatus.hasValidSensorSession)
        state.bondPending = true
        XCTAssertFalse(makeManager(state: state).cgmManagerStatus.hasValidSensorSession, "no readings until the bond is confirmed")
    }

    func testASensorPastItsSessionHasNoSession() {
        var state = G7CGMManagerState()
        state.sessionMode = .direct
        state.configuredByAnotherController = true
        state.sensorID = "DXCM01"
        state.sharedKey = Data(repeating: 1, count: 16)
        state.activatedAt = Date(timeIntervalSinceNow: -.hours(24 * 30))
        let manager = makeManager(state: state)
        XCTAssertEqual(manager.lifecycleState, .expired)
        XCTAssertFalse(manager.cgmManagerStatus.hasValidSensorSession)
    }

    func testAPhonesSessionDoesNotDependOnItsKeyOrBond() {
        var state = G7CGMManagerState()
        state.sessionMode = .direct
        state.sensorID = "DXCM01"
        state.pairingCode = "1234"
        XCTAssertTrue(makeManager(state: state).cgmManagerStatus.hasValidSensorSession)
        state.sharedKey = Data(repeating: 1, count: 16)
        state.bondPending = true
        XCTAssertTrue(makeManager(state: state).cgmManagerStatus.hasValidSensorSession, "as before: the phone pairs on its setup screen")
    }
}
