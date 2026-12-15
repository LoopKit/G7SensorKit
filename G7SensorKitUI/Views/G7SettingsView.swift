//
//  G7SettingsView.swift
//  CGMBLEKitUI
//
//  Created by Pete Schwamb on 9/25/22.
//  Copyright © 2022 LoopKit Authors. All rights reserved.
//

import Foundation
import SwiftUI
import G7SensorKit
import LoopKitUI

struct G7SettingsView: View {
    
    private var sessionLengthFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        return formatter
    }()
    
    @Environment(\.guidanceColors) private var guidanceColors
    @Environment(\.glucoseTintColor) private var glucoseTintColor

    var didFinish: (() -> Void)
    var deleteCGM: (() -> Void)
    /// Pair a sensor that still has to be applied (replacement, or first
    /// direct sensor after eavesdropping ends).
    var pairNewSensor: (() -> Void)
    /// Pair the sensor already on the arm: the eavesdropping upgrade path.
    var pairCurrentSensor: (() -> Void)
    @ObservedObject var viewModel: G7SettingsViewModel

    @Environment(\.appName) private var appName
    @Environment(\.scenePhase) private var scenePhase

    @State private var showingDeletionSheet = false
    @State private var showingCalibration = false
    @State private var showingShareSignIn = false
    @State private var showingDexcomAppModeConfirmation = false
    @State private var showingStopCurrentConfirmation = false
    @State private var showingDiscardNextConfirmation = false
    @State private var showingDexcomAppModeInstructions = false
    @State private var showingHideSimulatedWarningSheet = false

    init(didFinish: @escaping () -> Void, deleteCGM: @escaping () -> Void, pairNewSensor: @escaping () -> Void, pairCurrentSensor: @escaping () -> Void, viewModel: G7SettingsViewModel) {
        self.didFinish = didFinish
        self.deleteCGM = deleteCGM
        self.pairNewSensor = pairNewSensor
        self.pairCurrentSensor = pairCurrentSensor
        self.viewModel = viewModel
    }

    /// Weekday, date and time. `j` is the hour in the user's preferred
    /// cycle, so the 24-Hour Time setting is honoured; `hh` would force AM/PM.
    private var timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEMMMdjmm")
        return formatter
    }()

    var body: some View {
        List {
            Section() {
                sensorCard
                if let message = sessionMessage {
                    Text(message)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Eavesdropping always has the Dexcom app notice to show here.
            if hasSensor || viewModel.sessionMode == .eavesdropping {
                sensorSection
            }
            sessionSection
            previousSensorSection

            Section("Bluetooth") {
                if viewModel.scanning {
                    HStack {
                        Text(LocalizedString("Scanning", comment: "title for g7 settings connection status when scanning"))
                        Spacer()
                        SwiftUI.ProgressView()
                    }
                } else {
                    if viewModel.connected {
                        Text(LocalizedString("Connected", comment: "title for g7 settings connection status when connected"))
                    } else if viewModel.sessionMode == .direct {
                        // The sensor drops the link between readings; a spinner
                        // here would spin ~95% of the time and read as broken.
                        Text(LocalizedString("Waiting for next reading", comment: "title for g7 settings connection status between readings in direct mode"))
                    } else {
                        HStack {
                            Text(LocalizedString("Connecting", comment: "title for g7 settings connection status when connecting"))
                            Spacer()
                            SwiftUI.ProgressView()
                        }
                    }
                }
                if let lastConnect = viewModel.lastConnect {
                    LabeledValueView(label: LocalizedString("Last Connect", comment: "title for g7 settings row showing sensor last connect time"),
                                     value: timeFormatter.string(from: lastConnect))
                }
            }

            if viewModel.sessionMode == .eavesdropping {
                Section () {
                    Button(LocalizedString("Open Dexcom App", comment:"Opens the dexcom G7 app to allow users to manage active sensors"), action: {
                        G7DexcomApp.open()
                    })
                }
            }

            if viewModel.showsWatchDirectRead {
                watchDirectReadSection
            }

            if viewModel.sessionMode == .direct {
                if hasSensor {
                    calibrationSection
                }
                shareSection
            }

            Section () {
                switch viewModel.sessionMode {
                case .direct:
                    Button(LocalizedString("Pair New Sensor", comment: "Button title in settings to pair a replacement sensor"), action: pairNewSensor)
                    Button(LocalizedString("Use with the Dexcom App Instead", comment: "Button title in settings to go back to reading through the Dexcom app"), action: { showingDexcomAppModeConfirmation = true })
                case .eavesdropping:
                    if !self.viewModel.scanning {
                        Button("Scan for new sensor", action: {
                            self.viewModel.scanForNewSensor()
                        })
                    }
                }

                if viewModel.sensorName != nil {
                    Button(role: .destructive, action: { showingStopCurrentConfirmation = true }) {
                        Text(LocalizedString("Stop Current Sensor", comment: "Button to stop reading the current sensor"))
                    }
                }

                deleteCGMButton
            }
        }
        .insetGroupedListStyle()
        .confirmationDialog(
            LocalizedString("Stop Current Sensor?", comment: "Title of the confirmation for stopping the current sensor"),
            isPresented: $showingStopCurrentConfirmation,
            titleVisibility: .visible
        ) {
            Button(LocalizedString("Stop Sensor", comment: "Confirmation button to stop the current sensor"), role: .destructive) {
                viewModel.stopCurrentSensor()
            }
            Button(LocalizedString("Cancel", comment: "Button text to cancel G7 setup"), role: .cancel) {}
        } message: {
            if let next = viewModel.nextSensor, next.failedAt == nil {
                Text(String(format: LocalizedString("%1$@ takes over now, even if it is still warming up.", comment: "Message of the stop confirmation with a next sensor paired (1: its name)"), next.sensorID))
            } else {
                Text(LocalizedString("The sensor is no longer read. Pair a new sensor to get readings again.", comment: "Message of the stop confirmation without a next sensor"))
            }
        }
        .confirmationDialog(
            LocalizedString("Discard Next Sensor?", comment: "Title of the confirmation for dropping the next sensor"),
            isPresented: $showingDiscardNextConfirmation,
            titleVisibility: .visible
        ) {
            Button(LocalizedString("Discard", comment: "Confirmation button to drop the next sensor"), role: .destructive) {
                viewModel.discardNextSensor()
            }
            Button(LocalizedString("Cancel", comment: "Button text to cancel G7 setup"), role: .cancel) {}
        } message: {
            Text(LocalizedString("The current sensor stays in use. Pair the new sensor again to have it take over.", comment: "Message of the confirmation for dropping the next sensor"))
        }
        .navigationBarItems(trailing: doneButton)
        .sheet(isPresented: $showingCalibration) {
            G7CalibrationFlowView(viewModel: viewModel)
        }
        .confirmationDialog(
            LocalizedString("Use with the Dexcom App Instead?", comment: "Title of the confirmation for switching back to the Dexcom app's session"),
            isPresented: $showingDexcomAppModeConfirmation,
            titleVisibility: .visible
        ) {
            Button(LocalizedString("Switch to the Dexcom App", comment: "Confirmation button to switch back to the Dexcom app's session")) {
                viewModel.switchToDexcomAppMode()
                showingDexcomAppModeInstructions = true
            }
            Button(LocalizedString("Cancel", comment: "Button text to cancel G7 setup"), role: .cancel) {}
        } message: {
            Text(String(format: LocalizedString("%1$@ will let go of the sensor and read through the Dexcom app's session again. Glucose and sensor alerts then come from the Dexcom app, and %1$@ stops uploading to Dexcom Share. You can pair directly again later with the sensor's code.", comment: "Message of the confirmation for switching back to the Dexcom app's session (1: appName)"), appName))
        }
        .alert(
            LocalizedString("Now Set Up the Dexcom App", comment: "Title of the instructions after switching back to the Dexcom app's session"),
            isPresented: $showingDexcomAppModeInstructions
        ) {
            Button(LocalizedString("OK", comment: "Alert acknowledgment button label"), role: .cancel) {}
        } message: {
            Text(String(format: LocalizedString("Install the Dexcom app, sign in, and add this sensor with its 4-digit pairing code%1$@. The sensor may take up to 15 minutes to accept the Dexcom app. %2$@ will show readings again once the Dexcom app is connected.", comment: "Instructions after switching back to the Dexcom app's session (1: the pairing code, if known; 2: appName)"), viewModel.pairingCode.map { " (" + $0 + ")" } ?? "", appName))
        }
        .sheet(isPresented: $showingShareSignIn) {
            NavigationView {
                G7ShareSignInView(
                    signIn: { try await viewModel.signInToShare($0) },
                    didFinish: { showingShareSignIn = false }
                )
                .navigationBarItems(leading: Button(LocalizedString("Cancel", comment: "Button text to cancel G7 setup")) { showingShareSignIn = false })
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                viewModel.refreshEnvironment()
            }
        }
    }

    /// How readings reach the app, and whatever the Dexcom app's presence
    /// means for that.
    @ViewBuilder
    /// What the sensor is and how to identify it: model, name, serial, and
    /// pairing code. Mode-specific notices live here too.
    private var sensorSection: some View {
        Section(header: Text(LocalizedString("Sensor", comment: "Section header for sensor details"))) {
            if viewModel.sensorAuthenticity == .simulated && !viewModel.simulatedSensorWarningSuppressed {
                warning(
                    title: LocalizedString("Simulated Sensor", comment: "Settings warning title when connected to the g7sim emulator"),
                    message: LocalizedString("This is the g7sim development emulator, not a genuine Dexcom sensor. Its readings are simulated and must not be used for therapy.", comment: "Settings warning body when connected to the g7sim emulator"),
                    style: .critical
                )
                .contentShape(Rectangle())
                .onTapGesture { showingHideSimulatedWarningSheet = true }
                .actionSheet(isPresented: $showingHideSimulatedWarningSheet) {
                    ActionSheet(
                        title: Text(LocalizedString("Simulated Sensor", comment: "Title of the sheet to hide the simulated-sensor warning")),
                        message: Text(LocalizedString("Hide this warning? Readings uploaded from this sensor stay marked as simulated. Hiding it is for development screenshots only.", comment: "Message of the sheet to hide the simulated-sensor warning")),
                        buttons: [
                            .destructive(Text(LocalizedString("Hide Warning", comment: "Button to hide the simulated-sensor warning"))) {
                                viewModel.hideSimulatedSensorWarning()
                            },
                            .cancel(),
                        ]
                    )
                }
            }
            if viewModel.hasSensorIssue && !sessionIsOver {
                warning(
                    title: LocalizedString("Sensor Issue", comment: "Settings warning title while the sensor reports a temporary issue"),
                    message: LocalizedString("The sensor is reporting a temporary problem and is not sending glucose readings. They usually come back on their own, which can take up to 3 hours; you do not need to remove the sensor. Use a meter for treatment decisions until they do.", comment: "Settings warning body while the sensor reports a temporary issue"),
                    style: .informational
                )
            }
            // Eavesdropping sessions lead with the way out of them.
            if viewModel.sessionMode == .eavesdropping {
            if viewModel.isDexcomAppInstalled {
                warning(
                    title: LocalizedString("Direct Connection Available (Optional)", comment: "Title of the settings notice offering to pair directly"),
                    message: String(format: LocalizedString("%1$@ is reading glucose through the Dexcom app's session, and can keep doing so. If you would rather not depend on the Dexcom app, pair the sensor directly instead: you will need the sensor's 4-digit pairing code, and the Dexcom app has to come off this phone first: delete it, or offload it under Settings, General, iPhone Storage. You can switch back later.", comment: "Body of the settings notice offering to pair directly (1: appName)"), appName),
                    style: .informational
                )
            } else {
                warning(
                    title: LocalizedString("Dexcom App Not Found", comment: "Title of the settings warning when the Dexcom app is missing in eavesdropping mode"),
                    message: String(format: LocalizedString("In this mode %1$@ can only read glucose while the Dexcom G7 app is installed and running a session. Pair the sensor directly instead, or reinstall the Dexcom app.", comment: "Body of the settings warning when the Dexcom app is missing in eavesdropping mode (1: appName)"), appName),
                    style: .critical
                )
            }
            Button(LocalizedString("Pair Sensor Directly", comment: "Button title in settings to upgrade an eavesdropping session to direct pairing"), action: pairCurrentSensor)
            }
            if hasSensor {
                G7SensorIdentityRows(
                    model: viewModel.sensorModelName,
                    name: viewModel.sensorName,
                    serialNumber: viewModel.serialNumber,
                    // The applicator gets thrown away; this is where the code
                    // lives afterwards, for pairing the same sensor elsewhere.
                    pairingCode: viewModel.sessionMode == .direct ? viewModel.pairingCode : nil
                )
            }
        }
    }

    /// The current session's dates and the pairing action. Skipped while
    /// eavesdropping until there is a session to show.
    @ViewBuilder
    private var sessionSection: some View {
        if viewModel.activatedAt != nil || viewModel.pairedAt != nil || viewModel.sessionMode == .direct {
            Section(header: Text(LocalizedString("Session", comment: "Section header for the current sensor's session dates"))) {
                if let activatedAt = viewModel.activatedAt {
                    LabeledValueView(
                        label: LocalizedString("Sensor Start", comment: "title for g7 settings row showing sensor start time"),
                        value: timeFormatter.string(from: activatedAt)
                    )
                }
                if let pairedAt = viewModel.pairedAt {
                    LabeledValueView(
                        label: LocalizedString("Paired", comment: "Row label for when the sensor was paired"),
                        value: timeFormatter.string(from: pairedAt)
                    )
                }
                if let next = viewModel.nextSensor {
                    LabeledValueView(
                        label: LocalizedString("Next Sensor", comment: "Row label for a sensor paired while the current one still reads"),
                        value: String(
                            format: next.failedAt != nil
                                ? LocalizedString("%1$@ failed", comment: "Next sensor row value after it reported a failure (1: sensor name)")
                                : next.latestReading?.algorithmState.isInWarmup == true
                                ? LocalizedString("%1$@ warming up", comment: "Next sensor row value while it warms up (1: sensor name)")
                                : LocalizedString("%1$@ takes over once warmed up", comment: "Next sensor row value before its first reading (1: sensor name)"),
                            next.sensorID
                        )
                    )
                    Button(role: .destructive, action: { showingDiscardNextConfirmation = true }) {
                        Text(LocalizedString("Discard Next Sensor", comment: "Button to drop the sensor paired to take over"))
                    }
                }
                if let activatedAt = viewModel.activatedAt {
                    LabeledValueView(
                        label: LocalizedString("Sensor Expiration", comment: "title for g7 settings row showing sensor expiration time"),
                        value: timeFormatter.string(from: activatedAt.addingTimeInterval(viewModel.lifetime))
                    )
                    LabeledValueView(
                        label: LocalizedString("Grace Period End", comment: "title for g7 settings row showing sensor grace period end time"),
                        value: timeFormatter.string(from: activatedAt.addingTimeInterval(viewModel.lifetime + G7Sensor.gracePeriod))
                    )
                    LabeledValueView(
                        label: LocalizedString("Worn For", comment: "Row label for how long the current sensor has been worn so far"),
                        value: sessionLengthFormatter.string(from: Date().timeIntervalSince(activatedAt)) ?? ""
                    )
                }
                if viewModel.sessionMode == .direct {
                    if viewModel.needsNewSensor {
                        // The one thing to do now; the same button also lives at
                        // the bottom of the screen, but this is where the eye lands
                        // after tapping an "expired" status.
                        Button(action: pairNewSensor) {
                            Label(LocalizedString("Pair New Sensor", comment: "Button title in settings to pair a replacement sensor"), systemImage: "plus.circle.fill")
                                .font(.headline)
                        }
                    }
                    if let failure = viewModel.lastAuthenticationFailure {
                        warning(
                            title: LocalizedString("Sensor Refused Connection", comment: "Title of the settings warning after the sensor refused authentication"),
                            message: failure + (viewModel.lastAuthenticationFailureDate.map { " (" + timeFormatter.string(from: $0) + ")" } ?? ""),
                            style: .critical
                        )
                    }
                    if viewModel.isDexcomAppInstalled {
                        warning(
                            title: String(format: LocalizedString("Stop the %@ App", comment: "Title of the settings warning when a Dexcom app is installed in direct mode (1: app name)"), G7DexcomApp.installedAppNames),
                            message: String(format: LocalizedString("%1$@ is connected to the sensor directly and does not need the %2$@ app. A sensor works with only one app at a time, so it will take readings away for as long as it is on this phone. Delete it, or offload it under Settings, General, iPhone Storage.", comment: "Body of the settings warning when a Dexcom app is installed in direct mode (1: appName, 2: Dexcom app name)"), appName, G7DexcomApp.installedAppNames),
                            style: .critical
                        )
                    }

                }
            }
        }
    }

    /// A link to the sensor before this one, in its own unheaded section.
    @ViewBuilder
    private var previousSensorSection: some View {
        if let previousSensor = viewModel.previousSensor {
            Section {
                NavigationLink(destination: G7PreviousSensorView(record: previousSensor)) {
                    HStack {
                        Text(LocalizedString("Previous Sensor", comment: "Row label linking to the previous sensor page"))
                        Spacer()
                        if previousSensor.failureMessage != nil {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(guidanceColors.critical)
                        }
                        Text(previousSensor.model?.displayName(sessionLength: previousSensor.sessionLength) ?? previousSensor.sensorID)
                            .foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    /// Calibration is a direct-mode command; an eavesdropper can only listen.
    /// The watch reads the sensor itself, in its own display slot. Eavesdropping, the phone has no code,
    /// so the watch needs it entered here; reading directly, the phone's own code goes with the sensor.
    private var watchDirectReadSection: some View {
        Section(header: Text(LocalizedString("Apple Watch", comment: "Section title for the watch reading the G7 itself")),
                footer: Text(LocalizedString("The watch reads this sensor itself, so readings continue on the watch when your phone isn't there. The watch takes the sensor's watch slot, so the Dexcom watch app can't read it at the same time.", comment: "Footer explaining the watch reading the G7 directly"))) {
            Toggle(LocalizedString("Read on Apple Watch", comment: "Toggle for the watch reading the G7 directly"),
                   isOn: Binding(get: { viewModel.watchDirectReadEnabled }, set: { viewModel.setWatchDirectReadEnabled($0) }))
            if viewModel.watchDirectReadEnabled, viewModel.sessionMode == .eavesdropping {
                LabeledValueView(label: LocalizedString("Pairing Code", comment: "Label for the pairing code status in the watch direct read section"), value: viewModel.watchPairingCodeStatusText)
                HStack {
                    TextField(LocalizedString("4-digit code", comment: "Placeholder for the G7 pairing code entry for the watch"), text: $viewModel.watchPairingCodeEntry)
                        .keyboardType(.numberPad)
                    Button(LocalizedString("Save", comment: "Button to save the G7 pairing code for the watch")) { viewModel.saveWatchPairingCode() }
                        .disabled(viewModel.sensorName == nil || viewModel.watchPairingCodeEntry.filter { $0.isNumber }.count != 4)
                }
            }
        }
    }

    private var calibrationSection: some View {
        Section(header: Text(LocalizedString("Calibration", comment: "Section header for sensor calibration"))) {
            if let calibration = viewModel.calibration {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(LocalizedString("Last Calibration", comment: "Row label for the last calibration entered"))
                        Spacer()
                        Text(viewModel.formatGlucose(mgdl: Double(calibration.glucose)))
                            .foregroundColor(.secondary)
                    }
                    Text(calibrationOutcomeText(calibration))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } else if let bounds = viewModel.calibrationBounds, bounds.hasCalibration {
                // Calibrated by another display (the Dexcom app, before the switch).
                LabeledValueView(
                    label: LocalizedString("Last Calibration", comment: "Row label for the last calibration entered"),
                    value: LocalizedString("By another app", comment: "Last calibration value when the sensor reports one this app did not enter")
                )
            } else {
                LabeledValueView(
                    label: LocalizedString("Last Calibration", comment: "Row label for the last calibration entered"),
                    value: LocalizedString("None", comment: "Last calibration value when the sensor has not been calibrated")
                )
            }

            if viewModel.hasPendingCalibration {
                Button(action: viewModel.cancelPendingCalibration) {
                    Text(LocalizedString("Cancel Pending Calibration", comment: "Button title to drop a calibration not yet sent"))
                        .foregroundColor(guidanceColors.critical)
                }
            } else {
                Button(action: { showingCalibration = true }) {
                    Text(LocalizedString("Calibrate", comment: "Button title to start calibrating the sensor"))
                }
                .disabled(!viewModel.canCalibrate)
            }
        }
    }

    /// Uploading to Dexcom Share, so followers keep seeing readings without
    /// the Dexcom app. Direct mode only: while eavesdropping the Dexcom app
    /// is uploading itself.
    private var shareSection: some View {
        Section(header: Text(LocalizedString("Dexcom Share", comment: "Section header for Dexcom Share upload"))) {
            if let username = viewModel.shareUsername {
                LabeledValueView(
                    label: LocalizedString("Account", comment: "Row label for the signed-in Dexcom Share account"),
                    value: username
                )
                if let lastUploadAt = viewModel.shareUploadStatus.lastUploadAt {
                    LabeledValueView(
                        label: LocalizedString("Last Upload", comment: "Row label for the last Dexcom Share upload time"),
                        value: timeFormatter.string(from: lastUploadAt)
                    )
                }
                if let error = viewModel.shareUploadStatus.lastError {
                    warning(
                        title: LocalizedString("Upload Problem", comment: "Title of the Dexcom Share upload error notice"),
                        message: error + (viewModel.shareUploadStatus.lastErrorAt.map { " (" + timeFormatter.string(from: $0) + ")" } ?? ""),
                        style: .critical
                    )
                } else if viewModel.shareUploadStatus.lastUploadAt == nil {
                    Text(LocalizedString("Waiting for the first reading to upload.", comment: "Dexcom Share status before the first upload"))
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Button(action: viewModel.signOutOfShare) {
                    Text(LocalizedString("Sign Out", comment: "Button title to sign out of Dexcom Share"))
                        .foregroundColor(guidanceColors.critical)
                }
            } else {
                Button(action: { showingShareSignIn = true }) {
                    Text(LocalizedString("Sign In to Dexcom Share", comment: "Button title to sign in to Dexcom Share from settings"))
                }
                Text(LocalizedString("Send readings to Dexcom Share so followers keep seeing your glucose in the Dexcom Follow app.", comment: "Dexcom Share section footnote when signed out"))
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func calibrationOutcomeText(_ calibration: G7CalibrationRecord) -> String {
        let entered = timeFormatter.string(from: calibration.enteredAt)
        switch calibration.outcome {
        case .pending:
            return String(format: LocalizedString("Entered %@, waiting for the sensor's next connection", comment: "Calibration outcome: pending (1: time entered)"), entered)
        case .rejected(let status, _):
            guard let reason = G7CalibrationRefusal(status: status).flatMap(calibrationRefusalText) else {
                return String(format: LocalizedString("Entered %1$@, refused by the sensor (status %2$d)", comment: "Calibration outcome: rejected (1: time entered, 2: status code)"), entered, Int(status))
            }
            return String(format: LocalizedString("Entered %1$@, refused by the sensor: %2$@", comment: "Calibration outcome: rejected (1: time entered, 2: the sensor's reason)"), entered, reason)
        case .expired:
            return String(format: LocalizedString("Entered %@, not sent: the sensor did not connect within 5 minutes", comment: "Calibration outcome: dropped because the sensor did not connect in time (1: time entered)"), entered)
        case .accepted(let at):
            switch calibration.processingStatus {
            case .inProgress?:
                return String(format: LocalizedString("Accepted %@; the sensor is still applying it", comment: "Calibration outcome: accepted, processing (1: time accepted)"), timeFormatter.string(from: at))
            case .completeHigh?, .completeLow?:
                return String(format: LocalizedString("Accepted %@ and applied", comment: "Calibration outcome: accepted and applied (1: time accepted)"), timeFormatter.string(from: at))
            default:
                return String(format: LocalizedString("Accepted %@", comment: "Calibration outcome: accepted (1: time accepted)"), timeFormatter.string(from: at))
            }
        }
    }

    private func calibrationRefusalText(_ refusal: G7CalibrationRefusal) -> String? {
        switch refusal {
        case .factoryCalibrated:
            return LocalizedString("it is using its factory calibration", comment: "Calibration refusal reason: factory calibrated")
        case .outsideRange:
            return LocalizedString("the value is outside the range it accepts", comment: "Calibration refusal reason: outside range")
        case .timestampInFuture:
            return LocalizedString("the time is in the future", comment: "Calibration refusal reason: timestamp in future")
        case .duplicate, .alreadyEntered:
            return LocalizedString("it already has this calibration", comment: "Calibration refusal reason: duplicate")
        case .earlierThanSessionStart:
            return LocalizedString("the time is before the session started", comment: "Calibration refusal reason: earlier than session start")
        case .notInOrder:
            return LocalizedString("it is older than the last calibration", comment: "Calibration refusal reason: not in order")
        case .disabled, .notPermitted:
            return LocalizedString("calibration is not allowed right now", comment: "Calibration refusal reason: not permitted")
        case .calibrationBoundsFailed, .extremeOutlier:
            return LocalizedString("the value is too far from its own reading", comment: "Calibration refusal reason: outlier")
        case .stale:
            return LocalizedString("the reading is too old", comment: "Calibration refusal reason: stale")
        case .acceptanceError, .unspecified, .unknown:
            return nil
        }
    }

    private enum WarningStyle {
        case informational, critical
    }

    private func warning(title: String, message: String, style: WarningStyle) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: style == .critical ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .foregroundColor(style == .critical ? guidanceColors.critical : .accentColor)
                .font(.title3)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    private var deleteCGMButton: some View {
        Button(action: {
            showingDeletionSheet = true
        }, label: {
            Text(LocalizedString("Delete CGM", comment: "Button label for removing CGM"))
                .foregroundColor(.red)
        }).actionSheet(isPresented: $showingDeletionSheet) {
            ActionSheet(
                title: Text("Are you sure you want to delete this CGM?"),
                message: viewModel.sessionMode == .direct
                    ? Text(LocalizedString("The sensor stays reserved for this phone for about 15 minutes. To use it with another app, wait that long, then forget the sensor under Settings > Bluetooth before pairing there.", comment: "Delete CGM sheet message in direct mode about the sensor lease and iOS bond"))
                    : nil,
                buttons: [
                    .destructive(Text("Delete CGM")) {
                        self.deleteCGM()
                    },
                    .cancel(),
                ]
            )
        }
    }

    /// Whether a sensor is known: not before a pairing has found one, nor
    /// while eavesdropping waits for one.
    private var hasSensor: Bool {
        viewModel.sensorName != nil
    }

    /// Whether the session is over and the sensor needs replacing: the card
    /// dims the image and the reading row turns into a call to action.
    private var sessionIsOver: Bool {
        switch viewModel.lifecycleState {
        case .expired, .failed:
            return true
        case .unpaired, .searching, .connecting, .warmup, .ok, .gracePeriod:
            return false
        }
    }

    private var sensorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            viewModel.sensorModel.image
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: 150)
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .opacity(sessionIsOver || viewModel.lifecycleState == .searching ? 0.4 : 1)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(progressLabel)
                        .foregroundColor(progressLabelColor)
                    Spacer()
                    remainingTime
                }
                .accessibilityElement(children: .combine)
                G7LifecycleBar(
                    progress: viewModel.progressBarProgress,
                    color: sessionIsOver ? Color(.systemGray3) : color(for: viewModel.progressBarColorStyle)
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(LocalizedString("Last reading", comment: "Label above the last reading row on the sensor card"))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                HStack(alignment: .center) {
                    lastReadingValue
                    Spacer()
                    lastReadingAge
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: Progress line

    private var progressLabel: String {
        switch viewModel.lifecycleState {
        case .unpaired:
            return LocalizedString("No sensor paired", comment: "Sensor card label when the CGM has been added but no sensor paired")
        case .searching:
            return LocalizedString("Searching for sensor", comment: "Sensor card label while searching")
        case .connecting:
            return LocalizedString("Waiting for first reading", comment: "Sensor card label after pairing, before the first reading")
        case .warmup:
            return LocalizedString("Warmup completes in", comment: "Sensor card label during warmup, followed by the remaining time")
        case .ok:
            return LocalizedString("Sensor expires in", comment: "Sensor card label during the session, followed by the remaining time")
        case .gracePeriod:
            return LocalizedString("Sensor expired", comment: "Sensor card label during the grace period")
        case .expired:
            if let endsAt = viewModel.sensorEndsAt {
                return String(format: LocalizedString("Session ended at %@", comment: "Sensor card label once the session is over (1: end time)"), sessionEndFormatter.string(from: endsAt))
            }
            return LocalizedString("Session ended", comment: "Sensor card label once the session is over")
        case .failed:
            return LocalizedString("Sensor failed", comment: "Sensor card label after a sensor failure")
        }
    }

    private var progressLabelColor: Color {
        switch viewModel.lifecycleState {
        case .gracePeriod, .failed:
            return guidanceColors.critical
        case .unpaired, .searching, .connecting, .expired, .warmup, .ok:
            return .secondary
        }
    }

    /// The remaining time as big numbers with small units: the two largest
    /// nonzero units abbreviated ("1 hr 50 min", "9 days 3 hr"), or a single
    /// unit spelled out ("2 hours", "30 mins").
    @ViewBuilder
    private var remainingTime: some View {
        switch viewModel.lifecycleState {
        case .warmup, .ok:
            if let remaining = viewModel.progressValue {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    ForEach(Array(remainingComponents(remaining).enumerated()), id: \.offset) { _, component in
                        Text(component.value)
                            .font(.system(size: 28, weight: .bold))
                        Text(component.unit)
                            .foregroundColor(.secondary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(sessionLengthFormatter.string(from: remaining) ?? "")
            }
        case .unpaired, .searching, .connecting, .gracePeriod, .expired, .failed:
            EmptyView()
        }
    }

    private func remainingComponents(_ interval: TimeInterval) -> [(value: String, unit: String)] {
        let totalMinutes = max(0, Int((interval / 60).rounded(.up)))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            if hours > 0 {
                return [
                    (String(days), LocalizedString("days", comment: "Abbreviated days unit after a remaining-time number")),
                    (String(hours), LocalizedString("hr", comment: "Abbreviated hours unit after a remaining-time number"))
                ]
            }
            return [(String(days), days == 1
                ? LocalizedString("day", comment: "Unit after a remaining-time number, singular")
                : LocalizedString("days", comment: "Unit after a remaining-time number, plural"))]
        }
        if hours > 0 {
            if minutes > 0 {
                return [
                    (String(hours), LocalizedString("hr", comment: "Abbreviated hours unit after a remaining-time number")),
                    (String(minutes), LocalizedString("min", comment: "Abbreviated minutes unit after a remaining-time number"))
                ]
            }
            return [(String(hours), hours == 1
                ? LocalizedString("hour", comment: "Unit after a remaining-time number, singular")
                : LocalizedString("hours", comment: "Unit after a remaining-time number, plural"))]
        }
        return [(String(minutes), minutes == 1
            ? LocalizedString("min", comment: "Unit after a remaining-time number, singular")
            : LocalizedString("mins", comment: "Unit after a remaining-time number, plural"))]
    }

    private var sessionEndFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        if let endsAt = viewModel.sensorEndsAt, !Calendar.current.isDateInToday(endsAt) {
            formatter.dateStyle = .short
        }
        return formatter
    }

    // MARK: Last reading row

    @ViewBuilder
    private var lastReadingValue: some View {
        if sessionIsOver {
            HStack(spacing: 8) {
                badge(systemName: "exclamationmark", color: guidanceColors.critical)
                Text(LocalizedString("Replace Sensor", comment: "Last reading row text once the session is over"))
                    .font(.headline)
                    .lineLimit(2)
            }
        } else if viewModel.hasLastGlucose {
            HStack(spacing: 8) {
                if let trend = viewModel.lastGlucoseTrend {
                    badge(text: trend.symbol, color: glucoseTintColor)
                        .accessibilityLabel(trend.localizedDescription)
                } else {
                    badge(systemName: "minus", color: glucoseTintColor)
                }
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(viewModel.lastGlucoseValueString)
                        .font(.system(size: 28, weight: .bold))
                    Text(viewModel.displayGlucosePreference.unit.shortLocalizedUnitString())
                        .foregroundColor(.secondary)
                }
            }
        } else if viewModel.hasSensorIssue {
            HStack(spacing: 8) {
                badge(systemName: "exclamationmark", color: guidanceColors.warning)
                Text(LocalizedString("Sensor Issue", comment: "Last reading row text while the sensor reports a temporary issue"))
                    .font(.headline)
                    .lineLimit(2)
            }
        } else if viewModel.lifecycleState == .warmup {
            HStack(spacing: 8) {
                outlinedBadge(systemName: "clock", color: glucoseTintColor)
                Text(LocalizedString("Sensor Warmup", comment: "Last reading row text during warmup"))
                    .font(.headline)
                    .lineLimit(2)
            }
        } else {
            Text(LocalizedString("– – –", comment: "No glucose value representation (3 dashes for mg/dL)"))
                .font(.system(size: 28, weight: .bold))
                .foregroundColor(.secondary)
        }
    }

    /// Readings are 5 minutes apart: until the next is due, a countdown to it; once one is late, the
    /// minutes since the last, as past 10 something is late and past 20 something is wrong.
    @ViewBuilder
    private var lastReadingAge: some View {
        if let latest = viewModel.latestReadingTimestamp {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let age = max(0, context.date.timeIntervalSince(latest))
                if age < Self.readingInterval + Self.readingGrace {
                    let remaining = max(0, Int((Self.readingInterval - age).rounded(.up)))
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .accessibilityHidden(true)
                        Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
                            .monospacedDigit()
                            .accessibilityLabel(String(format: LocalizedString("Next reading in %1$@", comment: "Accessibility label for the countdown to the next G7 reading (1: duration)"),
                                                       Self.countdownFormatter.string(from: TimeInterval(remaining)) ?? ""))
                    }
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                } else {
                    let minutes = Int(age / 60)
                    let color: Color = minutes > 20 ? guidanceColors.critical : (minutes > 10 ? guidanceColors.warning : glucoseTintColor)
                    HStack(spacing: 8) {
                        badge(systemName: "arrow.triangle.2.circlepath", color: color)
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(minutes < 90 ? String(minutes) : String(minutes / 60))
                                .font(.system(size: 28, weight: .bold))
                            Text(minutes < 90
                                ? LocalizedString("min", comment: "Unit after the minutes-since-last-reading number")
                                : LocalizedString("hr", comment: "Unit after the hours-since-last-reading number"))
                                .foregroundColor(.secondary)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(sessionLengthFormatter.string(from: TimeInterval(minutes * 60)) ?? "")
                    }
                }
            }
        }
    }

    private static let countdownFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.minute, .second]
        formatter.unitsStyle = .full
        return formatter
    }()

    private static let readingInterval: TimeInterval = 5 * 60
    /// How long past due the countdown holds at 0:00 before the age shows instead.
    private static let readingGrace: TimeInterval = 60

    private func badge(systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .bold))
            .foregroundColor(.white)
            .frame(width: 28, height: 28)
            .background(Circle().fill(color))
            .accessibilityHidden(true)
    }

    /// A hollow variant, for states that are pending rather than alarming.
    private func outlinedBadge(systemName: String, color: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 14, weight: .bold))
            .foregroundColor(color)
            .frame(width: 28, height: 28)
            .overlay(Circle().stroke(color, lineWidth: 2))
            .accessibilityHidden(true)
    }

    private func badge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 14, weight: .bold))
            .foregroundColor(.white)
            .frame(width: 28, height: 28)
            .background(Circle().fill(color))
    }

    // MARK: Message

    private var sessionMessage: String? {
        switch viewModel.lifecycleState {
        case .gracePeriod:
            return LocalizedString("Your sensor has reached the end of its session. Readings continue for up to 12 hours; replace your sensor before then.", comment: "Sensor card message during the grace period")
        case .expired:
            return LocalizedString("Replace your sensor now. You will not receive glucose readings until you do.", comment: "Sensor card message once the session is over")
        case .failed:
            return LocalizedString("Your sensor has stopped working. Remove it and replace it now; you will not receive glucose readings until you do.", comment: "Sensor card message after a sensor failure")
        case .warmup:
            return String(format: LocalizedString("Your sensor is warming up. You will not receive alerts, alarms, or glucose readings during the %@ warmup.", comment: "Sensor card message during warmup (1: warmup duration, e.g. 30-minute)"), warmupDurationString)
        case .unpaired:
            return LocalizedString("Pair a sensor to start receiving glucose readings.", comment: "Sensor card message when the CGM has been added but no sensor paired")
        case .searching, .connecting, .ok:
            return nil
        }
    }

    /// "30-minute" or "1-hour", for the warmup message.
    private var warmupDurationString: String {
        let minutes = Int((viewModel.warmupDuration / 60).rounded())
        if minutes % 60 == 0 {
            let hours = minutes / 60
            return String(format: LocalizedString("%d-hour", comment: "Warmup duration in hours, adjectival (1: hours)"), hours)
        }
        return String(format: LocalizedString("%d-minute", comment: "Warmup duration in minutes, adjectival (1: minutes)"), minutes)
    }

    private func color(for colorStyle: ColorStyle) -> Color {
        switch colorStyle {
        case .glucose:
            return glucoseTintColor
        case .warning:
            return guidanceColors.warning
        case .critical:
            return guidanceColors.critical
        case .normal:
            return .primary
        case .dimmed:
            return .secondary
        }
    }


    private var doneButton: some View {
        Button("Done", action: {
            self.didFinish()
        })
    }

}
