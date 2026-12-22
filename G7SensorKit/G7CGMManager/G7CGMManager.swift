//
//  G7CGMManager.swift
//  CGMBLEKit
//
//  Created by Pete Schwamb on 9/24/22.
//  Copyright © 2022 LoopKit Authors. All rights reserved.
//

import Foundation
import HealthKit
import LoopKit
import os.log



public protocol G7StateObserver: AnyObject {
    func g7StateDidUpdate(_ state: G7CGMManagerState?)
    func g7ConnectionStatusDidChange()
}

/// What a manager passed its sensor by another controller still needs before it can read the sensor itself.
enum G7PassedSensorNeed {
    /// No pairing code for the sensor.
    case pairingCode
    /// The sensor did not accept the pairing code.
    case pairingCodeRejected
    /// A code, and no connection to the sensor yet.
    case firstConnection
    /// A code, and a link to the sensor is up: the sensor is checking the code.
    case checkingCode
    /// The sensor accepted the code and its link is up: the system's Bluetooth pairing request is showing on
    /// this device, or will once the app is on screen, and has to be accepted.
    case pairingAcceptance
}

public class G7CGMManager: CGMManager {
    public var inSignalLoss: Bool = false
    
    public var isInoperable: Bool {
        cgmManagerStatus.isInoperable
    }
    
    private let log = OSLog(category: "G7CGMManager")

    /// How long to wait for communication to resume after a suspected session end
    /// before forgetting the sensor and scanning for a new one. BLE handshake
    /// failures are indistinguishable from a stopped session at disconnect time;
    /// readings normally resume on the sensor's next 5-minute connection cycle.
    var suspectedSessionEndGracePeriod: TimeInterval = TimeInterval(minutes: 15)

    public var state: G7CGMManagerState {
        return lockedState.value
    }

    private func setState(_ changes: (_ state: inout G7CGMManagerState) -> Void) -> Void {
        return setStateWithResult(changes)
    }

    @discardableResult
    private func mutateState(_ changes: (_ state: inout G7CGMManagerState) -> Void) -> G7CGMManagerState {
        return setStateWithResult({ (state) -> G7CGMManagerState in
            changes(&state)
            return state
        })
    }

    private func setStateWithResult<ReturnType>(_ changes: (_ state: inout G7CGMManagerState) -> ReturnType) -> ReturnType {
        var oldValue: G7CGMManagerState!
        var returnType: ReturnType!
        let newValue = lockedState.mutate { (state) in
            oldValue = state
            returnType = changes(&state)
        }

        if oldValue != newValue {
            delegate.notify { delegate in
                await delegate?.cgmManagerDidUpdateState(self)
                delegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
            }

            g7StateObservers.forEach { (observer) in
                observer.g7StateDidUpdate(newValue)
            }
            notifyStatusObservers()
        }

        return returnType
    }
    private let lockedState: Locked<G7CGMManagerState>

    /// Whether this run has taken back a signal-loss alert that an earlier
    /// build may have left scheduled. Done on the first reading, when the
    /// delegate is known to be set.
    private var didRetractLegacySignalLoss = false
    /// The unfinished-pairing alert is up; retracted at the next reading.
    private var pairingUnfinishedAlertPending = false

    /// Sends readings to Dexcom Share while an account is signed in.
    private var shareUploader: G7ShareUploader?

    private let g7StateObservers = WeakSynchronizedSet<G7StateObserver>()

    private let statusObservers = WeakSynchronizedSet<CGMManagerStatusObserver>()

    /// A link to the sensor is up, from its connection to its disconnection, readings or not.
    private let lockedLinkUp = Locked(false)
    var isLinkUp: Bool { lockedLinkUp.value }

    /// The handshake on the link now up reached its bond step: the system's pairing request is showing,
    /// or will once the app is on screen. Cleared by the bond and by the link closing.
    private let lockedAwaitingPairingAcceptance = Locked(false)
    var isAwaitingPairingAcceptance: Bool { lockedAwaitingPairingAcceptance.value }

    /// For a manager passed its sensor by another controller (a watch): what it still needs before it can
    /// read the sensor by itself. It can once it holds its own key and the sensor has confirmed its
    /// Bluetooth bond: a manager built for another sensor, or from a new code, starts with neither, and a
    /// key without the bond gets no readings. Such a manager always reads directly, whether the phone runs
    /// alongside the Dexcom app or connects directly; alongside the Dexcom app the phone has no key to pass
    /// on, so the pairing code has to be entered in Loop's G7 settings on the phone.
    var passedSensorNeed: G7PassedSensorNeed? {
        let state = self.state
        guard state.configuredByAnotherController else { return nil }
        if state.sharedKey == nil {
            guard state.pairingCode != nil else { return .pairingCode }
            if state.pairingCodeRejected { return .pairingCodeRejected }
        } else if !state.bondPending {
            return nil
        }
        if isAwaitingPairingAcceptance { return .pairingAcceptance }
        return isLinkUp ? .checkingCode : .firstConnection
    }

    /// What status observers were last told: they hear only of a change.
    private let lockedReportedStatus = Locked<(status: CGMManagerStatus, searching: Bool, note: String?)?>(nil)

    /// When each delivery still waiting on Loop was handed over, oldest first.
    private let lockedReadingsAwaitingLoop = Locked<[Date]>([])

    public weak var cgmManagerDelegate: CGMManagerDelegate? {
        get {
            return delegate.delegate
        }
        set {
            delegate.delegate = newValue
        }
    }

    private let delegate = WeakSynchronizedDelegate<CGMManagerDelegate>()

    public var providesBLEHeartbeat: Bool = true

    // Only the Dexcom app writes to HealthKit while we eavesdrop on its session
    public var managedDataInterval: TimeInterval? {
        return state.sessionMode == .eavesdropping ? .hours(3) : nil
    }

    public var shouldSyncToRemoteService: Bool {
        return true
    }

    public var glucoseDisplay: GlucoseDisplayable? {
        return latestReading
    }

    public var isScanning: Bool {
        return sensor.isScanning
    }

    public var isConnected: Bool {
        return sensor.isConnected
    }

    public var sensorName: String? {
        return state.sensorID
    }

    public var sensorActivatedAt: Date? {
        return state.activatedAt
    }

    public var lifetime: TimeInterval {
        if let sessionLength = state.extendedVersion?.sessionLength {
            return sessionLength - G7Sensor.gracePeriod
        } else {
            return G7Sensor.defaultLifetime
        }
    }

    public var warmupDuration: TimeInterval {
        state.extendedVersion?.warmupDuration ?? G7Sensor.defaultWarmupDuration
    }

    public var sensorExpiresAt: Date? {
        guard let activatedAt = sensorActivatedAt else {
            return nil
        }
        return activatedAt.addingTimeInterval(lifetime)
    }

    public var sensorEndsAt: Date? {
        guard let activatedAt = sensorActivatedAt else {
            return nil
        }
        return activatedAt.addingTimeInterval(lifetime + G7Sensor.gracePeriod)
    }


    public var sensorFinishesWarmupAt: Date? {
        guard let activatedAt = sensorActivatedAt else {
            return nil
        }
        return activatedAt.addingTimeInterval(warmupDuration)
    }

    public var latestReading: G7GlucoseMessage? {
        return state.latestReading
    }

    public var lastConnect: Date? {
        return state.latestConnect
    }

    public var latestReadingTimestamp: Date? {
        return state.latestReadingTimestamp
    }

    /// One session, and one Bluetooth central inside it, for the manager's
    /// lifetime. Pairing reconfigures it in place.
    public let sensor: G7Sensor

    /// A session is valid while there is a sensor that can still deliver
    /// readings. Loop withholds closed loop without one, and refreshes its
    /// status display when this changes.
    public var cgmManagerStatus: LoopKit.CGMManagerStatus {
        let hasValidSensorSession: Bool
        switch lifecycleState {
        case .unpaired, .searching, .expired, .failed:
            hasValidSensorSession = false
        case .connecting, .warmup, .ok, .gracePeriod:
            // A manager passed its sensor by another controller has no readings to expect until it holds
            // its own key and Bluetooth bond; `shortStatusNote` says what it still needs.
            hasValidSensorSession = passedSensorNeed == nil
        }
        return CGMManagerStatus(hasValidSensorSession: hasValidSensorSession, lastCommunicationDate: lastConnect, device: device)
    }

    public var lifecycleState: G7SensorLifecycleState {
        if state.sensorID == nil {
            // A failed sensor is let go so its replacement can be found, but the
            // failure stays the status until a new sensor is adopted or paired.
            let failedSensorNotReplaced = state.sensorFailedAlertIssuedFor != nil
            guard state.sessionMode == .direct else {
                return failedSensorNotReplaced ? .failed : .searching
            }
            if state.sharedKey != nil || state.pairingCode != nil {
                return .connecting
            }
            return failedSensorNotReplaced ? .failed : .unpaired
        }
        if let sensorEndsAt = sensorEndsAt, sensorEndsAt.timeIntervalSinceNow < 0 {
            return .expired
        }
        if let algorithmState = latestReading?.algorithmState {
            if algorithmState.isInWarmup {
                return .warmup
            }
            if algorithmState.sensorFailed {
                return .failed
            }
        }
        if let sensorExpiresAt = sensorExpiresAt, sensorExpiresAt.timeIntervalSinceNow < 0 {
            return .gracePeriod
        }
        return .ok
    }


    public func fetchNewDataIfNeeded(_ completion: @escaping (LoopKit.CGMReadingResult) -> Void) {
        sensor.resumeScanning()
        completion(.noData)
    }

    /// Creates a manager that watches a session the Dexcom app owns.
    ///
    /// The fallback for someone who cannot pair, typically because they are
    /// mid-session on a sensor whose code they no longer have. Prefer
    /// `init(pairingCode:peripheralIdentifier:sharedKey:)`.
    public convenience init() {
        self.init(sessionMode: .eavesdropping)
    }

    /// A manager with no sensor yet. Created at the start of setup, so the
    /// CGM exists and its device log carries the pairing from the first line;
    /// `applyPairingResult` completes it.
    public convenience init(sessionMode: G7SessionMode, displayType: G7DisplayType = .phone) {
        var state = G7CGMManagerState()
        state.sessionMode = sessionMode
        state.displayType = displayType
        self.init(state: state, sensor: G7Sensor(mode: sessionMode, credentials: state.sensorCredentials, displayType: displayType))
    }

    /// Creates a manager for a sensor that has just been paired directly.
    ///
    /// With a `handoff`, the session is built around the central the pairing
    /// run used and takes over its authenticated connection, so the first
    /// reading arrives now rather than on the sensor's next advertisement.
    public convenience init(pairingCode: String, peripheralIdentifier: UUID?, sharedKey: Data?, handoff: G7PairingHandoff? = nil, displayType: G7DisplayType = .phone) {
        var state = G7CGMManagerState()
        state.sessionMode = .direct
        state.pairingCode = pairingCode
        state.peripheralIdentifier = peripheralIdentifier
        state.sharedKey = sharedKey
        state.pairedAt = Date()
        state.displayType = displayType

        let sensor: G7Sensor
        if let handoff = handoff {
            sensor = G7Sensor(mode: .direct, credentials: state.sensorCredentials, bluetoothManager: handoff.bluetoothManager, displayType: displayType)
        } else {
            sensor = G7Sensor(mode: .direct, credentials: state.sensorCredentials, displayType: displayType)
        }
        self.init(state: state, sensor: sensor)

        if let handoff = handoff {
            sensor.adoptAuthenticatedConnection(handoff.peripheralManager)
        }
    }

    public required convenience init?(rawState: RawStateValue) {
        let state = G7CGMManagerState(rawValue: rawState)
        self.init(state: state, sensor: G7Sensor(mode: state.sessionMode, credentials: state.sensorCredentials, displayType: state.displayType))
        sensor.needsVersionInfo = state.extendedVersion == nil || state.transmitterVersion == nil
        if let latest = state.latestReadingTimestamp {
            sensor.noteLatestReading(at: latest)
        }
    }

    /// PluginConfigurationSharing: read the sensor another controller follows, directly.
    public required convenience init?(adopting configuration: SharedPluginConfiguration, localState: [String: Any]?) {
        let state = G7CGMManagerState.adopted(from: configuration.state)
        self.init(adopted: state, sensor: G7Sensor(mode: .direct, credentials: state.sensorCredentials,
                                                   displayType: state.displayType))
    }

    /// Asks the sensor for its version, as a restored manager does, so the session length is known.
    convenience init(adopted state: G7CGMManagerState, sensor: G7Sensor) {
        self.init(state: state, sensor: sensor)
        sensor.needsVersionInfo = state.extendedVersion == nil || state.transmitterVersion == nil
    }

    /// Scanning for a sensor this manager has never connected to.
    public var isSearchingForSensor: Bool { sensor.isSearchingForSensor }

    /// Which of the sensor's display slots this app takes. A phone by
    /// default; a watch app takes its own, alongside the phone's.
    public var displayType: G7DisplayType {
        sensor.displayType
    }

    init(state: G7CGMManagerState, sensor: G7Sensor) {
        lockedState = Locked(state)
        self.sensor = sensor
        sensor.delegate = self
        if state.shareUsername != nil, let credentials = G7ShareCredentialStore().load() {
            startShareUploader(credentials: credentials, uploadedThrough: state.shareUploadedThrough)
        }
        sensor.latestReadingDate = state.latestReadingTimestamp
        // A calibration entered before the app was last terminated is still owed to the sensor.
        if let calibration = state.calibration, calibration.outcome == .pending {
            sensor.calibrate(glucose: calibration.glucose, at: calibration.enteredAt)
        }
        // A grace period may have been in flight when the app was last terminated.
        restorePendingSuspectedSessionEnd()
    }


    /// How this manager gets its readings.
    public var sessionMode: G7SessionMode {
        state.sessionMode
    }

    // MARK: - The pairing code another controller needs (entered here; travels in the export)

    public enum WatchPairingCodeStatus: Equatable { case noSensor, needsCode, saved }

    /// The Read on Apple Watch setting: the host passes this sensor to its watch only while it is on.
    public var isWatchDirectReadEnabled: Bool { state.watchDirectReadEnabled }

    public func setWatchDirectReadEnabled(_ enabled: Bool) {
        guard enabled != state.watchDirectReadEnabled else { return }
        mutateState { $0.watchDirectReadEnabled = enabled }
        logDeviceCommunication("direct-read: Read on Apple Watch turned \(enabled ? "on" : "off")", type: .connection)
    }

    /// The current sensor's code state, for the settings row. The phone keeps its own session
    /// mode; the code is what the watch needs to read this sensor when the phone is away.
    public var watchPairingCodeStatus: WatchPairingCodeStatus {
        guard state.sensorID != nil else { return .noSensor }
        return state.pairingCode == nil ? .needsCode : .saved
    }

    /// The user entered the current sensor's 4-digit pairing code for the watch. Returns false
    /// if it is not 4 digits.
    @discardableResult
    public func setWatchPairingCode(_ code: String) -> Bool {
        let digits = String(code.filter { $0.isNumber }.prefix(4))
        guard G7PairingService.isValidPairingCode(digits) else { return false }
        mutateState { $0.pairingCode = digits }
        logDeviceCommunication("direct-read: pairing code saved for the watch (\(state.sensorID ?? "sensor"))", type: .connection)
        return true
    }

    /// Adopts the result of a pairing run, switching to direct mode.
    ///
    /// Used both to upgrade an eavesdropping session and to re-pair after
    /// replacing a sensor, so it deliberately forgets the previous sensor's
    /// identity: which physical sensor was just paired is not knowable until
    /// it reports a reading, and the first one re-establishes activation time
    /// and identity anyway.
    ///
    /// The session object and its Bluetooth central survive; the pairing run
    /// borrowed that same central, and `handoff` carries the connection it
    /// authenticated so the session can continue on it.
    /// Switches the session to direct authentication with the sensor just
    /// paired. `sensorName` is the paired peripheral's name, taken from the
    /// hand-off when there is one; when it names the sensor already being
    /// followed (an eavesdropper pairing with its own sensor), the session
    /// keeps its identity, readings and alerts and only the mode changes.
    /// Otherwise the current sensor is closed out and kept as the previous
    /// one, and the new sensor's identity is learned from its first reading.
    public func applyPairingResult(pairingCode: String, peripheralIdentifier: UUID?, sharedKey: Data?, authenticity: G7SensorAuthenticity = .unverified, handoff: G7PairingHandoff? = nil, sensorName: String? = nil) {
        let pairedName = sensorName ?? handoff?.peripheralManager.peripheral.name
        let isSameSensor: Bool
        if let pairedName = pairedName, let currentID = state.sensorID, G7Sensor.isSensorName(pairedName) {
            isSameSensor = pairedName.suffix(2) == currentID.suffix(2)
        } else {
            isSameSensor = false
        }

        cancelSuspectedSessionEndScan()

        if isSameSensor {
            logDeviceCommunication("Paired directly with \(state.sensorID!), the sensor already being followed; switching out of eavesdropping mode and keeping its session.", type: .connection)
        } else {
            logDeviceCommunication("Paired with a sensor directly; switching out of eavesdropping mode.", type: .connection)
            retractAllLifecycleAlerts()
            recordSensorEndIfNeeded()
            archiveCurrentSensor(reason: .replaced)
        }

        let newState = mutateState { state in
            state.sessionMode = .direct
            state.pairedAt = Date()
            state.sensorFailureMessage = nil
            state.sensorFailedAt = nil
            state.pairingCode = pairingCode
            state.peripheralIdentifier = peripheralIdentifier
            state.sharedKey = sharedKey
            state.sensorAuthenticity = authenticity
            state.simulatedSensorWarningSuppressed = false
            state.lastAuthenticationFailure = nil
            state.lastAuthenticationFailureDate = nil
            if !isSameSensor {
                state.calibration = nil
                state.calibrationBounds = nil
                state.calibrationBoundsDate = nil
                state.sensorID = nil
                state.activatedAt = nil
                state.extendedVersion = nil
                state.transmitterVersion = nil
                state.latestReading = nil
                state.latestReadingTimestamp = nil
                state.lifecycleAlertsScheduledFor = nil
                state.sensorFailedAlertIssuedFor = nil
                state.sensorEndRecordedFor = nil
            }
        }

        sensor.reconfigure(mode: .direct, credentials: newState.sensorCredentials)
        sensor.latestReadingDate = newState.latestReadingTimestamp
        if let handoff = handoff {
            assert(handoff.bluetoothManager === sensor.bluetoothManager, "pairing must borrow the session's central")
            sensor.adoptAuthenticatedConnection(handoff.peripheralManager)
        } else {
            sensor.resumeScanning()
        }
    }

    /// Goes back to reading through the Dexcom app's session with the same
    /// sensor. The stored key is dropped, so the Dexcom app's pairing takes
    /// the phone's slot; the pairing code is kept for switching back. Loop
    /// stops uploading to Dexcom Share while the Dexcom app does it.
    public func switchToDexcomAppMode() {
        guard state.sessionMode == .direct else { return }
        logDeviceCommunication("Switching to the Dexcom app's session; dropping the stored key and the connection", type: .connection)
        cancelSuspectedSessionEndScan()
        let newState = mutateState { state in
            state.sessionMode = .eavesdropping
            state.sharedKey = nil
            state.lastAuthenticationFailure = nil
            state.lastAuthenticationFailureDate = nil
            // What the direct session learned about the sensor goes with it;
            // the Dexcom app's session reports its own once it is up.
            state.pairedAt = nil
            state.transmitterVersion = nil
            state.extendedVersion = nil
            state.calibration = nil
            state.calibrationBounds = nil
            state.calibrationBoundsDate = nil
        }
        sensor.dropConnection()
        sensor.reconfigure(mode: .eavesdropping, credentials: newState.sensorCredentials)
        sensor.latestReadingDate = newState.latestReadingTimestamp
        sensor.resumeScanning()
    }

    public var rawState: RawStateValue {
        return state.rawValue
    }

    public var debugDescription: String {
        let lines = [
            "## G7CGMManager",
            "sensorID: \(String(describing: state.sensorID))",
            "activatedAt: \(String(describing: state.activatedAt))",
            "transmitterVersion: \(String(describing: state.transmitterVersion))",
            "extendedVersion: \(String(describing: state.extendedVersion))",
            "latestReading: \(String(describing: state.latestReading))",
            "latestReadingTimestamp: \(String(describing: state.latestReadingTimestamp))",
            "latestConnect: \(String(describing: state.latestConnect))",
            "sessionMode: \(state.sessionMode.rawValue)",
            "hasSharedKey: \(state.sharedKey != nil)",
            "hasPairingCode: \(state.pairingCode != nil)",
            "peripheralIdentifier: \(String(describing: state.peripheralIdentifier))",
            "lifecycleState: \(lifecycleState)",
            "lifecycleAlertsScheduledFor: \(String(describing: state.lifecycleAlertsScheduledFor))",
            "sensorFailedAlertIssuedFor: \(String(describing: state.sensorFailedAlertIssuedFor))",
            "lastAuthenticationFailure: \(String(describing: state.lastAuthenticationFailure))",
            "hasDelegate: \(cgmManagerDelegate != nil)",
            "pairedAt: \(String(describing: state.pairedAt))",
            "sensorFailure: \(String(describing: state.sensorFailureMessage)) at \(String(describing: state.sensorFailedAt))",
            "previousSensor: \(String(describing: state.previousSensor?.rawValue))",
            "calibrationAdviceSeen: \(state.calibrationAdviceSeen)",
            sensor.bluetoothManager.managerActivity.summary,
            sensor.bluetoothManager.peripheralActivitySummary,
            "readingsAwaitingLoop: \(lockedReadingsAwaitingLoop.value)",
        ]
        return lines.joined(separator: "\n")
    }

    public func acknowledgeAlert(alertIdentifier: Alert.AlertIdentifier) async throws { }

    public func getSoundBaseURL() -> URL? { return nil }
    public func getSounds() -> [Alert.Sound] { return [] }

    public let pluginIdentifier: String = "G7CGMManager"

    /// The model of the sensor in use, once one is known. G7 until then; the
    /// three models share one plugin and one protocol.
    public var sensorModel: G7SensorModel {
        state.sensorID.flatMap(G7SensorModel.init(advertisedName:)) ?? .g7
    }

    public var localizedTitle: String {
        sensorModel.localizedTitle
    }

    public let isOnboarded = true   // No distinction between created and onboarded

    public var appURL: URL? {
        return nil
    }

    public func scanForNewSensor() {
        forgetSensor(reason: .replaced)
    }

    private func forgetSensor(reason: G7SensorRecord.EndReason) {
        cancelSuspectedSessionEndScan()
        if reason == .failed {
            // The failure alert stays up until a new sensor is adopted.
            G7LifecycleAlert.allCases.filter { $0 != .sensorFailed }.forEach(retractLifecycleAlert)
        } else {
            retractAllLifecycleAlerts()
        }
        recordSensorEndIfNeeded()
        archiveCurrentSensor(reason: reason)

        logDeviceCommunication("Forgetting existing sensor and starting scan for new sensor.", type: .connection)

        mutateState { state in
            state.sensorID = nil
            state.activatedAt = nil
            state.extendedVersion = nil
            state.transmitterVersion = nil
            // Only ever valid for the sensor being forgotten. Keeping them
            // would make every candidate fail its handshake.
            state.pairingCode = nil
            state.sharedKey = nil
            state.peripheralIdentifier = nil
            state.lifecycleAlertsScheduledFor = nil
            state.sensorEndRecordedFor = nil
            state.pairedAt = nil
            state.sensorFailureMessage = nil
            state.sensorFailedAt = nil
        }
        sensor.scanForNewSensor()
    }

    private var device: HKDevice? {
        // A simulated sensor must be unmistakable wherever a reading lands —
        // HealthKit and anything syncing from it, like Nightscout — so the
        // emulator is never taken for a real Dexcom. We mark the manufacturer
        // and model, and drop Dexcom's real UDI rather than claim it.
        let simulated = state.sensorAuthenticity == .simulated
        return HKDevice(
            name: state.sensorID ?? "Unknown",
            manufacturer: simulated ? "g7sim (Simulator)" : "Dexcom",
            model: simulated ? "\(sensorModel.displayName) Simulator" : sensorModel.displayName,
            hardwareVersion: nil,
            firmwareVersion: state.transmitterVersion?.firmwareVersion,
            softwareVersion: "CGMBLEKit" + String(G7SensorKitVersionNumber),
            localIdentifier: nil,
            udiDeviceIdentifier: simulated ? nil : "00386270001863"
        )
    }

    /// Hide the simulated-sensor settings warning. For development
    /// screenshots; the per-reading HealthKit metadata stays marked.
    public func suppressSimulatedSensorWarning() {
        mutateState { $0.simulatedSensorWarningSuppressed = true }
    }

    /// Record that the calibration advice has been read, so later
    /// calibrations skip straight to the entry page.
    public func markCalibrationAdviceSeen() {
        mutateState { $0.calibrationAdviceSeen = true }
    }

    public func logDeviceCommunication(_ message: String, type: DeviceLogEntryType = .send) {
        self.cgmManagerDelegate?.deviceManager(self, logEventForDeviceIdentifier: state.sensorID, type: type, message: message, completion: nil)
    }

    private func updateDelegate(with result: CGMReadingResult) {
        let handedOver = Date()
        _ = lockedReadingsAwaitingLoop.mutate { $0.append(handedOver) }
        delegate.notify { delegate in
            await delegate?.cgmManager(self, hasNew: result)
            _ = self.lockedReadingsAwaitingLoop.mutate { if !$0.isEmpty { $0.removeFirst() } }
            let took = Date().timeIntervalSince(handedOver)
            if took >= 10 {
                self.logDeviceCommunication(String(format: "Loop took %.1f s to accept readings handed over at %@", took, String(describing: handedOver)), type: .connection)
            }
        }
    }
}

extension G7CGMManager {
    /// Tears the session down and retracts every alert before Loop drops
    /// this manager.
    ///
    /// Alerts outlive the manager: Loop's alert store keeps them for its whole
    /// cache window, and at launch it replays any past-due delayed alert as
    /// immediate until the user acknowledges it. A deleted CGM's scheduled
    /// expiry reminders would keep firing for weeks (LibreLoop #13). The
    /// retractions are awaited before the delegate is asked to delete us.
    public func delete() async {
        cancelSuspectedSessionEndScan()
        // A manager passed its configuration lets go of the sensor and nothing more: the sensor's
        // lifecycle and records belong to the controller that passed it.
        if state.configuredByAnotherController {
            sensor.stopScanning()
        } else {
            signOutOfShare()
            sensor.stopScanning()
            recordSensorEndIfNeeded()
            archiveCurrentSensor(reason: .deleted)
        }
        let delegate = cgmManagerDelegate
        for alert in G7LifecycleAlert.allCases {
            await delegate?.retractAlert(identifier: alert.identifier(managerIdentifier: pluginIdentifier))
        }
        await delegate?.cgmManagerWantsDeletion(self)
    }

    // MARK: - Session events

    /// Keeps the current sensor as `previousSensor` before it is let go, the
    /// way the pump plugins keep their previous pod: what it was, how and
    /// when it was paired, and how it ended.
    private func archiveCurrentSensor(reason: G7SensorRecord.EndReason) {
        guard let sensorID = state.sensorID else {
            return
        }
        let record = G7SensorRecord(
            sensorID: sensorID,
            pairingCode: state.pairingCode,
            serialNumber: state.transmitterVersion?.serialNumberString,
            firmwareVersion: state.transmitterVersion?.firmwareVersion,
            pairedAt: state.pairedAt,
            activatedAt: state.activatedAt,
            sessionLength: state.extendedVersion?.sessionLength,
            warmupDuration: state.extendedVersion?.warmupDuration,
            endedAt: Date(),
            endReason: reason,
            failureMessage: state.sensorFailureMessage,
            failedAt: state.sensorFailedAt
        )
        mutateState { state in
            state.previousSensor = record
        }
    }

    /// The serial number is unique to the sensor; the advertised name (DXCMxx) is only a fallback.
    private func eventDeviceIdentifier(sensorID: String) -> String {
        state.transmitterVersion?.serialNumberString ?? sensorID
    }

    /// How long a sensor start waits for the serial number before it is recorded without one.
    static let sensorStartSerialWait = TimeInterval(minutes: 10)

    /// Records the current sensor's `sensorStart` once its serial number is known, or without
    /// it once `sensorStartSerialWait` has passed, or right away when `force` is set.
    private func recordPendingSensorStart(force: Bool = false) {
        guard let sensorID = state.sensorID,
              state.sensorStartPendingFor == sensorID,
              let activatedAt = state.activatedAt
        else {
            return
        }
        let serialNumber = state.transmitterVersion?.serialNumberString
        if !force, serialNumber == nil, let since = state.sensorStartPendingSince, Date().timeIntervalSince(since) < Self.sensorStartSerialWait {
            return
        }
        let event = PersistedCgmEvent(
            date: activatedAt,
            type: .sensorStart,
            deviceIdentifier: eventDeviceIdentifier(sensorID: sensorID),
            expectedLifetime: lifetime + G7Sensor.gracePeriod,
            warmupPeriod: warmupDuration
        )
        delegate.notify { delegate in
            await delegate?.cgmManager(self, hasNew: [event])
        }
        mutateState { state in
            state.sensorStartPendingFor = nil
            state.sensorStartPendingSince = nil
        }
    }

    /// Records a `sensorIssue` when the reading's state lacks reliable glucose and differs from
    /// the last one recorded for this sensor. A reliable reading clears it, so a state that
    /// returns after recovery is recorded again.
    private func recordSensorIssueIfChanged(_ message: G7GlucoseMessage) {
        guard let sensorID = state.sensorID else {
            return
        }
        let issue = message.algorithmState.hasReliableGlucose ? nil : message.algorithmState.description
        let reported = state.sensorIssueReportedFor == sensorID ? state.reportedSensorIssue : nil
        guard issue != reported else {
            return
        }
        mutateState { state in
            state.sensorIssueReportedFor = sensorID
            state.reportedSensorIssue = issue
        }
        guard let issue else {
            return
        }
        let activationDate = sensor.activationDate ?? state.activatedAt
        let event = PersistedCgmEvent(
            date: activationDate?.addingTimeInterval(TimeInterval(message.glucoseTimestamp)) ?? Date(),
            type: .sensorIssue,
            deviceIdentifier: eventDeviceIdentifier(sensorID: sensorID),
            error: CgmEventError(code: issue, isFatal: message.algorithmState.sensorFailed)
        )
        delegate.notify { delegate in
            await delegate?.cgmManager(self, hasNew: [event])
        }
    }

    /// Closes the current sensor's session in Loop's CGM event history, once.
    /// Paired with the `sensorStart` recorded at discovery, so the history
    /// brackets each session; Loop tolerates a missing end, which is why this
    /// is also safe to call speculatively when a sensor is forgotten.
    private func recordSensorEndIfNeeded(failureMessage: String? = nil) {
        guard let sensorID = state.sensorID, state.sensorEndRecordedFor != sensorID else {
            return
        }
        recordPendingSensorStart(force: true)
        let event = PersistedCgmEvent(
            date: Date(),
            type: .sensorEnd,
            deviceIdentifier: eventDeviceIdentifier(sensorID: sensorID),
            failureMessage: failureMessage
        )
        delegate.notify { delegate in
            await delegate?.cgmManager(self, hasNew: [event])
        }
        mutateState { state in
            state.sensorEndRecordedFor = sensorID
        }
    }

    // MARK: - Lifecycle alerts

    /// A manager passed its sensor by another controller raises only its own pairing request: the sensor's
    /// lifecycle belongs to the controller that passed it, which raises the rest.
    private func issueLifecycleAlert(_ alert: G7LifecycleAlert, trigger: Alert.Trigger = .immediate) {
        guard !state.configuredByAnotherController || alert == .pairingRequest else { return }
        let loopAlert = alert.alert(managerIdentifier: pluginIdentifier, trigger: trigger)
        switch trigger {
        case .delayed(let interval):
            logDeviceCommunication("Scheduling alert \(alert.rawValue) in \(Int(interval))s", type: .connection)
        default:
            logDeviceCommunication("Issuing alert \(alert.rawValue)", type: .connection)
        }
        delegate.notify { delegate in
            await delegate?.issueAlert(loopAlert)
        }
    }

    private func retractLifecycleAlert(_ alert: G7LifecycleAlert) {
        let identifier = alert.identifier(managerIdentifier: pluginIdentifier)
        delegate.notify { delegate in
            await delegate?.retractAlert(identifier: identifier)
        }
    }

    private func retractPairingRequestAlert() {
        guard state.configuredByAnotherController else { return }
        retractLifecycleAlert(.pairingRequest)
    }

    private func retractAllLifecycleAlerts() {
        G7LifecycleAlert.allCases.forEach(retractLifecycleAlert)
    }

    /// (Re)schedules the session-timed alerts for the current sensor and
    /// lifetime. Cheap to call often: nothing is issued unless the sensor or
    /// its lifetime changed since the last time, which is what makes a
    /// 15-day sensor's later extended-version report reschedule correctly
    /// without every relaunch re-issuing the same notifications.
    private func scheduleSessionTimedAlerts() {
        guard let sensorID = state.sensorID, let expiresAt = sensorExpiresAt, let endsAt = sensorEndsAt else {
            return
        }
        let key = "\(sensorID)|\(expiresAt.timeIntervalSince1970)"
        guard state.lifecycleAlertsScheduledFor != key else {
            return
        }

        G7LifecycleAlert.sessionTimed.forEach(retractLifecycleAlert)
        for (alert, delay) in G7LifecycleAlertSchedule.delays(sensorExpiresAt: expiresAt, sensorEndsAt: endsAt, now: Date()) {
            issueLifecycleAlert(alert, trigger: .delayed(interval: delay))
        }
        mutateState { state in
            state.lifecycleAlertsScheduledFor = key
        }
    }

    private func raiseSensorFailedAlertIfNeeded(for message: G7GlucoseMessage) {
        guard message.algorithmState.sensorFailed, let sensorID = state.sensorID,
              state.sensorFailedAlertIssuedFor != sensorID
        else {
            return
        }
        issueLifecycleAlert(.sensorFailed)
        mutateState { state in
            state.sensorFailedAlertIssuedFor = sensorID
            state.sensorFailureMessage = String(describing: message.algorithmState)
            state.sensorFailedAt = Date()
        }
        recordSensorEndIfNeeded(failureMessage: String(describing: message.algorithmState))
    }

    // MARK: - G7StateObserver

    public func addStateObserver(_ observer: G7StateObserver, queue: DispatchQueue) {
        g7StateObservers.insert(observer, queue: queue)
    }

    public func removeStateObserver(_ observer: G7StateObserver) {
        g7StateObservers.removeElement(observer)
    }

    // MARK: - CGMManagerStatusObserver

    public func addStatusObserver(_ observer: CGMManagerStatusObserver, queue: DispatchQueue) {
        statusObservers.insert(observer, queue: queue)
    }

    public func removeStatusObserver(_ observer: CGMManagerStatusObserver) {
        statusObservers.removeElement(observer)
    }

    /// On a change of the status, or of the search or the note, which live in the sensor.
    private func notifyStatusObservers() {
        let status = cgmManagerStatus
        let reported = (status: status, searching: isSearchingForSensor, note: shortStatusNote)
        var changed = false
        lockedReportedStatus.mutate { last in
            if let previous = last, previous.status == reported.status,
               previous.searching == reported.searching, previous.note == reported.note { return }
            last = reported
            changed = true
        }
        guard changed else { return }
        statusObservers.forEach { $0.cgmManager(self, didUpdate: status) }
    }
}

extension G7CGMManager: G7SensorDelegate {
    public func sensor(_ sensor: G7Sensor, didDiscoverNewSensor name: String, activatedAt: Date, peripheralIdentifier: UUID) -> Bool {
        // A failed or ended sensor keeps advertising, and the scan for its replacement finds it again.
        if let previous = state.previousSensor, previous.endReason.isFinal, previous.sensorID == name,
           let previousActivation = previous.activatedAt, abs(previousActivation.timeIntervalSince(activatedAt)) < .minutes(1) {
            logDeviceCommunication("Ignoring \(name): its session already ended (\(previous.endReason.rawValue))", type: .connection)
            return false
        }

        logDeviceCommunication("New sensor \(name) discovered, activated at \(activatedAt)", type: .connection)

        if let failedSensor = state.sensorFailedAlertIssuedFor, failedSensor != name {
            retractLifecycleAlert(.sensorFailed)
            mutateState { $0.sensorFailedAlertIssuedFor = nil }
        }

        let shouldSwitchToNewSensor = true
        // While eavesdropping, a held code was for another controller, and it belonged to the sensor
        // just replaced: it goes, and the user is asked for the new one while it is in hand.
        let watchCodeToReplace = !state.configuredByAnotherController && state.sessionMode == .eavesdropping
            && state.pairingCode != nil && state.sensorID != name

        if shouldSwitchToNewSensor {
            sensor.cancelPendingCalibration()
            mutateState { state in
                if watchCodeToReplace {
                    state.pairingCode = nil
                    state.sharedKey = nil
                }
                state.sensorID = name
                state.activatedAt = activatedAt
                state.calibration = nil
                state.calibrationBounds = nil
                state.calibrationBoundsDate = nil
                state.peripheralIdentifier = peripheralIdentifier
                if state.pairedAt == nil {
                    state.pairedAt = Date()
                }
                state.sensorStartPendingFor = name
                state.sensorStartPendingSince = Date()
            }
            recordPendingSensorStart()
            scheduleSessionTimedAlerts()
            if watchCodeToReplace {
                let content = Alert.Content(
                    title: String(format: LocalizedString("New Sensor %1$@", comment: "Alert title asking for a new G7's pairing code for the watch (1: sensor name)"), name),
                    body: LocalizedString("Enter its pairing code in the Dexcom G7 settings so the watch can read it without your phone. The code is shown in the Dexcom app.", comment: "Alert body asking for a new G7's pairing code for the watch"),
                    acknowledgeActionButtonLabel: LocalizedString("OK", comment: "Alert acknowledgment button label"))
                let alert = Alert(identifier: Alert.Identifier(managerIdentifier: pluginIdentifier, alertIdentifier: "directRead.codeNeeded"),
                                  foregroundContent: content, backgroundContent: content, trigger: .immediate)
                delegate.notify { delegate in
                    await delegate?.issueAlert(alert)
                }
            }
        }

        return shouldSwitchToNewSensor
    }

    public func sensor(_ sensor: G7Sensor, didAuthenticateWith sharedKey: Data, deviceName: String?, authenticity: G7SensorAuthenticity) {
        logDeviceCommunication("Authenticated with the sensor directly (authenticity: \(authenticity.rawValue)).", type: .connection)
        mutateState { state in
            state.sharedKey = sharedKey
            state.sensorAuthenticity = authenticity
            state.peripheralIdentifier = sensor.credentials.peripheralIdentifier
            state.lastAuthenticationFailure = nil
            state.lastAuthenticationFailureDate = nil
            state.pairingCodeRejected = false
        }
    }

    public func sensor(_ sensor: G7Sensor, didAdoptPeripheral identifier: UUID?) {
        mutateState { state in
            state.peripheralIdentifier = identifier
        }
    }

    public func sensorStatusDidChange(_ sensor: G7Sensor) {
        notifyStatusObservers()
    }

    public func sensorDidInvalidateSharedKey(_ sensor: G7Sensor) {
        logDeviceCommunication("The saved sensor key is no longer accepted; the next connection will pair again.", type: .connection)
        mutateState { state in
            state.sharedKey = nil
        }
    }

    public func sensor(_ sensor: G7Sensor, bondIsConfirmed confirmed: Bool) {
        if confirmed {
            lockedAwaitingPairingAcceptance.value = false
        }
        if state.bondPending == confirmed {
            mutateState { $0.bondPending = !confirmed }
            if confirmed { retractPairingRequestAlert() }
            logDeviceCommunication(confirmed
                ? "The sensor confirmed this device's Bluetooth bond"
                : "This device has no Bluetooth bond with the sensor yet: no readings until its pairing request is accepted", type: .connection)
        }
        notifyStatusObservers()
    }

    public func sensorBondMayBeGone(_ sensor: G7Sensor) {
        guard !state.bondPending else { return }
        mutateState { $0.bondPending = true }
        logDeviceCommunication("The system cancelled the waiting connection, as it does when the sensor is forgotten in Bluetooth settings: the bond counts as missing until the sensor confirms it", type: .connection)
        notifyStatusObservers()
    }

    /// The handshake reaches its bond step only when the sensor said this device's bond is missing, so the
    /// bond is pending from here, before the handshake ends: with the app on screen it ends only once the
    /// pairing request is answered or the link closes.
    public func sensorIsAwaitingPairingAcceptance(_ sensor: G7Sensor) {
        lockedAwaitingPairingAcceptance.value = true
        if state.configuredByAnotherController {
            issueLifecycleAlert(.pairingRequest)
        }
        if !state.bondPending {
            mutateState { $0.bondPending = true }
            logDeviceCommunication("This device has no Bluetooth bond with the sensor yet: no readings until its pairing request is accepted", type: .connection)
        }
        notifyStatusObservers()
    }

    public func sensorPairingDidNotFinish(_ sensor: G7Sensor) {
        logDeviceCommunication("The last pairing did not finish (its Bluetooth bond was never confirmed); the next connection pairs again, with the app open", type: .connection)
        pairingUnfinishedAlertPending = true
        issueLifecycleAlert(.pairingUnfinished)
    }

    public func sensor(_ sensor: G7Sensor, didReceive transmitterVersion: TransmitterVersionMessage) {
        mutateState { state in
            state.transmitterVersion = transmitterVersion
        }
        recordPendingSensorStart()
        shareUploader?.serial = transmitterVersion.serialNumberString
        shareUploader?.uploadNow()
    }

    // MARK: - Dexcom Share

    /// The signed-in Share account, if any.
    public var shareAccount: (username: String, server: G7ShareServer)? {
        guard let username = state.shareUsername, let server = state.shareServer else { return nil }
        return (username, server)
    }

    public var shareUploadStatus: G7ShareUploadStatus {
        G7ShareUploadStatus(
            lastUploadAt: state.shareLastUploadAt,
            lastError: state.shareLastError,
            lastErrorAt: state.shareLastErrorAt,
            pendingCount: shareUploader?.status.pendingCount ?? 0
        )
    }

    /// Verifies the credentials with the service, keeps them, and starts
    /// uploading. Throws the service's refusal if they are wrong.
    public func signInToShare(_ credentials: G7ShareCredentials) async throws {
        let client = G7ShareClient(credentials: credentials)
        try await client.signIn()
        try G7ShareCredentialStore().save(credentials)
        mutateState { state in
            state.shareUsername = credentials.username
            state.shareServer = credentials.server
            state.shareUploadedThrough = nil
            state.shareLastUploadAt = nil
            state.shareLastError = nil
            state.shareLastErrorAt = nil
        }
        logDeviceCommunication("Signed in to Dexcom Share as \(credentials.username) (\(credentials.server.rawValue))", type: .connection)
        startShareUploader(credentials: credentials, uploadedThrough: nil, client: client)
    }

    public func signOutOfShare() {
        guard state.shareUsername != nil || shareUploader != nil else { return }
        shareUploader = nil
        G7ShareCredentialStore().delete()
        mutateState { state in
            state.shareUsername = nil
            state.shareServer = nil
            state.shareUploadedThrough = nil
            state.shareLastUploadAt = nil
            state.shareLastError = nil
            state.shareLastErrorAt = nil
        }
        logDeviceCommunication("Signed out of Dexcom Share", type: .connection)
    }

    private func startShareUploader(credentials: G7ShareCredentials, uploadedThrough: Date?, client: G7ShareClient? = nil) {
        let shareClient = client ?? G7ShareClient(credentials: credentials)
        shareClient.logHandler = { [weak self] message in
            self?.logDeviceCommunication("Dexcom Share: " + message, type: .connection)
        }
        let uploader = G7ShareUploader(client: shareClient, uploadedThrough: uploadedThrough)
        uploader.serial = state.transmitterVersion?.serialNumberString
        uploader.onLog = { [weak self] message in
            self?.logDeviceCommunication(message, type: .connection)
        }
        uploader.onStatusChange = { [weak self] status, uploadedThrough in
            self?.mutateState { state in
                state.shareUploadedThrough = uploadedThrough
                state.shareLastUploadAt = status.lastUploadAt
                state.shareLastError = status.lastError
                state.shareLastErrorAt = status.lastErrorAt
            }
        }
        shareUploader = uploader
        // Recent readings that have not been sent yet.
        if let latest = state.latestReading, let latestDate = state.latestReadingTimestamp, let glucose = latest.glucose, latest.hasReliableGlucose, !latest.glucoseIsDisplayOnly {
            uploader.enqueue([G7ShareReading(date: latestDate, glucose: Int(glucose), trend: latest.trendType)])
        }
    }

    // MARK: - Calibration

    /// The latest calibration entered for this sensor.
    public var calibration: G7CalibrationRecord? {
        state.calibration
    }

    /// Whether a calibration is still waiting for the sensor's next connection.
    public var hasPendingCalibration: Bool {
        sensor.queuedCalibration != nil
    }

    /// Whether the sensor will take a calibration right now: a direct session
    /// with a live, warmed-up sensor. The sensor refuses them during warmup.
    public var canCalibrate: Bool {
        sessionMode == .direct && lifecycleState == .ok
    }

    /// Hands a meter glucose (mg/dL, taken at `date`) to the sensor on its
    /// next connection. Replaces any calibration still waiting.
    /// The value is also emitted right away as a user-entered glucose
    /// sample, timestamped when it was taken, whatever the sensor decides.
    public func calibrate(glucose: UInt16, at date: Date = Date()) {
        logDeviceCommunication("Calibration \(glucose) mg/dL entered; queued for the sensor's next connection", type: .connection)
        mutateState { state in
            state.calibration = G7CalibrationRecord(glucose: glucose, enteredAt: date)
        }
        sensor.calibrate(glucose: glucose, at: date)
        updateDelegate(with: .newData([calibrationSample(glucose: glucose, date: date)]))
    }

    /// The entered meter value as a user-entered sample, at the time it was taken.
    private func calibrationSample(glucose: UInt16, date: Date) -> NewGlucoseSample {
        NewGlucoseSample(
            date: date,
            quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: Double(min(max(glucose, GlucoseLimits.minimum), GlucoseLimits.maximum))),
            condition: nil,
            trend: nil,
            trendRate: nil,
            isDisplayOnly: false,
            wasUserEntered: true,
            syncIdentifier: calibrationSyncIdentifier(glucose: glucose, date: date),
            device: device
        )
    }

    /// Its own namespace, so a calibration never dedup-collides with a sensor reading.
    private func calibrationSyncIdentifier(glucose: UInt16, date: Date) -> String {
        "calibration \(state.sensorID ?? "unknown") \(date.timeIntervalSince1970) \(glucose)"
    }

    public func cancelPendingCalibration() {
        sensor.cancelPendingCalibration()
        logDeviceCommunication("Queued calibration cancelled", type: .connection)
        mutateState { state in
            if state.calibration?.outcome == .pending {
                state.calibration = nil
            }
        }
    }

    public func sensor(_ sensor: G7Sensor, didReceiveCalibrationResponse response: G7CalibrateRxMessage) {
        mutateState { state in
            state.calibration?.outcome = response.accepted
                ? .accepted(at: Date())
                : .rejected(status: response.status, at: Date())
        }
    }

    public func sensor(_ sensor: G7Sensor, didDiscardStaleCalibrationEnteredAt date: Date) {
        mutateState { state in
            if state.calibration?.outcome == .pending, state.calibration?.enteredAt == date {
                state.calibration?.outcome = .expired(at: Date())
            }
        }
    }

    public func sensor(_ sensor: G7Sensor, didReadCalibrationBounds bounds: G7CalibrationBoundsMessage) {
        mutateState { state in
            state.calibrationBounds = bounds
            state.calibrationBoundsDate = Date()
            if case .accepted = state.calibration?.outcome {
                state.calibration?.processingStatus = bounds.processingStatus
            }
        }
        // Folding a calibration in takes the sensor a reading or two; keep
        // asking on each connection until it says it is done.
        if bounds.processingStatus == .inProgress {
            sensor.requestCalibrationBounds()
        }
    }

    public func sensor(_ sensor: G7Sensor, didReceive extendedVersion: ExtendedVersionMessage) {
        mutateState { state in
            state.extendedVersion = extendedVersion
        }
        // A 15-day sensor moves its expiry out; the timed alerts follow it.
        scheduleSessionTimedAlerts()
    }

    public func sensorDidConnect(_ sensor: G7Sensor, name: String) {
        lockedLinkUp.value = true
        mutateState { state in
            state.latestConnect = Date()
        }
        logDeviceCommunication("Sensor connected", type: .connection)
    }

    public func sensorDisconnected(_ sensor: G7Sensor, suspectedEndOfSession: Bool) {
        lockedLinkUp.value = false
        if lockedAwaitingPairingAcceptance.value {
            // Unanswered: the next connection asks again.
            lockedAwaitingPairingAcceptance.value = false
            retractPairingRequestAlert()
        }
        notifyStatusObservers()
        logDeviceCommunication("Sensor disconnected: suspectedEndOfSession=\(suspectedEndOfSession)", type: .connection)
        if suspectedEndOfSession {
            scheduleScanAfterSuspectedSessionEnd()
        }
    }

    /// A connection line from the bluetooth manager, into the host's device log.
    public func sensor(_ sensor: G7Sensor, logEvent line: String) {
        logDeviceCommunication(line, type: .connection)
    }

    /// A disconnect before authentication usually means the session was stopped,
    /// but the same signature occurs on transient BLE handshake failures, where
    /// forgetting the sensor immediately causes a long re-discovery outage.
    /// Instead, keep tracking the current sensor and only scan for a new one if
    /// communication does not resume within the grace period.
    private func scheduleScanAfterSuspectedSessionEnd() {
        // `suspectedSessionEndAt` is the single record of a live grace period: it
        // says whether one is running, identifies it, and survives termination.
        guard state.suspectedSessionEndAt == nil else {
            logDeviceCommunication("Suspected session end during active grace period; original deadline unchanged.", type: .connection)
            return
        }

        let graceStart = Date()
        mutateState { state in
            state.suspectedSessionEndAt = graceStart
        }

        logDeviceCommunication("Suspected session end; waiting \(suspectedSessionEndGracePeriod.minutes) minutes for communication to resume before scanning for new sensor.", type: .connection)
        scheduleGraceExpiry(graceStart: graceStart, after: suspectedSessionEndGracePeriod)
    }

    private func scheduleGraceExpiry(graceStart: Date, after delay: TimeInterval) {
        // Wall-clock deadline: a mach-time deadline pauses while the device
        // sleeps, which could postpone detection of a genuinely ended session.
        // Not cancellable, and does not need to be -- the expiry re-reads
        // `suspectedSessionEndAt` and no-ops unless it still owns the window.
        DispatchQueue.global(qos: .utility).asyncAfter(wallDeadline: .now() + delay) { [weak self] in
            self?.handleSuspectedSessionEndGraceExpiry(graceStart: graceStart)
        }
    }

    func handleSuspectedSessionEndGraceExpiry(graceStart: Date) {
        // Cleared by resumed communication, or replaced by a later grace period.
        guard state.suspectedSessionEndAt == graceStart else {
            logDeviceCommunication("Communication received during suspected session end grace period; keeping sensor.", type: .connection)
            return
        }

        // A manager passed its configuration does not decide the sensor ended: the controller that
        // passed it does, and its next export carries the replacement. Keep reading this one.
        if state.configuredByAnotherController {
            logDeviceCommunication("No sensor communication since suspected session end; keeping the sensor this manager was passed.", type: .connection)
            mutateState { $0.suspectedSessionEndAt = nil }
            sensor.resumeScanning()
            return
        }

        logDeviceCommunication("No sensor communication since suspected session end.", type: .connection)
        scanForNewSensor()
    }

    /// Clearing the marker is the cancellation: a pending expiry finds a grace
    /// start that is no longer current and does nothing.
    private func cancelSuspectedSessionEndScan() {
        // Guarded because this runs on every glucose and backfill message, and
        // mutateState notifies observers and persists.
        guard state.suspectedSessionEndAt != nil else { return }
        mutateState { state in
            state.suspectedSessionEndAt = nil
        }
    }

    /// Re-establish a grace period that was in flight when the app was last
    /// terminated. The expiry is dispatched in memory and does not survive, so
    /// without this a genuinely ended session would be tracked forever -- the
    /// sensor never advertises again and nothing re-arms the scan.
    private func restorePendingSuspectedSessionEnd() {
        guard let graceStart = state.suspectedSessionEndAt else { return }

        // Normally resumed communication has already cleared the marker. This
        // covers the case where that clear was not persisted before we exited.
        if let latestReadingTimestamp = state.latestReadingTimestamp, latestReadingTimestamp > graceStart {
            cancelSuspectedSessionEndScan()
            return
        }

        let remaining = graceStart.addingTimeInterval(suspectedSessionEndGracePeriod).timeIntervalSinceNow
        guard remaining > 0 else {
            // The window elapsed while we were not running, with nothing heard since. The expiry
            // decides as it would have live, so a passed manager keeps its sensor here too.
            logDeviceCommunication("Grace period for suspected session end expired while app was not running.", type: .connection)
            handleSuspectedSessionEndGraceExpiry(graceStart: graceStart)
            return
        }

        logDeviceCommunication("Resuming suspected session end grace period; \(Int(remaining / 60)) minutes remaining.", type: .connection)
        scheduleGraceExpiry(graceStart: graceStart, after: remaining)
    }

    public func sensor(_ sensor: G7Sensor, logComms comms: String) {
        logDeviceCommunication(comms, type: .receive)
    }

    public func sensor(_ sensor: G7Sensor, log message: String, type: DeviceLogEntryType) {
        logDeviceCommunication(message, type: type)
    }


    /// A refusal the user can act on, as opposed to the timeouts a flaky link
    /// produces every so often.
    private func authenticationFailureDescription(for error: Error) -> String? {
        switch error {
        case G7AuthenticatorError.rejected(_, .noAppKey):
            // Recovered unattended by the session; nothing for the user to do.
            return nil
        case G7AuthenticatorError.rejected, G7AuthenticatorError.challengeMismatch, G7AuthenticatorError.unexpectedResponse, G7AuthenticatorError.storedKeyNotBonded:
            return String(describing: error)
        default:
            return nil
        }
    }

    public func sensor(_ sensor: G7Sensor, didError error: Error) {
        if let description = authenticationFailureDescription(for: error) {
            let isNew = state.lastAuthenticationFailure == nil
            // With no key, a challenge mismatch means the code is not this sensor's (`G7AuthenticatorError`).
            let codeRejected: Bool
            if case G7AuthenticatorError.challengeMismatch = error { codeRejected = state.sharedKey == nil } else { codeRejected = false }
            mutateState { state in
                state.lastAuthenticationFailure = description
                state.lastAuthenticationFailureDate = Date()
                if codeRejected, state.configuredByAnotherController { state.pairingCodeRejected = true }
            }
            if isNew {
                issueLifecycleAlert(.connectionRefused)
            }
        }
        logDeviceCommunication("Sensor error \(error)", type: .error)
    }

    public func sensor(_ sensor: G7Sensor, didRead message: G7GlucoseMessage) {
        if state.lastAuthenticationFailure != nil || state.pairingCodeRejected {
            mutateState { state in
                state.lastAuthenticationFailure = nil
                state.lastAuthenticationFailureDate = nil
                state.pairingCodeRejected = false
            }
            retractLifecycleAlert(.connectionRefused)
        }
        if pairingUnfinishedAlertPending {
            pairingUnfinishedAlertPending = false
            retractLifecycleAlert(.pairingUnfinished)
        }
        if !didRetractLegacySignalLoss {
            didRetractLegacySignalLoss = true
            retractLifecycleAlert(.signalLoss)
        }
        recordSensorIssueIfChanged(message)
        raiseSensorFailedAlertIfNeeded(for: message)
        recordPendingSensorStart()

        // Receiving any glucose message proves the session is still active.
        cancelSuspectedSessionEndScan()

        guard message != latestReading else {
            logDeviceCommunication("Sensor reading duplicate: \(message)", type: .error)
            updateDelegate(with: .noData)
            return
        }

        if message.algorithmState.sensorFailed {
            logDeviceCommunication("Detected failed sensor... scanning for new sensor.", type: .receive)
            forgetSensor(reason: .failed)
        }

        if message.algorithmState == .known(.sessionEnded) {
            logDeviceCommunication("Detected session ended... scanning for new sensor.", type: .receive)
            forgetSensor(reason: .sessionEnded)
        }


        guard let activationDate = sensor.activationDate else {
            logDeviceCommunication("Unable to process sensor reading without activation date.", type: .error)
            return
        }

        logDeviceCommunication("Sensor didRead \(message)", type: .receive)

        let latestReadingTimestamp = activationDate.addingTimeInterval(TimeInterval(message.glucoseTimestamp))

        mutateState { state in
            state.latestReading = message
            state.latestReadingTimestamp = latestReadingTimestamp
            // A sensor passed in by identity may never pass through discovery, the only other place
            // this is latched. Without it every reading is named "invalid".
            if state.configuredByAnotherController, state.activatedAt == nil { state.activatedAt = activationDate }
        }

        guard let glucose = message.glucose else {
            updateDelegate(with: .noData)
            return
        }

        guard message.hasReliableGlucose else {
            updateDelegate(with: .error(AlgorithmError.unreliableState(message.algorithmState)))
            return
        }

        let unit = LoopUnit.milligramsPerDeciliter
        let quantity = LoopQuantity(unit: unit, doubleValue: Double(min(max(glucose, GlucoseLimits.minimum), GlucoseLimits.maximum)))

        // While eavesdropping the Dexcom app uploads the readings itself.
        if !message.glucoseIsDisplayOnly, state.sessionMode == .direct {
            shareUploader?.enqueue([G7ShareReading(date: latestReadingTimestamp, glucose: Int(glucose), trend: message.trendType)])
        }

        updateDelegate(with: .newData([
            NewGlucoseSample(
                date: latestReadingTimestamp,
                quantity: quantity,
                condition: message.condition,
                trend: message.trendType,
                trendRate: message.trendRate,
                isDisplayOnly: message.glucoseIsDisplayOnly,
                // user-entered marks a manual entry; this is a device reading.
                wasUserEntered: false,
                syncIdentifier: generateSyncIdentifier(timestamp: message.glucoseTimestamp),
                device: device
            )
        ]))
    }

    private func generateSyncIdentifier(timestamp: UInt32) -> String {
        guard let activatedAt = state.activatedAt, let sensorID = state.sensorID else {
            return "invalid"
        }

        return "\(activatedAt.timeIntervalSince1970.hours) \(sensorID) \(timestamp)"
    }

    public func sensor(_ sensor: G7Sensor, didReadBackfill backfill: [G7BackfillMessage]) {
        // Backfill likewise proves the session is still active.
        cancelSuspectedSessionEndScan()

        for msg in backfill {
            logDeviceCommunication("Sensor didReadBackfill \(msg)", type: .receive)
        }

        guard let activationDate = sensor.activationDate else {
            log.error("Unable to process backfill without activation date.")
            return
        }

        // A backfill record can be the newest reading we hold, when the
        // sensor's reply to the reading request itself was lost. It keeps
        // the session current and the signal-loss alert armed just as a
        // live reading would.
        if let newest = backfill.map({ $0.timestamp }).max() {
            let newestDate = activationDate.addingTimeInterval(TimeInterval(newest))
            if newestDate > (state.latestReadingTimestamp ?? .distantPast) {
                mutateState { state in
                    state.latestReadingTimestamp = newestDate
                }
            }
        }

        let unit = LoopUnit.milligramsPerDeciliter

        let samples = backfill.compactMap { entry -> NewGlucoseSample? in
            guard let glucose = entry.glucose else {
                return nil
            }

            guard entry.hasReliableGlucose else {
                logDeviceCommunication("Backfill reading unreliable: \(entry)", type: .receive)
                return nil
            }

            let quantity = LoopQuantity(unit: unit, doubleValue: Double(min(max(glucose, GlucoseLimits.minimum), GlucoseLimits.maximum)))

            return NewGlucoseSample(
                date: activationDate.addingTimeInterval(TimeInterval(entry.timestamp)),
                quantity: quantity,
                condition: entry.condition,
                trend: entry.trendType,
                trendRate: entry.trendRate,
                isDisplayOnly: entry.glucoseIsDisplayOnly,
                wasUserEntered: false,
                syncIdentifier: generateSyncIdentifier(timestamp: entry.timestamp),
                device: device,
                isBackfill: true
            )
        }

        if state.sessionMode == .direct {
            shareUploader?.enqueue(backfill.compactMap { entry in
            guard let glucose = entry.glucose, entry.hasReliableGlucose, !entry.glucoseIsDisplayOnly else { return nil }
            return G7ShareReading(date: activationDate.addingTimeInterval(TimeInterval(entry.timestamp)), glucose: Int(glucose), trend: entry.trendType)
        })
        }

        updateDelegate(with: .newData(samples))
    }

    public func sensorConnectionStatusDidUpdate(_ sensor: G7Sensor) {
        g7StateObservers.forEach { (observer) in
            observer.g7ConnectionStatusDidChange()
        }
    }
}

extension G7BackfillMessage {
    public var trendRate: LoopQuantity? {
        guard let trend = trend else {
            return nil
        }
        return LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: trend)
    }
}

extension G7GlucoseMessage: GlucoseDisplayable {
    public var isStateValid: Bool {
        return hasReliableGlucose
    }

    public var trendRate: LoopQuantity? {
        guard let trend = trend else {
            return nil
        }
        return LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: trend)
    }

    public var glucoseQuantity: LoopQuantity? {
        guard let glucose = glucose else {
            return nil
        }
        return LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: Double(glucose))
    }

    public var isLocal: Bool {
        return true
    }

    public var glucoseRangeCategory: LoopKit.GlucoseRangeCategory? {
        guard let glucose = glucose else {
            return nil
        }

        if glucose < GlucoseLimits.minimum {
            return .belowRange
        } else if glucose > GlucoseLimits.maximum {
            return .aboveRange
        } else {
            return nil
        }
    }
}

extension G7CGMManager: ShareableDeviceControl {
    public func exportConfiguration() -> SharedPluginConfiguration {
        SharedPluginConfiguration(managerIdentifier: pluginIdentifier, asOf: Date(), state: state.sharedState)
    }

    /// The user's Read on Apple Watch setting.
    public var isConfigurationSharingEnabled: Bool { isWatchDirectReadEnabled }

    /// The controller that passed this manager its configuration moved to a different sensor or code:
    /// take it on here, as a pairing does on the phone, keeping the session and its central.
    /// A manager the user set up on this device keeps its own sensor.
    public func adoptConfiguration(_ configuration: SharedPluginConfiguration) {
        guard state.configuredByAnotherController else { return }
        cancelSuspectedSessionEndScan()
        let newState = mutateState { state in
            state = G7CGMManagerState.adopted(from: configuration.state)
        }
        logDeviceCommunication("The phone's sensor changed to \(newState.sensorID ?? "an unnamed sensor"); following it on the same connection", type: .connection)
        sensor.switchSensor(credentials: newState.sensorCredentials)
    }
}
