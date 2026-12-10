//
//  G7CGMManagerTests.swift
//  G7SensorKitTests
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import XCTest
import CoreBluetooth
@testable import G7SensorKit

/// CBCentralManager with the state restoration option raises an exception in a
/// test bundle, which lacks the bluetooth-central background mode.
private class TestBluetoothManager: G7BluetoothManager {
    override func makeCentralManager(queue: DispatchQueue) -> CBCentralManager {
        return CBCentralManager(delegate: self, queue: queue)
    }
}

final class G7CGMManagerTests: XCTestCase {

    private static let sensorID = "DXCM99"

    private func makeManager(gracePeriod: TimeInterval) -> G7CGMManager {
        var state = G7CGMManagerState()
        state.sensorID = Self.sensorID
        state.activatedAt = Date(timeIntervalSinceNow: -54000) // ~15h old session
        let sensor = G7Sensor(mode: state.sessionMode, credentials: state.sensorCredentials, bluetoothManager: TestBluetoothManager())
        let manager = G7CGMManager(state: state, sensor: sensor)
        manager.suspectedSessionEndGracePeriod = gracePeriod
        return manager
    }

    private var okGlucoseMessage: G7GlucoseMessage {
        // Same sample as G7GlucoseMessageTests: glucose 138, algorithm state ok
        return G7GlucoseMessage(data: Data(hexadecimalString: "4e00c35501002601000106008a00060187000f")!)!
    }

    /// The same sample with algorithm state 26, session ended.
    private var sessionEndedGlucoseMessage: G7GlucoseMessage {
        return G7GlucoseMessage(data: Data(hexadecimalString: "4e00c35501002601000106008a001a0187000f")!)!
    }

    /// Lets the work queued on the sensors' delegate queue run.
    private func drainSensorQueue(_ manager: G7CGMManager) {
        manager.sensor.delegateQueue.sync {}
    }

    /// A grace period in flight when the app is terminated must be re-established
    /// on restore: the deferred scan is an in-memory work item and does not survive.
    /// Restore runs during init, so this goes through the internal init to pick up
    /// the bluetooth seam, and uses the production default grace period.
    private func makeRestoredManager(suspectedSessionEndAt: Date?,
                                     latestReadingTimestamp: Date?) -> G7CGMManager {
        var state = G7CGMManagerState()
        state.sensorID = Self.sensorID
        state.activatedAt = Date(timeIntervalSinceNow: -54000)
        state.suspectedSessionEndAt = suspectedSessionEndAt
        state.latestReadingTimestamp = latestReadingTimestamp

        let sensor = G7Sensor(mode: state.sessionMode, credentials: state.sensorCredentials, bluetoothManager: TestBluetoothManager())
        return G7CGMManager(state: state, sensor: sensor)
    }

    func testRestoreForgetsSensorWhenGraceExpiredWhileNotRunning() {
        // Grace started an hour ago, nothing heard since: the session really ended.
        let manager = makeRestoredManager(
            suspectedSessionEndAt: Date(timeIntervalSinceNow: -3600),
            latestReadingTimestamp: Date(timeIntervalSinceNow: -7200)
        )

        XCTAssertNil(manager.state.sensorID)
    }

    func testRestoreKeepsSensorWhenReadingArrivedAfterGraceStart() {
        // A reading after the grace period began proves the session survived.
        let manager = makeRestoredManager(
            suspectedSessionEndAt: Date(timeIntervalSinceNow: -3600),
            latestReadingTimestamp: Date(timeIntervalSinceNow: -60)
        )

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
        XCTAssertNil(manager.state.suspectedSessionEndAt)
    }

    func testRestoreKeepsSensorWhileGraceStillRunning() {
        // Terminated one minute into a 15-minute grace period: still within the
        // window, so keep the sensor and let the re-armed deferral decide.
        let manager = makeRestoredManager(
            suspectedSessionEndAt: Date(timeIntervalSinceNow: -60),
            latestReadingTimestamp: Date(timeIntervalSinceNow: -120)
        )

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
        XCTAssertNotNil(manager.state.suspectedSessionEndAt)
    }

    func testRestoreWithNoPendingGraceLeavesSensorAlone() {
        let manager = makeRestoredManager(
            suspectedSessionEndAt: nil,
            latestReadingTimestamp: Date(timeIntervalSinceNow: -7200)
        )

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
    }

    func testSuspectedSessionEndPersistsGraceStart() {
        let manager = makeManager(gracePeriod: 10)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)

        XCTAssertNotNil(manager.state.suspectedSessionEndAt)
    }

    func testReadingClearsPersistedGraceStart() {
        let manager = makeManager(gracePeriod: 10)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)
        XCTAssertNotNil(manager.state.suspectedSessionEndAt)

        manager.sensor(manager.sensor, didRead: okGlucoseMessage)

        XCTAssertNil(manager.state.suspectedSessionEndAt)
    }

    func testSuspectedSessionEndKeepsSensorDuringGracePeriod() {
        let manager = makeManager(gracePeriod: 10)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
    }

    func testSuspectedSessionEndForgetsSensorAfterGracePeriodWithoutReadings() {
        let manager = makeManager(gracePeriod: 0.1)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)

        let forgotten = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in manager.state.sensorID == nil },
            object: nil
        )
        wait(for: [forgotten], timeout: 5)
    }

    func testReadingDuringGracePeriodPreventsForgettingSensor() {
        let manager = makeManager(gracePeriod: 0.5)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)
        manager.sensor(manager.sensor, didRead: okGlucoseMessage)

        let graceElapsed = expectation(description: "grace period elapsed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
            graceElapsed.fulfill()
        }
        wait(for: [graceElapsed], timeout: 5)

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
    }

    func testGraceExpiryAfterCommsSinceGraceStartKeepsSensor() throws {
        // A reading races the expiry: it is already dispatched when the reading
        // arrives and clears the marker. Expiry must notice it no longer owns
        // the window and leave the sensor alone.
        let manager = makeManager(gracePeriod: 100)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)
        let graceStart = try XCTUnwrap(manager.state.suspectedSessionEndAt)

        manager.sensor(manager.sensor, didRead: okGlucoseMessage)
        manager.handleSuspectedSessionEndGraceExpiry(graceStart: graceStart)

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
    }

    func testGraceExpiryWithoutCommsForgetsSensor() throws {
        let manager = makeManager(gracePeriod: 100)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)
        let graceStart = try XCTUnwrap(manager.state.suspectedSessionEndAt)

        manager.handleSuspectedSessionEndGraceExpiry(graceStart: graceStart)

        XCTAssertNil(manager.state.sensorID)
    }

    /// An expiry from a superseded grace period must not forget the sensor.
    func testStaleGraceExpiryDoesNotForgetSensor() {
        let manager = makeManager(gracePeriod: 100)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: true)

        manager.handleSuspectedSessionEndGraceExpiry(graceStart: Date(timeIntervalSinceNow: -3600))

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
    }

    func testNonSuspectedDisconnectDoesNotForgetSensor() {
        let manager = makeManager(gracePeriod: 0.1)

        manager.sensorDisconnected(manager.sensor, suspectedEndOfSession: false)

        let graceElapsed = expectation(description: "grace period elapsed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            graceElapsed.fulfill()
        }
        wait(for: [graceElapsed], timeout: 5)

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
    }

    /// Only the watchOS target compiles an acquisition arm; here the stock steps run.
    func testThisPlatformUsesTheStockAcquisition() {
        XCTAssertNil(TestBluetoothManager().acquisitionArm)
    }

    // MARK: - Discovery

    /// The identifier a new sensor was found under must reach the persisted
    /// state, so a relaunch can retrieve the peripheral instead of waiting to
    /// hear from it. The manager used to read it back from the sensor's
    /// credentials, which the sensor only updates after this callback returns,
    /// so every sensor adopted while eavesdropping was persisted with nil.
    func testDiscoveringSensorPersistsItsPeripheralIdentifier() {
        let state = G7CGMManagerState()
        let sensor = G7Sensor(mode: state.sessionMode, credentials: state.sensorCredentials, bluetoothManager: TestBluetoothManager())
        let manager = G7CGMManager(state: state, sensor: sensor)
        let identifier = UUID()

        XCTAssertTrue(manager.sensor(sensor, didDiscoverNewSensor: Self.sensorID, activatedAt: Date(), peripheralIdentifier: identifier))

        XCTAssertEqual(identifier, manager.state.peripheralIdentifier)
    }

    // MARK: - Next sensor

    /// A sensor paired while the current one reads waits beside it; its first reliable reading
    /// switches the session over, with the old sensor kept as the previous one.
    func testNextSensorTakesOverOnceItReadsReliably() throws {
        let manager = makeManager(gracePeriod: 60)
        manager.makeStandbyBluetoothManager = { TestBluetoothManager() }
        let nextIdentifier = UUID()

        manager.applyPairingResult(pairingCode: "1234", peripheralIdentifier: nextIdentifier, sharedKey: Data([1, 2]), sensorName: "DXCM42")

        XCTAssertEqual(Self.sensorID, manager.state.sensorID)
        XCTAssertEqual("DXCM42", manager.state.nextSensor?.sensorID)
        XCTAssertEqual(manager.state.nextSensor, G7CGMManagerState(rawValue: manager.state.rawValue).nextSensor)

        let standby = try XCTUnwrap(manager.standbySensor)
        standby.activationDate = Date(timeIntervalSinceNow: -3600)
        manager.standby(standby, didRead: okGlucoseMessage)

        XCTAssertEqual("DXCM42", manager.state.sensorID)
        XCTAssertEqual(nextIdentifier, manager.state.peripheralIdentifier)
        XCTAssertEqual(.direct, manager.state.sessionMode)
        XCTAssertEqual(okGlucoseMessage, manager.state.latestReading)
        XCTAssertNil(manager.state.nextSensor)
        XCTAssertNil(manager.standbySensor)
        XCTAssertEqual(Self.sensorID, manager.state.previousSensor?.sensorID)
    }

    /// Either sensor can be let go of on its own: discarding the next keeps the current; stopping
    /// the current hands over to the next at once, warmed up or not.
    func testEitherSensorCanBeStoppedOnItsOwn() {
        let manager = makeManager(gracePeriod: 60)
        manager.makeStandbyBluetoothManager = { TestBluetoothManager() }
        manager.applyPairingResult(pairingCode: "1234", peripheralIdentifier: UUID(), sharedKey: nil, sensorName: "DXCM42")

        manager.discardNextSensor()
        drainSensorQueue(manager)
        XCTAssertNil(manager.state.nextSensor)
        XCTAssertNil(manager.standbySensor)
        XCTAssertEqual(Self.sensorID, manager.state.sensorID)

        manager.applyPairingResult(pairingCode: "5678", peripheralIdentifier: UUID(), sharedKey: nil, sensorName: "DXCM43")
        manager.stopCurrentSensor()
        drainSensorQueue(manager)
        XCTAssertNil(manager.state.nextSensor)
        XCTAssertEqual("5678", manager.state.pairingCode)
        XCTAssertEqual(.stopped, manager.state.previousSensor?.endReason)
        XCTAssertEqual(Self.sensorID, manager.state.previousSensor?.sensorID)
    }

    /// Both sensors can speak at once, leaving the old sensor's reading queued just behind the next
    /// sensor's first reliable one, so it is handled after the switch. It is still the old sensor's:
    /// it must neither be recorded as the new one's nor, saying the session ended, end the new
    /// sensor's session.
    func testReadingQueuedFromThePreviousSensorIsDroppedAfterTheSwitch() throws {
        let manager = makeManager(gracePeriod: 60)
        manager.makeStandbyBluetoothManager = { TestBluetoothManager() }
        manager.applyPairingResult(pairingCode: "1234", peripheralIdentifier: UUID(), sharedKey: Data([1, 2]), sensorName: "DXCM42")
        let standby = try XCTUnwrap(manager.standbySensor)
        standby.activationDate = Date(timeIntervalSinceNow: -3600)

        manager.sensor.delegateQueue.sync {
            manager.sensor.deliverReading(sessionEndedGlucoseMessage, readFrom: Self.sensorID)
            manager.standby(standby, didRead: okGlucoseMessage)
        }
        drainSensorQueue(manager)

        XCTAssertEqual("DXCM42", manager.state.sensorID)
        XCTAssertEqual(okGlucoseMessage, manager.state.latestReading)
        XCTAssertEqual(Self.sensorID, manager.state.previousSensor?.sensorID)
        XCTAssertEqual(.replaced, manager.state.previousSensor?.endReason)
    }

    /// Discard tapped just as the next sensor's first reliable reading switches to it: the switch
    /// has already happened when the discard runs, so there is no next sensor left to drop.
    func testDiscardRacingTheSwitchKeepsTheNewSensor() throws {
        let manager = makeManager(gracePeriod: 60)
        manager.makeStandbyBluetoothManager = { TestBluetoothManager() }
        manager.applyPairingResult(pairingCode: "1234", peripheralIdentifier: UUID(), sharedKey: Data([1, 2]), sensorName: "DXCM42")
        let standby = try XCTUnwrap(manager.standbySensor)
        standby.activationDate = Date(timeIntervalSinceNow: -3600)

        manager.sensor.delegateQueue.sync {
            manager.discardNextSensor()
            manager.standby(standby, didRead: okGlucoseMessage)
        }
        drainSensorQueue(manager)

        XCTAssertEqual("DXCM42", manager.state.sensorID)
        XCTAssertNil(manager.state.nextSensor)
        XCTAssertNil(manager.standbySensor)
        XCTAssertEqual(Self.sensorID, manager.state.previousSensor?.sensorID)
    }

    /// Once paired directly a session reads only the peripheral it paired with: data from any other
    /// link is the sensor it just switched away from.
    func testDirectSessionFollowsOnlyItsPeripheral() {
        let followed = UUID()
        let paired = G7SensorCredentials(sensorID: "DXCM42", pairingCode: "1234", sharedKey: nil, peripheralIdentifier: followed)
        XCTAssertTrue(G7Sensor.follows(identifier: followed, mode: .direct, credentials: paired))
        XCTAssertFalse(G7Sensor.follows(identifier: UUID(), mode: .direct, credentials: paired), "another peripheral is not followed")
        XCTAssertTrue(G7Sensor.follows(identifier: UUID(), mode: .eavesdropping, credentials: paired), "eavesdropping follows by name")

        let unknown = G7SensorCredentials(sensorID: "DXCM42", pairingCode: "1234", sharedKey: nil, peripheralIdentifier: nil)
        XCTAssertTrue(G7Sensor.follows(identifier: UUID(), mode: .direct, credentials: unknown), "no identifier yet: any open link is the session's")

        var passedIn = paired
        passedIn.configuredByAnotherController = true
        XCTAssertTrue(G7Sensor.follows(identifier: UUID(), mode: .direct, credentials: passedIn), "a passed-in sensor adopts the peripheral it finds")
    }

    // MARK: - Resuming

    /// A session relaunched by Bluetooth state restoration knows its peripheral
    /// only through the bluetooth manager, which records it when the restored
    /// peripheral is made active. Credentials saved before the identifier was
    /// persisted have nil there; resuming must keep the live one, or the rescan
    /// after the next disconnect has nothing to retrieve and, with the
    /// peripheral still active, nothing to scan for.
    func testResumeScanningKeepsLiveIdentifierWhenNonePersisted() {
        let bluetoothManager = TestBluetoothManager()
        let credentials = G7SensorCredentials(sensorID: Self.sensorID, pairingCode: nil, sharedKey: nil, peripheralIdentifier: nil)
        let sensor = G7Sensor(mode: .eavesdropping, credentials: credentials, bluetoothManager: bluetoothManager)
        let restored = UUID()
        bluetoothManager.setActivePeripheralIdentifier(restored)

        sensor.resumeScanning()

        XCTAssertEqual(restored, bluetoothManager.activePeripheralIdentifier)
    }

    /// With `resumeScanning` no longer touching the identifier, a directly
    /// paired session relies on construction and `reconfigure` to target the
    /// peripheral its credentials name.
    func testSessionTargetsPersistedIdentifierFromCredentials() {
        let bluetoothManager = TestBluetoothManager()
        let persisted = UUID()
        let credentials = G7SensorCredentials(sensorID: Self.sensorID, pairingCode: "0420", sharedKey: nil, peripheralIdentifier: persisted)
        let sensor = G7Sensor(mode: .direct, credentials: credentials, bluetoothManager: bluetoothManager)

        XCTAssertEqual(persisted, bluetoothManager.activePeripheralIdentifier)

        let repaired = UUID()
        sensor.reconfigure(mode: .direct, credentials: G7SensorCredentials(sensorID: Self.sensorID, pairingCode: "0420", sharedKey: nil, peripheralIdentifier: repaired))

        XCTAssertEqual(repaired, bluetoothManager.activePeripheralIdentifier)
    }
}
