//
//  G7BluetoothManager.swift
//  CGMBLEKit
//
//  Created by Pete Schwamb on 11/11/22.
//  Copyright © 2022 LoopKit Authors. All rights reserved.
//
//  Active-peripheral tracking, the powered-on recheck and central recreation
//  are derived from DexKit by Erik Tolboom
//  (https://github.com/nightscout/DexKit).
//

import CoreBluetooth
import Foundation
import os.log


enum PeripheralConnectionCommand {
    case connect
    /// Connect to learn which sensor this is; spaced out unless another app has just connected to it.
    case identify
    case makeActive
    case ignore
}

protocol G7BluetoothManagerDelegate: AnyObject {
    /// A signal-strength reading for a connected peripheral, requested with `readRSSI()`.
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReadRSSI rssi: NSNumber, error: Error?)


    /**
     Tells the delegate that the bluetooth manager has finished connecting to and discovering all required services of its peripheral

     - parameter manager: The bluetooth manager
     - parameter peripheralManager: The peripheral manager
     - parameter error:   An error describing why bluetooth setup failed

     - returns: True if scanning should stop
     */
    func bluetoothManager(_ manager: G7BluetoothManager, readied peripheralManager: G7PeripheralManager) -> Bool

    /**
     Tells the delegate that the bluetooth manager encountered an error while connecting to and discovering required services of a peripheral

     - parameter manager: The bluetooth manager
     - parameter peripheralManager: The peripheral manager
     - parameter error:   An error describing why bluetooth setup failed
     */
    func bluetoothManager(_ manager: G7BluetoothManager, readyingFailed peripheralManager: G7PeripheralManager, with error: Error)

    /**
     Asks the delegate if the discovered or restored peripheral is active or should be connected to

     - parameter manager:    The bluetooth manager
     - parameter peripheral: The found peripheral

     - returns: PeripheralConnectionCommand indicating what should be done with this peripheral
     */
    func bluetoothManager(_ manager: G7BluetoothManager, shouldConnectPeripheral peripheral: CBPeripheral, advertisementData: [String: Any], rssi: NSNumber) -> PeripheralConnectionCommand

    /**
     Asks the delegate whether peripherals restored by CoreBluetooth's state
     restoration should be adopted.

     A session says yes: that is how it resumes its own sensor after a relaunch.
     A pairing run says no, because a stale restored peripheral would be treated
     as a candidate and crowd out the sensor actually being paired.
     */
    func bluetoothManagerShouldAcceptRestoredPeripherals(_ manager: G7BluetoothManager) -> Bool

    /// Informs the delegate that the bluetooth manager received new data in the control characteristic
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    ///   - peripheralManager: The peripheral manager
    ///   - response: The data received on the control characteristic
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReceiveControlResponse response: Data)

    /// Informs the delegate that the bluetooth manager received new data in the backfill characteristic
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    ///   - response: The data received on the backfill characteristic
    func bluetoothManager(_ manager: G7BluetoothManager, didReceiveBackfillResponse response: Data)

    /// Informs the delegate that the bluetooth manager received new data in the authentication characteristic
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    ///   - peripheralManager: The peripheral manager
    ///   - response: The data received on the authentication characteristic
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReceiveAuthenticationResponse response: Data)

    /// Informs the delegate that the bluetooth manager started or stopped scanning
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    func bluetoothManagerScanningStatusDidChange(_ manager: G7BluetoothManager)

    /// Informs the delegate that a peripheral disconnected
    ///
    /// - Parameters:
    ///   - manager: The bluetooth manager
    func peripheralDidDisconnect(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, wasRemoteDisconnect: Bool)

    /// One line for the host's device log (OmnipodKit's omnipodLogDeviceEvent shape).
    func bluetoothManager(_ manager: G7BluetoothManager, logEvent line: String)

    /// Whether a connection could be authenticated (direct: a pairing code or stored key;
    /// eavesdropping: always).
    func bluetoothManagerCanAuthenticate(_ manager: G7BluetoothManager) -> Bool

    /// A peripheral was adopted as the sensor (nil when one was let go of).
    func bluetoothManager(_ manager: G7BluetoothManager, didAdoptPeripheral identifier: UUID?)

    /// `needsCodeForSensor` or `isSearchingForSensor` changed.
    func bluetoothManagerStatusDidChange(_ manager: G7BluetoothManager)

    /// Characteristics to subscribe to straight from the connect callback, before the queued setup runs.
    func bluetoothManagerEarlySubscriptions(_ manager: G7BluetoothManager) -> [CGMServiceCharacteristicUUID]

    /// The system cancelled the connection waiting for the sensor, as it does when the sensor is forgotten
    /// in the device's Bluetooth settings.
    func bluetoothManagerWaitingConnectionWasCancelled(_ manager: G7BluetoothManager)
}

extension G7BluetoothManagerDelegate {
    func bluetoothManager(_ manager: G7BluetoothManager, peripheralManager: G7PeripheralManager, didReadRSSI rssi: NSNumber, error: Error?) {}
    func bluetoothManager(_ manager: G7BluetoothManager, logEvent line: String) {}
    func bluetoothManagerCanAuthenticate(_ manager: G7BluetoothManager) -> Bool { true }
    func bluetoothManager(_ manager: G7BluetoothManager, didAdoptPeripheral identifier: UUID?) {}
    func bluetoothManagerStatusDidChange(_ manager: G7BluetoothManager) {}
    func bluetoothManagerEarlySubscriptions(_ manager: G7BluetoothManager) -> [CGMServiceCharacteristicUUID] { [] }
    func bluetoothManagerWaitingConnectionWasCancelled(_ manager: G7BluetoothManager) {}
}

/// performExpiringActivity, once-only: `onEnd` runs when `wait` elapses, when the system ends the
/// hold, or when the returned release closure is called — whichever first, exactly once.
@discardableResult
func holdProcess(reason: String, upTo wait: TimeInterval, onEnd: @escaping (_ systemEnded: Bool) -> Void = { _ in }) -> () -> Void {
    let gate = DispatchSemaphore(value: 0)
    let once = NSLock(); var done = false
    let end: (Bool) -> Void = { s in once.lock(); let first = !done; done = true; once.unlock(); if first { onEnd(s) } }
    DispatchQueue.global(qos: .userInitiated).async {
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { expired in
            if expired { end(true); gate.signal(); return }
            _ = gate.wait(timeout: .now() + wait); end(false)
        }
    }
    return { gate.signal() }
}

/// The block a serial queue is running. A long one reports itself when it ends, and `summary`
/// names one still running, for a report taken while the queue is held.
final class QueueActivity {
    private let name: String
    private let slowAfter: TimeInterval
    private let current = Locked<(label: String, start: Date)?>(nil)
    private let lockedOnSlow = Locked<((String) -> Void)?>(nil)

    init(_ name: String, slowAfter: TimeInterval) {
        self.name = name
        self.slowAfter = slowAfter
    }

    func onSlow(_ report: @escaping (String) -> Void) {
        lockedOnSlow.value = report
    }

    /// Call on the queue at the start of a block, and call what it returns when the block ends.
    /// Only the outermost block is tracked.
    func begin(_ label: String) -> () -> Void {
        let start = Date()
        var outermost = false
        _ = current.mutate { value in
            if value == nil {
                value = (label, start)
                outermost = true
            }
        }
        guard outermost else { return {} }
        return { [self] in
            current.value = nil
            let took = Date().timeIntervalSince(start)
            if took >= slowAfter {
                lockedOnSlow.value?(String(format: "%@ held by %@ for %.1f s, from %@", name, label, took, String(describing: start)))
            }
        }
    }

    var summary: String {
        guard let running = current.value else { return "\(name): idle" }
        return String(format: "%@: in %@ since %@ (%.1f s)", name, running.label, String(describing: running.start), -running.start.timeIntervalSinceNow)
    }
}

/// Takes over acquisition where a platform cannot use the stock steps (watchOS: the app sleeps
/// between readings and its scanning is rationed). Called on the manager's queue.
protocol G7AcquisitionArm: AnyObject {
    /// In place of the stock retrieve-or-scan.
    func scan()
    /// In place of the stock connect to an adopted sensor.
    func found(_ peripheral: CBPeripheral)
    func connected(_ peripheral: CBPeripheral)
    /// True when the arm owns what happens next; false runs the stock rescan.
    func disconnected(_ peripheral: CBPeripheral, error: Error?) -> Bool
    func failedToConnect(_ peripheral: CBPeripheral, error: Error?) -> Bool
    func radioDown()
    /// A peripheral handed back by state restoration, after the stock adoption.
    func restored(_ peripheral: CBPeripheral)
    /// A reading's own sensor timestamp.
    func noteReading(at timestamp: Date)
    /// The session let go of its sensor (a new sensor, or a forget): drop everything about the old one,
    /// including a request or hold still out for it.
    func sensorForgotten()
}

class G7BluetoothManager: NSObject {

    weak var delegate: G7BluetoothManagerDelegate?

    private let log = OSLog(category: "G7BluetoothManager")

    /// Isolated to `managerQueue`
    var centralManager: CBCentralManager! = nil

    /// Whether the radio is usable: off, unauthorized, or on. Readable from
    /// any queue; changes are announced through
    /// `bluetoothManagerScanningStatusDidChange`.
    var centralState: CBManagerState {
        centralManager?.state ?? .unknown
    }

    /// Isolated to `managerQueue`
    var activePeripheral: CBPeripheral? {
        get {
            return activePeripheralManager?.peripheral
        }
    }

    /// Isolated to `managerQueue`
    var managedPeripherals: [UUID:G7PeripheralManager] = [:]

    /// The platform's acquisition arm, or nil for the stock steps. Set once in init, before the
    /// central can call back.
    private(set) var acquisitionArm: G7AcquisitionArm?

    private let lockedNeedsCodeForSensor = Locked<String?>(nil)
    private let lockedIsSearchingForSensor = Locked(false)

    /// The sensor a direct connection would reach without a pairing code or key; nil once one exists.
    var needsCodeForSensor: String? { lockedNeedsCodeForSensor.value }

    /// Scanning for a sensor this controller has never connected to.
    var isSearchingForSensor: Bool { lockedIsSearchingForSensor.value }

    func setNeedsCodeForSensor(_ name: String?) {
        guard lockedNeedsCodeForSensor.value != name else { return }
        lockedNeedsCodeForSensor.value = name
        delegate?.bluetoothManagerStatusDidChange(self)
    }

    func setIsSearchingForSensor(_ searching: Bool) {
        guard lockedIsSearchingForSensor.value != searching else { return }
        lockedIsSearchingForSensor.value = searching
        delegate?.bluetoothManagerStatusDidChange(self)
    }

    var activePeripheralIdentifier: UUID? {
        get {
            return lockedPeripheralIdentifier.value
        }
    }
    private let lockedPeripheralIdentifier: Locked<UUID?> = Locked(nil)

    /// Targets a known peripheral directly, so a relaunch can retrieve it by
    /// identifier instead of waiting for its next advertisement. Passing nil
    /// reopens the search to any sensor in range.
    func setActivePeripheralIdentifier(_ identifier: UUID?) {
        lockedPeripheralIdentifier.value = identifier
    }

    /// Isolated to `managerQueue`
    var activePeripheralManager: G7PeripheralManager? {
        didSet {
            oldValue?.delegate = nil
            lockedPeripheralIdentifier.value = activePeripheralManager?.peripheral.identifier
            lockedActivePeripheralActivity.value = activePeripheralManager?.queueActivity
            let identifier = activePeripheralManager?.peripheral.identifier
            if identifier != oldValue?.peripheral.identifier {
                delegate?.bluetoothManager(self, didAdoptPeripheral: identifier)
            }
        }
    }

    private let lockedActivePeripheralActivity = Locked<QueueActivity?>(nil)

    var peripheralActivitySummary: String {
        lockedActivePeripheralActivity.value?.summary ?? "G7 peripheral queue: no active peripheral"
    }

    // MARK: - Synchronization

    let managerQueue = DispatchQueue(label: "com.loudnate.CGMBLEKit.bluetoothManagerQueue", qos: .unspecified)

    let managerActivity = QueueActivity("G7 manager queue", slowAfter: 5)

    /// Whether a `.poweredOn` recheck is already pending. Confined to `managerQueue`.
    private var poweredOnRecheckScheduled = false

    /// Consecutive rechecks that still saw a non-`.poweredOn` state, and how
    /// often we have rebuilt the central because of it. Confined to `managerQueue`.
    private var poweredOnRecheckCount = 0
    private var centralRecreationCount = 0

    /// How long to tolerate a stuck state before rebuilding the central.
    private static let poweredOnRecheckInterval: TimeInterval = 3
    private static let poweredOnRechecksBeforeRecreating = 10
    private static let maximumCentralRecreations = 5

    /// Keeps the app running from link-up until the rescan after it has run. Confined to `managerQueue`.
    private var releaseLinkHold: (() -> Void)?

    /// A scan finds an unidentified sensor whenever no other app holds it, so identify links from a
    /// scan are spaced out; one on a peer-connected event goes straight away. Confined to `managerQueue`.
    static let identifyConnectInterval: TimeInterval = 5 * 60
    private var lastIdentifyConnect: [UUID: Date] = [:]

    /// Restored before Bluetooth is on, when a connect would be dropped. Confined to `managerQueue`.
    private var restoredPeripherals: [CBPeripheral] = []

    /// There is exactly one of these per session, and a pairing run borrows
    /// it rather than building a second: only one central per app may claim
    /// the restore identifier, and sharing the central is what lets the
    /// session adopt the connection pairing just authenticated instead of
    /// dropping it and waiting for the sensor's next advertisement.
    override init() {
        super.init()

        managerActivity.onSlow { [weak self] in self?.reconnectLog($0) }

        managerQueue.sync {
            #if os(watchOS)
            self.acquisitionArm = G7WatchAcquisition(manager: self)
            #else
            self.acquisitionArm = nil
            #endif
            self.centralManager = self.makeCentralManager(queue: self.managerQueue)
        }
    }

    /// Factory seam so tests can substitute a central manager without the state
    /// restoration option, which raises an exception outside an app with the
    /// bluetooth-central background mode.
    func makeCentralManager(queue: DispatchQueue) -> CBCentralManager {
        return CBCentralManager(delegate: self, queue: queue, options: [CBCentralManagerOptionRestoreIdentifierKey: "com.loudnate.CGMBLEKit"])
    }

    // MARK: - Actions

    // Fire-and-forget onto the manager queue, which keeps callers' order: a synchronous hop from
    // the main thread can wait behind a multi-second handshake and trip the system watchdog.
    func scanForPeripheral() {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        managerQueue.async {
            let done = self.managerActivity.begin("scanForPeripheral"); defer { done() }
            self.managerQueue_scanForPeripheral()
        }
    }

    func forgetPeripheral() {
        managerQueue.async {
            let done = self.managerActivity.begin("forgetPeripheral"); defer { done() }
            self.activePeripheralManager = nil
            self.acquisitionArm?.sensorForgotten()
        }
    }

    func stopScanning() {
        managerQueue.async {
            let done = self.managerActivity.begin("stopScanning"); defer { done() }
            self.managerQueue_stopScanning()
        }
    }

    func managerQueue_stopScanning() {
        if centralManager.isScanning {
            log.default("Stopping scan")
            centralManager.stopScan()
            delegate?.bluetoothManagerScanningStatusDidChange(self)
        }
    }

    func disconnect() {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))
        managerQueue.async {
            let done = self.managerActivity.begin("disconnect"); defer { done() }
            self.managerQueue_disconnect()
        }
    }

    private func managerQueue_disconnect() {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        if centralManager.isScanning {
            log.default("Stopping scan on disconnect")
            centralManager.stopScan()
            delegate?.bluetoothManagerScanningStatusDidChange(self)
        }

        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
    }

    /// A reading's own sensor timestamp, for the acquisition arm: each glucose message, and the
    /// saved last reading at launch.
    func noteReading(at readingTimestamp: Date) {
        guard let arm = acquisitionArm else { return }
        managerQueue.async { arm.noteReading(at: readingTimestamp) }
    }

    /// Makes `peripheralManager` the active peripheral, keeping its connection,
    /// and drops every other managed peripheral. This is the hand-off at the
    /// end of pairing: the candidate that authenticated becomes the session's
    /// sensor without a disconnect in between.
    func adoptAsActive(_ peripheralManager: G7PeripheralManager) {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        managerQueue.sync {
            let done = managerActivity.begin("adoptAsActive"); defer { done() }
            managerQueue_stopScanning()

            for (identifier, other) in managedPeripherals where other !== peripheralManager {
                centralManager.cancelPeripheralConnection(other.peripheral)
                managedPeripherals.removeValue(forKey: identifier)
            }

            if activePeripheralManager !== peripheralManager {
                activePeripheralManager = peripheralManager
            }
            peripheralManager.delegate = self
            peripheralManager.reclaimPeripheral()
            managedPeripherals[peripheralManager.peripheral.identifier] = peripheralManager
        }
    }

    /// Cancels every managed peripheral's connection, not just the active one.
    /// The pairing run needs this: its candidates are never made active (there
    /// is no sensor ID yet), so `disconnect()` would leave them connected.
    func disconnectAll() {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        managerQueue.sync {
            let done = managerActivity.begin("disconnectAll"); defer { done() }
            managerQueue_stopScanning()

            for peripheralManager in managedPeripherals.values {
                centralManager.cancelPeripheralConnection(peripheralManager.peripheral)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, connectionEventDidOccur event: CBConnectionEvent, for peripheral: CBPeripheral) {
        managerQueue.async {
            let done = self.managerActivity.begin("connectionEventDidOccur"); defer { done() }
            if self.activePeripheralIdentifier == nil {
                // Our own link ending fires peerDisconnected; reconnecting on it kept an unidentified sensor busy.
                guard event == .peerConnected, peripheral.state == .disconnected else { return }
                self.log.default("Discovered peripheral from connectionEventDidOccur %{public}@", peripheral.identifier.uuidString)
                self.handleDiscoveredPeripheral(peripheral, peerConnected: true)
            } else if event == .peerConnected, peripheral.identifier == self.activePeripheralIdentifier,
                      peripheral.state == .disconnected {
                self.reconnectLog("Connecting on peer-connected event")
                self.handleDiscoveredPeripheral(peripheral)
            }
        }
    }

    private func managerQueue_scanForPeripheral() {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        // `didDisconnectPeripheral` always rescans, which keeps us alive for a
        // couple of seconds past release. A pairing run that has finished must
        // not start scanning again in that window: the sensor it just paired
        // admits one display, and the session manager is claiming it.
        guard delegate != nil else {
            log.default("Not scanning: no delegate")
            return
        }

        guard centralManager.state == .poweredOn else {
            schedulePoweredOnRecheck()
            return
        }

        poweredOnRecheckCount = 0

        let currentState = activePeripheral?.state ?? .disconnected
        guard currentState != .connected else {
            log.default("Not scanning: active peripheral is connected")
            return
        }

        if let arm = acquisitionArm {
            arm.scan()
            return
        }

        if let peripheralID = activePeripheralIdentifier, let peripheral = centralManager.retrievePeripherals(withIdentifiers: [peripheralID]).first {
            log.default("Retrieved peripheral %{public}@", peripheral.identifier.uuidString)
            handleDiscoveredPeripheral(peripheral)
        } else {
            if let peripheralID = activePeripheralIdentifier {
                log.default("Could not retrieve peripheral %{public}@; active peripheral %{public}@", peripheralID.uuidString, activePeripheral?.identifier.uuidString ?? "none")
            }
            for peripheral in centralManager.retrieveConnectedPeripherals(withServices: [
                SensorServiceUUID.advertisement.cbUUID,
                SensorServiceUUID.cgmService.cbUUID
            ]) {
                log.default("Found system-connected peripheral: %{public}@", peripheral.identifier.uuidString)
                handleDiscoveredPeripheral(peripheral)
            }
        }

        if activePeripheral == nil {
            log.default("Scanning for peripherals and listening for connection events")

            centralManager.registerForConnectionEvents(options: [CBConnectionEventMatchingOption.serviceUUIDs: [
                SensorServiceUUID.advertisement.cbUUID,
                SensorServiceUUID.cgmService.cbUUID
            ]])

            centralManager.scanForPeripherals(withServices: [
                    SensorServiceUUID.advertisement.cbUUID
                ],
                options: nil
            )
            delegate?.bluetoothManagerScanningStatusDidChange(self)
        }
    }

    /**

     Persistent connections don't seem to work with the transmitter shutoff: The OS won't re-wake the
     app unless it's scanning.

     The sleep gives the transmitter time to shut down, but keeps the app running.

     */
    /// CoreBluetooth lies about its state at creation: a central built while
    /// another is being torn down can report `.unknown` or even `.unsupported`
    /// and then never send a corrective `didUpdateState`, leaving the manager
    /// permanently convinced Bluetooth is unavailable. Poll our way out, and
    /// rebuild the central if the state stays stuck.
    private func schedulePoweredOnRecheck() {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        guard !poweredOnRecheckScheduled, delegate != nil else {
            return
        }
        poweredOnRecheckScheduled = true

        managerQueue.asyncAfter(deadline: .now() + G7BluetoothManager.poweredOnRecheckInterval) { [weak self] in
            guard let self = self else { return }
            let done = self.managerActivity.begin("poweredOnRecheck"); defer { done() }
            self.poweredOnRecheckScheduled = false

            guard self.delegate != nil else {
                return
            }
            guard self.centralManager.state != .poweredOn else {
                self.poweredOnRecheckCount = 0
                self.managerQueue_scanForPeripheral()
                return
            }

            self.poweredOnRecheckCount += 1
            self.log.default(
                "Bluetooth still %{public}@ after %{public}d rechecks",
                String(describing: self.centralManager.state.rawValue),
                self.poweredOnRecheckCount
            )

            let isStuckState = self.centralManager.state == .unknown || self.centralManager.state == .unsupported
            if isStuckState,
               self.poweredOnRecheckCount >= G7BluetoothManager.poweredOnRechecksBeforeRecreating,
               self.centralRecreationCount < G7BluetoothManager.maximumCentralRecreations,
               self.managedPeripherals.isEmpty
            {
                self.log.error("Recreating central manager stuck at %{public}@", String(describing: self.centralManager.state.rawValue))
                self.centralRecreationCount += 1
                self.poweredOnRecheckCount = 0
                self.centralManager.delegate = nil
                self.centralManager = self.makeCentralManager(queue: self.managerQueue)
            }

            self.schedulePoweredOnRecheck()
        }
    }

    /// To both the system log and the host's device log, so field reports show it.
    private func reconnectLog(_ line: String) {
        log.default("%{public}@", line)
        delegate?.bluetoothManager(self, logEvent: line)
    }

    /// Stock path only (no arm).
    private func resumeAfterLinkEnded(_ peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        reconnectLog("Rescanning after a 2 s sleep")
        holdLink(reason: "G7 reconnect", upTo: 10)
        managerQueue.asyncAfter(deadline: .now() + 2) {
            let done = self.managerActivity.begin("rescan"); defer { done() }
            self.managerQueue_scanForPeripheral()
            self.releaseLinkHold?()
            self.releaseLinkHold = nil
        }
    }

    private func holdLink(reason: String, upTo wait: TimeInterval) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        releaseLinkHold?()
        releaseLinkHold = holdProcess(reason: reason, upTo: wait) { [weak self] systemEnded in
            if systemEnded {
                self?.reconnectLog("System ended the hold for \(reason)")
            }
        }
    }

    // MARK: - Accessors

    var isScanning: Bool {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        var isScanning = false
        managerQueue.sync {
            isScanning = centralManager.isScanning
        }
        return isScanning
    }

    var isConnected: Bool {
        dispatchPrecondition(condition: .notOnQueue(managerQueue))

        var isConnected = false
        managerQueue.sync {
            isConnected = activePeripheral?.state == .connected
        }
        return isConnected
    }

    /// The manager already attached to this peripheral, if there is one. A
    /// candidate dropped from `managedPeripherals` on disconnect is still the
    /// peripheral's delegate, and may still have a handshake running; a
    /// second manager would take the delegate role from it, and its commands
    /// would never hear back.
    private func makeOrReusePeripheralManager(_ peripheral: CBPeripheral) -> G7PeripheralManager {
        if let existing = peripheral.delegate as? G7PeripheralManager {
            return existing
        }
        return makePeripheralManager(peripheral)
    }

    func makePeripheralManager(_ peripheral: CBPeripheral) -> G7PeripheralManager {
        let manager = G7PeripheralManager(peripheral: peripheral, configuration: .dexcomG7, centralManager: centralManager)
        manager.managerActivity = managerActivity
        manager.queueActivity.onSlow { [weak self] in self?.reconnectLog($0) }
        return manager
    }

    func handleDiscoveredPeripheral(_ peripheral: CBPeripheral, advertisementData: [String: Any] = [:], rssi: NSNumber = 127, peerConnected: Bool = false) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        if let delegate = delegate {
            switch delegate.bluetoothManager(self, shouldConnectPeripheral: peripheral, advertisementData: advertisementData, rssi: rssi) {
            case .makeActive:
                log.default("Making peripheral active: %{public}@", peripheral.identifier.uuidString)

                if let peripheralManager = activePeripheralManager {
                    if peripheralManager.peripheral.identifier != peripheral.identifier {
                        delegate.bluetoothManager(self, didAdoptPeripheral: peripheral.identifier)
                    }
                    peripheralManager.peripheral = peripheral
                } else {
                    activePeripheralManager = makeOrReusePeripheralManager(peripheral)
                    activePeripheralManager?.delegate = self
                }
                self.managedPeripherals[peripheral.identifier] = activePeripheralManager
                if let arm = acquisitionArm {
                    arm.found(peripheral)
                } else {
                    self.centralManager.connect(peripheral)
                }

            case .identify:
                if !peerConnected, peripheral.state == .disconnected,
                   let last = lastIdentifyConnect[peripheral.identifier],
                   Date().timeIntervalSince(last) < Self.identifyConnectInterval {
                    log.default("Not connecting to %{public}@: identify link less than %d s ago", peripheral.identifier.uuidString, Int(Self.identifyConnectInterval))
                    return
                }
                if peripheral.state == .disconnected {
                    lastIdentifyConnect[peripheral.identifier] = Date()
                }
                fallthrough

            case .connect:
                // Pairing hears repeat advertisements from the same candidate;
                // building a second manager for one peripheral leaves the first
                // as an orphaned delegate and loses handshake traffic.
                if let existingManager = self.managedPeripherals[peripheral.identifier] {
                    existingManager.peripheral = peripheral
                    if peripheral.state != .connected, peripheral.state != .connecting {
                        log.default("Reconnecting to peripheral: %{public}@", peripheral.identifier.uuidString)
                        self.centralManager.connect(peripheral)
                    }
                } else {
                    log.default("Connecting to peripheral: %{public}@", peripheral.identifier.uuidString)
                    let peripheralManager = makeOrReusePeripheralManager(peripheral)
                    peripheralManager.delegate = self
                    self.managedPeripherals[peripheral.identifier] = peripheralManager
                    self.centralManager.connect(peripheral)
                }
            case .ignore:
                break
            }
        }
    }

    override var debugDescription: String {
        return [
            "## BluetoothManager",
            activePeripheralManager.map(String.init(reflecting:)) ?? "No peripheral",
        ].joined(separator: "\n")
    }
}


extension G7BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let done = managerActivity.begin("didUpdateState"); defer { done() }

        activePeripheralManager?.centralManagerDidUpdateState(central)
        log.default("%{public}@: %{public}@", #function, String(describing: central.state.rawValue))

        switch central.state {
        case .poweredOn:
            managerQueue_handleRestoredPeripherals()
            managerQueue_scanForPeripheral()
        case .unknown, .unsupported:
            // Possibly CoreBluetooth's false report (see `schedulePoweredOnRecheck`): on a watch, a second
            // central claiming the restore identifier gets `.unsupported` and no corrective update. Waiting
            // for a scan request would wait for ever: nothing asks once this arrives.
            reconnectLog("Bluetooth reported \(central.state == .unknown ? "unknown" : "unsupported") to the sensor connection; rechecking")
            schedulePoweredOnRecheck()
            fallthrough
        case .resetting, .poweredOff, .unauthorized:
            fallthrough
        @unknown default:
            acquisitionArm?.radioDown()
            if central.isScanning {
                log.default("Stopping scan on central not powered on")
                central.stopScan()
            }
        }
        delegate?.bluetoothManagerScanningStatusDidChange(self)
    }

    // A daemon-held connect relaunches the app for the link; this is where the relaunch hands it back.
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let done = managerActivity.begin("willRestoreState"); defer { done() }

        guard delegate?.bluetoothManagerShouldAcceptRestoredPeripherals(self) ?? true else {
            log.default("Ignoring restored peripherals: delegate is not accepting them")
            return
        }

        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] {
            let line = "RESTORED by the system — relaunched for Bluetooth with \(peripherals.count) peripheral(s): "
                + peripherals.map { "\($0.name ?? "unnamed") state=\($0.state.rawValue)" }.joined(separator: ", ")
            log.default("%{public}@", line)
            delegate?.bluetoothManager(self, logEvent: line)
            if acquisitionArm != nil {
                for peripheral in peripherals {
                    log.default("Restoring peripheral from state: %{public}@", peripheral.identifier.uuidString)
                    handleDiscoveredPeripheral(peripheral)
                    acquisitionArm?.restored(peripheral)
                }
            } else {
                restoredPeripherals = peripherals
                if central.state == .poweredOn {
                    managerQueue_handleRestoredPeripherals()
                }
            }
        }
    }

    // CoreBluetooth drops a connect made before power-on, leaving a restored peripheral
    // connecting with no request behind it; a restored connected one gets no didConnect.
    private func managerQueue_handleRestoredPeripherals() {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        let peripherals = restoredPeripherals
        restoredPeripherals = []
        for peripheral in peripherals {
            log.default("Restoring peripheral from state: %{public}@", peripheral.identifier.uuidString)
            let wasManaged = managedPeripherals[peripheral.identifier] != nil
            handleDiscoveredPeripheral(peripheral)
            if !wasManaged, peripheral.state == .connected, peripheral != activePeripheral,
               managedPeripherals[peripheral.identifier] != nil {
                centralManager(centralManager, didConnect: peripheral)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        dispatchPrecondition(condition: .onQueue(managerQueue))

        log.default("%{public}@: %{public}@, data = %{public}@", #function, peripheral, String(describing: advertisementData))

        managerQueue.async {
            let done = self.managerActivity.begin("didDiscover"); defer { done() }
            self.handleDiscoveredPeripheral(peripheral, advertisementData: advertisementData, rssi: RSSI)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let done = managerActivity.begin("didConnect"); defer { done() }
        // Start discovery before anything else; a shared link can end within a couple of seconds.
        if acquisitionArm == nil, peripheral == activePeripheral, let peripheralManager = managedPeripherals[peripheral.identifier] {
            peripheralManager.startEarlySetup(subscribing: delegate?.bluetoothManagerEarlySubscriptions(self) ?? [])
        }

        acquisitionArm?.connected(peripheral)

        log.default("%{public}@: %{public}@", #function, peripheral)

        if peripheral == activePeripheral {
            if acquisitionArm == nil {
                holdLink(reason: "G7 link", upTo: 30)
            }
        }

        if let peripheralManager = managedPeripherals[peripheral.identifier] {
            peripheralManager.centralManager(central, didConnect: peripheral)

            if let delegate = delegate, case .poweredOn = centralManager.state, case .connected = peripheral.state {
                if delegate.bluetoothManager(self, readied: peripheralManager) {
                    managerQueue_stopScanning()
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let done = managerActivity.begin("didDisconnect"); defer { done() }
        log.default("%{public}@: %{public}@", #function, peripheral)
        // Ignore errors indicating the peripheral disconnected remotely, as that's expected behavior
        if let error = error as NSError?, CBError(_nsError: error).code != .peripheralDisconnected {
            log.error("%{public}@: %{public}@", #function, error)
            if let peripheralManager = activePeripheralManager {
                self.delegate?.bluetoothManager(self, readyingFailed: peripheralManager, with: error)
            }
        }

        if let peripheralManager = managedPeripherals[peripheral.identifier] {
            peripheralManager.endEarlySetup()
            let remoteDisconnect: Bool
            if let error = error as NSError?, CBError(_nsError: error).code == .peripheralDisconnected {
                remoteDisconnect = true
            } else {
                remoteDisconnect = false
            }
            self.delegate?.peripheralDidDisconnect(self, peripheralManager: peripheralManager, wasRemoteDisconnect: remoteDisconnect)
        }

        if peripheral != activePeripheral {
            managedPeripherals.removeValue(forKey: peripheral.identifier)
        }

        if acquisitionArm?.disconnected(peripheral, error: error) == true { return }
        resumeAfterLinkEnded(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        dispatchPrecondition(condition: .onQueue(managerQueue))
        let done = managerActivity.begin("didFailToConnect"); defer { done() }

        log.error("%{public}@: %{public}@", #function, String(describing: error))
        if let error = error, let peripheralManager = activePeripheralManager {
            self.delegate?.bluetoothManager(self, readyingFailed: peripheralManager, with: error)
        }

        if acquisitionArm?.failedToConnect(peripheral, error: error) == true { return }

        if peripheral != activePeripheral {
            managedPeripherals.removeValue(forKey: peripheral.identifier)
        }

        resumeAfterLinkEnded(peripheral)
    }
}


extension G7BluetoothManager: G7PeripheralManagerDelegate {
    func peripheralManager(_ manager: G7PeripheralManager, didReadRSSI RSSI: NSNumber, error: Error?) {
        delegate?.bluetoothManager(self, peripheralManager: manager, didReadRSSI: RSSI, error: error)
    }

    func peripheralManagerDidUpdateName(_ manager: G7PeripheralManager) {
    }

    func peripheralManagerDidConnect(_ manager: G7PeripheralManager) {
    }

    func completeConfiguration(for manager: G7PeripheralManager) throws {
    }

    func peripheralManager(_ manager: G7PeripheralManager, didUpdateValueFor characteristic: CBCharacteristic) {
        guard let value = characteristic.value else {
            return
        }

        switch CGMServiceCharacteristicUUID(rawValue: characteristic.uuid.uuidString.uppercased()) {
        case .none, .communication?, .certificate?:
            // The certificate characteristic only carries handshake payloads,
            // which the authenticator collects through an installed handler.
            return
        case .control?:
            self.delegate?.bluetoothManager(self, peripheralManager: manager, didReceiveControlResponse: value)
        case .backfill?:
            self.delegate?.bluetoothManager(self, didReceiveBackfillResponse: value)
        case .authentication?:
            self.delegate?.bluetoothManager(self, peripheralManager: manager, didReceiveAuthenticationResponse: value)
        }
    }
}
