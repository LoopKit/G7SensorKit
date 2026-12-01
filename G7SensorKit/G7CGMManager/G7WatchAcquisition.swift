//
//  G7WatchAcquisition.swift
//  G7SensorKit
//
//  watchOS target only. The watch app sleeps between readings, its background scanning is
//  rationed, and a reconnect into the sensor's advertising tail counts against it, so the stock
//  rescan after every close does not work there. G7BluetoothManager hands its acquisition steps
//  to this arm; elsewhere there is no arm and the stock steps run.
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import CoreBluetooth
import Foundation
import os.log

/// The watch's one acquisition design: a single daemon-held request per burst, re-lodged after each
/// close by holding the process 35 s past link-up, then a plain connect (measured 33 in 33). State
/// restoration relaunches the app for each link. Runs on the bluetooth manager's queue.
final class G7WatchAcquisition: G7AcquisitionArm {
    /// Link-up → the ~3.5-s read, the sensor's close, and its 20–24-s advertising tail all sit inside
    /// 35 s. A request that lands after this never reconnects into the tail. Don't shorten it or connect
    /// sooner: the sensor drops a link made while it advertises for another display, watchOS counts that as
    /// a poor connection, and after enough of them connects only at very high signal strength. The
    /// CoreBluetooth start-delay option doesn't help: it doesn't seem to work on the watch.
    static let tailClearanceSeconds: TimeInterval = 35
    /// The sensor's own cadence: one reading every 300 s.
    static let period: TimeInterval = 300
    static let missedBurstsBeforeBootstrap = 3
    /// One full window plus jitter: a scan pass that cannot span a burst proves nothing.
    static let bootstrapScanCap: TimeInterval = 330
    /// OmnipodKit's heartbeatFailureBackoffSeconds.
    static let refusalBackoffSeconds: TimeInterval = 30
    /// A didFailToConnect this soon after the call is the daemon declining the request itself.
    static let synchronousRefusalWindow: TimeInterval = 2

    /// How long the hold keeps the process, counted from link-up; never below half a second.
    static func holdWait(sinceLinkUp: TimeInterval) -> TimeInterval {
        max(0.5, tailClearanceSeconds - sinceLinkUp)
    }
    /// The hold before the next plain connect; nil = past the clearance, nothing to wait for.
    static func relodgeHold(sinceLinkUp: TimeInterval) -> TimeInterval? {
        sinceLinkUp < tailClearanceSeconds ? holdWait(sinceLinkUp: sinceLinkUp) : nil
    }
    enum FailureAction: Equatable { case backOff(TimeInterval), relodge }
    /// A synchronous refusal waits before asking again. A late failure (the request went live and
    /// could not connect) re-lodges through the arm.
    static func onConnectFailure(sinceLodge: TimeInterval) -> FailureAction {
        sinceLodge < synchronousRefusalWindow ? .backOff(refusalBackoffSeconds) : .relodge
    }
    /// Whole bursts elapsed since `reference` (the last reading, or the last bootstrap pass).
    static func missedBursts(since reference: Date?, now: Date = Date()) -> Int {
        reference.map { max(0, Int(now.timeIntervalSince($0) / period)) } ?? 0
    }

    private unowned let manager: G7BluetoothManager
    private let log = OSLog(category: "G7BluetoothManager")

    /// didConnect stamp; the tail clearance counts from here.
    private var linkUpAt: Date?
    /// Exactly one daemon-held request in flight.
    private var lodged = false
    private var lodgedAt: Date?
    /// A hold-then-connect is running; its end lodges.
    private var holdPending = false
    /// The one scan pass.
    private var bootstrapPass = false
    private var bootstrapTimer: DispatchSourceTimer?
    /// When the last bootstrap pass started: a silent sensor is scanned for once per three bursts.
    private var lastBootstrapAt: Date?
    /// The last reading's sensor timestamp, for the 3-miss test. Seeded at launch from the
    /// manager's persisted `latestReadingTimestamp`.
    private var lastReadingAt: Date?
    /// Misses count from here at the earliest: a request this manager never lodged can't have missed a
    /// burst. A fresh manager otherwise counted from a long-stale saved reading and scanned at once.
    private let startedAt = Date()
    /// A restored connect or close is being cancelled; its follow-up lodges.
    private var settlingRestoredPeripheral = false
    private var settlingRestoredClose = false
    /// Counts sensors let go of. A hold, settle or backoff started for an earlier sensor stands down
    /// when it comes back.
    private var epoch = 0

    init(manager: G7BluetoothManager) {
        self.manager = manager
    }

    private var central: CBCentralManager { manager.centralManager }
    private var queue: DispatchQueue { manager.managerQueue }

    private func watchLog(_ line: String) {
        log.default("[g7-watch] %{public}@", line)
        manager.delegate?.bluetoothManager(manager, logEvent: "[g7-watch] " + line)      // into the host's device log
    }

    // MARK: - Hooks

    /// The stock scan entry on the watch (poweredOn, resumeScanning, after a forget or a bootstrap
    /// pass).
    func scan() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard central.state == .poweredOn else { return }
        guard let id = manager.activePeripheralIdentifier,
              let peripheral = central.retrievePeripherals(withIdentifiers: [id]).first else {
            startBootstrapPass(reason: "no adopted peripheral")
            return
        }
        adopt(peripheral)
        // Three bursts missed with a request standing: presume the identifier stale and scan once.
        // A pass restarts the count, so an absent sensor is scanned for once per three bursts.
        let reference = [lastReadingAt, lastBootstrapAt, startedAt].compactMap { $0 }.max()
        let missed = G7WatchAcquisition.missedBursts(since: reference)
        if !bootstrapPass, peripheral.state != .connected, missed >= G7WatchAcquisition.missedBurstsBeforeBootstrap {
            if peripheral.state == .connecting { central.cancelPeripheralConnection(peripheral) }
            lodged = false; lodgedAt = nil
            startBootstrapPass(reason: "\(missed) bursts missed on the lodged request")
            return
        }
        let sinceLinkUp = linkUpAt.map { Date().timeIntervalSince($0) } ?? .infinity
        relodge(peripheral, sinceLinkUp: sinceLinkUp, why: "acquisition armed")
    }

    func found(_ peripheral: CBPeripheral) {
        lodge(peripheral, why: "adopted on discovery")   // handles .connecting/.connected/no-code
    }

    func connected(_ peripheral: CBPeripheral) {
        // A link to a sensor already let go of (its connect completed as the cancel went out) is not ours:
        // it must not end the search for the new one.
        guard peripheral.identifier == manager.activePeripheralIdentifier else { return }
        let waited = lodgedAt.map { Date().timeIntervalSince($0) }
        lodged = false; lodgedAt = nil
        linkUpAt = Date()
        // A linked sensor is not searched for, and one we can authenticate needs no code. A pass the radio ended
        // (radioDown) never reaches endBootstrapPass, and a code that arrived by reconfigure clears only on a lodge.
        manager.setIsSearchingForSensor(false)
        if manager.delegate?.bluetoothManagerCanAuthenticate(manager) ?? true { manager.setNeedsCodeForSensor(nil) }
        if bootstrapPass { endBootstrapPass(reason: "connected") }
        watchLog(String(format: "link up %@ %@ · pid %d", peripheral.name ?? "unnamed",
                        waited.map { String(format: "%.0f s after the lodge", $0) } ?? "(restored launch)",
                        ProcessInfo.processInfo.processIdentifier))
    }

    /// Returns true when the arm owns what happens next (the adopted sensor closed the link).
    func disconnected(_ peripheral: CBPeripheral, error: Error?) -> Bool {
        guard peripheral.identifier == manager.activePeripheralIdentifier else { return false }
        // Our cancel of a restored connect: there was no link, so no tail to wait out. The settle's
        // look lodges at once.
        if linkUpAt == nil, settlingRestoredPeripheral, !settlingRestoredClose {
            lodged = false; lodgedAt = nil
            return true
        }
        // Our own cancels clear `lodged` first, so a request still standing was cancelled by the system.
        let cancelledBySystem = lodged && linkUpAt == nil && error == nil
        let sinceLinkUp = linkUpAt.map { Date().timeIntervalSince($0) } ?? 0
        linkUpAt = nil; lodged = false; lodgedAt = nil
        if cancelledBySystem { manager.delegate?.bluetoothManagerWaitingConnectionWasCancelled(manager) }
        guard !bootstrapPass else { return false }
        let code = (error as NSError?).map { " [\($0.domain)#\($0.code)] \($0.localizedDescription)" } ?? ""
        relodge(peripheral, sinceLinkUp: sinceLinkUp, why: String(format: "sensor closed %.1f s after link-up%@", sinceLinkUp, code))
        return true
    }

    func failedToConnect(_ peripheral: CBPeripheral, error: Error?) -> Bool {
        guard lodged, peripheral.identifier == manager.activePeripheralIdentifier else { return false }
        lodged = false
        let sinceLodge = lodgedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        lodgedAt = nil
        let code = (error as NSError?).map { "\($0.domain)#\($0.code) \($0.localizedDescription)" } ?? "no error"
        switch G7WatchAcquisition.onConnectFailure(sinceLodge: sinceLodge) {
        case .backOff(let s):
            watchLog(String(format: "REFUSED %.2f s after the lodge (%@) — lodging again in %.0f s", sinceLodge, code, s))
            let id = peripheral.identifier
            let started = epoch
            queue.asyncAfter(deadline: .now() + s) { [weak self] in
                guard let self, self.epoch == started, !self.lodged,
                      let p = self.central.retrievePeripherals(withIdentifiers: [id]).first, p.state == .disconnected else { return }
                self.lodge(p, why: "after the refusal backoff")
            }
        case .relodge:
            watchLog(String(format: "connect failed %.0f s after the lodge (%@) — re-lodging", sinceLodge, code))
            relodge(peripheral, sinceLinkUp: 0, why: "after a late connect failure")
        }
        return true
    }

    /// The daemon drops every request with the radio: a request still believed lodged would block
    /// the next lodge until the 3-miss test, and a scan the next one. Start clean at poweredOn.
    func radioDown() {
        lodged = false; lodgedAt = nil; linkUpAt = nil
        bootstrapPass = false
        bootstrapTimer?.cancel(); bootstrapTimer = nil
        manager.setIsSearchingForSensor(false)
    }

    /// An already-connected peripheral gets no second didConnect: run that path now so the
    /// handshake starts on the link the system brought us back for.
    func restored(_ peripheral: CBPeripheral) {
        if peripheral.state == .connected { manager.centralManager(central, didConnect: peripheral) }
    }

    func noteReading(at timestamp: Date) {
        lastReadingAt = timestamp
    }

    /// The session let go of its sensor (the phone moved to a new one). The bluetooth manager has already
    /// cancelled the old sensor's link or request; what remains out for it stands down on the epoch.
    func sensorForgotten() {
        dispatchPrecondition(condition: .onQueue(queue))
        epoch += 1
        lodged = false; lodgedAt = nil; linkUpAt = nil
        holdPending = false
        settlingRestoredPeripheral = false; settlingRestoredClose = false
        bootstrapPass = false
        bootstrapTimer?.cancel(); bootstrapTimer = nil
        lastReadingAt = nil; lastBootstrapAt = nil
        manager.setIsSearchingForSensor(false)
        manager.setNeedsCodeForSensor(nil)
        watchLog("sensor let go of — acquisition starts over")
    }

    // MARK: - The request

    private func adopt(_ peripheral: CBPeripheral) {
        if let pm = manager.activePeripheralManager { pm.peripheral = peripheral } else {
            manager.activePeripheralManager = G7PeripheralManager(peripheral: peripheral, configuration: .dexcomG7, centralManager: central)
            manager.activePeripheralManager?.delegate = manager
        }
        manager.managedPeripherals[peripheral.identifier] = manager.activePeripheralManager
    }

    /// Every close, late connect failure and wake: hold the process until the sensor's tail has
    /// cleared, then a plain connect. A `sinceLinkUp` of 0 counts the tail clearance from now.
    private func relodge(_ peripheral: CBPeripheral, sinceLinkUp: TimeInterval, why: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !lodged, !holdPending else { return }
        guard let wait = G7WatchAcquisition.relodgeHold(sinceLinkUp: sinceLinkUp) else {
            // A wake past the clearance: nothing to wait for, a plain request now.
            lodge(peripheral, why: "\(why) · nothing to wait for")
            return
        }
        holdPending = true
        watchLog(String(format: "%@ · holding the process %.1f s past the sensor's tail, then a plain connect", why, wait))
        let started = epoch
        holdProcess(reason: "G7 re-lodge after the sensor's tail", upTo: wait) { [weak self] systemEnded in
            self?.queue.async {
                guard let self, self.epoch == started else { return }
                self.holdPending = false
                self.lodge(peripheral, why: systemEnded ? "hold ended by the system" : "hold over")
            }
        }
    }

    /// ONE plain connect with the daemon. Never held, never withdrawn by us.
    private func lodge(_ peripheral: CBPeripheral, why: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard central.state == .poweredOn, !lodged else { return }
        switch peripheral.state {
        case .connected:     return
        case .connecting:
            // Not ours (ours sets `lodged`): a restored request bluetoothd no longer held cost eight hours
            // with no link (2026-09-16). Cancel it and lodge our own.
            settleRestoredPeripheral(peripheral)
            return
        case .disconnecting:
            // Ours: the close callback lodges, as a connect issued during a cancel is lost inside CoreBluetooth.
            // Restored as disconnecting, the close is one this process never hears of (2026-10-18: no reading
            // for 55 min until the app was opened).
            if linkUpAt == nil { settleRestoredPeripheral(peripheral) }
            return
        default:             break
        }
        if let delegate = manager.delegate, !delegate.bluetoothManagerCanAuthenticate(manager) {
            // A link we cannot authenticate is one the sensor closes unencrypted ~10 s later — a
            // tally count every burst for nothing. Stand down until a configuration brings a code.
            manager.setNeedsCodeForSensor(peripheral.name ?? "sensor")
            watchLog("no pairing code for \(peripheral.name ?? "sensor") — not lodging")
            return
        }
        manager.setNeedsCodeForSensor(nil)
        lodged = true; lodgedAt = Date()
        central.connect(peripheral, options: nil)
        watchLog("lodged — \(why) · the app may suspend")
    }

    /// A peripheral restored as connecting or disconnecting, with no request or close of ours: cancel it, look
    /// again after 2 s and 7 s, then lodge our own. A restored close ends a link, so the sensor may still be
    /// advertising for another display: that lodge waits out the tail like any other close. The process is
    /// held for the looks, or watchOS can suspend it with nothing lodged.
    private func settleRestoredPeripheral(_ peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !settlingRestoredPeripheral else { return }
        settlingRestoredPeripheral = true
        let wasClosing = peripheral.state == .disconnecting
        settlingRestoredClose = wasClosing
        let restored = wasClosing ? "disconnecting" : "connecting"
        watchLog("restored as \(restored) with no request of ours — cancelling it")
        central.cancelPeripheralConnection(peripheral)
        let id = peripheral.identifier
        let release = holdProcess(reason: "G7 settling a restored connection", upTo: 10)
        let started = epoch
        func look(after delay: TimeInterval, last: Bool) {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.epoch == started else { return release() }
                let finish = { self.settlingRestoredPeripheral = false; self.settlingRestoredClose = false; release() }
                // a callback or a request of our own came first
                guard !self.lodged, !self.holdPending,
                      let p = self.central.retrievePeripherals(withIdentifiers: [id]).first, p.state != .connected
                else { return finish() }
                if !last, p.state != .disconnected {
                    self.central.cancelPeripheralConnection(p)
                    look(after: 5, last: true)
                    return
                }
                finish()
                if wasClosing {
                    self.relodge(p, sinceLinkUp: 0, why: "after cancelling a restored close")
                } else if p.state == .disconnected {
                    self.lodge(p, why: "after cancelling a restored connect")
                } else {
                    // A connect on a connecting peripheral stands a request of ours either way.
                    self.lodged = true; self.lodgedAt = Date()
                    self.central.connect(p, options: nil)
                    self.watchLog("restored connect still pending after the cancel — lodged our own over it")
                }
            }
        }
        look(after: 2, last: false)
    }

    // MARK: - Bootstrap: the one scan pass (fresh install / sensor change / 3 misses)

    private func startBootstrapPass(reason: String) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard central.state == .poweredOn, !bootstrapPass else { return }
        bootstrapPass = true
        lastBootstrapAt = Date()
        // With no identifier there is nothing else to fall back on, so the scan stays up until the
        // sensor is found. With one, a short pass and then the daemon-held connect is the better bet.
        let untilFound = manager.activePeripheralIdentifier == nil
        watchLog(untilFound
                 ? "BOOTSTRAP scan — \(reason) (no identifier yet: scanning until the sensor is found)"
                 : "BOOTSTRAP scan pass — \(reason) (one pass, \(Int(G7WatchAcquisition.bootstrapScanCap)) s cap)")
        let services = [SensorServiceUUID.advertisement.cbUUID, SensorServiceUUID.cgmService.cbUUID]
        for p in central.retrieveConnectedPeripherals(withServices: services) { manager.handleDiscoveredPeripheral(p) }
        central.registerForConnectionEvents(options: [CBConnectionEventMatchingOption.serviceUUIDs: services])
        central.scanForPeripherals(withServices: [SensorServiceUUID.advertisement.cbUUID], options: nil)
        manager.delegate?.bluetoothManagerScanningStatusDidChange(manager)
        guard !untilFound else {
            manager.setIsSearchingForSensor(true)
            return
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + G7WatchAcquisition.bootstrapScanCap)
        t.setEventHandler { [weak self] in self?.endBootstrapPass(reason: "cap reached") }
        t.resume()
        bootstrapTimer = t
    }

    private func endBootstrapPass(reason: String) {
        guard bootstrapPass else { return }
        bootstrapPass = false
        bootstrapTimer?.cancel(); bootstrapTimer = nil
        manager.managerQueue_stopScanning()
        manager.setIsSearchingForSensor(false)
        watchLog("bootstrap pass over — \(reason)")
        guard reason != "connected" else { return }
        if let p = manager.activePeripheral, p.state == .connecting { central.cancelPeripheralConnection(p); lodged = false; lodgedAt = nil }
        // Nothing adopted: stand down until Bluetooth comes on, the app relaunches, or the phone sends a code.
        if manager.activePeripheralIdentifier != nil { scan() }
    }
}

/// Direct read on the watch: Loop's own handshake, no Dexcom app needed. The pairing code is entered
/// on the phone and reaches the watch in the manager's exported configuration (`sharedState`).
public enum G7WatchDirectRead {
    /// Glance note while the watch scans for a sensor it has never connected to.
    public static func searchingNote(_ searching: Bool) -> String? {
        searching ? LocalizedString("Looking for your sensor. Keep the app open; this takes about 5 minutes. If your watch asks to pair with the sensor, accept.", comment: "Watch note while it searches for a G7 it has never connected to") : nil
    }

    /// What the watch still needs before it can read the sensor, in words.
    static func note(for need: G7PassedSensorNeed) -> String {
        switch need {
        case .pairingCode:
            return String(format: LocalizedString("Pairing code needed. Enter the 4-digit code in the G7 settings in %1$@ on your phone.", comment: "Watch note when the watch has no pairing code for the G7 (1: app name)"), G7LifecycleAlert.appName)
        case .pairingCodeRejected:
            return String(format: LocalizedString("Pairing code didn't match. Check the 4-digit code in the G7 settings in %1$@ on your phone.", comment: "Watch note when the G7 refused the pairing code (1: app name)"), G7LifecycleAlert.appName)
        case .firstConnection, .checkingCode:
            return LocalizedString("Connecting to the new sensor. Your watch will ask you to pair it within about 5 minutes. Tap Pair when it does.", comment: "Watch note while the watch has a code and has not yet paired with the G7")
        case .pairingAcceptance:
            return LocalizedString("Sensor ready to pair. Tap Pair when your watch asks.", comment: "Watch note while the G7 waits for its Bluetooth pairing request to be accepted on the watch")
        }
    }
}
