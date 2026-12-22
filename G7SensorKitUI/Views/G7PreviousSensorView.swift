//
//  G7PreviousSensorView.swift
//  G7SensorKitUI
//
//  Copyright © 2026 LoopKit Authors. All rights reserved.
//

import G7SensorKit
import LoopKitUI
import SwiftUI

/// The sensor before the current one: what it was, when it ran, how it ended.
struct G7PreviousSensorView: View {
    let record: G7SensorRecord

    @Environment(\.guidanceColors) private var guidanceColors

    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    private let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 2
        return formatter
    }()

    var body: some View {
        List {
            Section(header: Text(LocalizedString("Sensor", comment: "Section header for sensor details"))) {
                G7SensorIdentityRows(
                    model: record.model?.displayName(sessionLength: record.sessionLength) ?? record.sensorID,
                    name: record.sensorID,
                    serialNumber: record.serialNumber,
                    pairingCode: record.pairingCode
                )
            }

            Section(header: Text(LocalizedString("Session", comment: "Section header for the previous sensor's session dates"))) {
                if let activatedAt = record.activatedAt {
                    LabeledValueView(
                        label: LocalizedString("Sensor Start", comment: "title for g7 settings row showing sensor start time"),
                        value: dateFormatter.string(from: activatedAt)
                    )
                }
                if let pairedAt = record.pairedAt {
                    LabeledValueView(
                        label: LocalizedString("Paired", comment: "Row label for when the sensor was paired"),
                        value: dateFormatter.string(from: pairedAt)
                    )
                }
                // When the failure was first seen; the state name itself stays in the issue report.
                if showsFailureRow, let failedAt = record.failedAt {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(guidanceColors.critical)
                        Text(failureLabel)
                        Spacer()
                        Text(dateFormatter.string(from: failedAt))
                            .foregroundColor(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                if !showsFailureRow || record.endReason != .failed {
                    LabeledValueView(
                        label: endLabel,
                        value: dateFormatter.string(from: record.endedAt)
                    )
                }
                if let activatedAt = record.activatedAt {
                    LabeledValueView(
                        label: LocalizedString("Worn For", comment: "Row label for how long the previous sensor was in use"),
                        value: durationFormatter.string(from: record.endedAt.timeIntervalSince(activatedAt)) ?? ""
                    )
                }
            }
        }
        .insetGroupedListStyle()
        .navigationBarTitle(Text(LocalizedString("Previous Sensor", comment: "Navigation title of the previous sensor page")), displayMode: .inline)
    }

    private var showsFailureRow: Bool {
        record.failureMessage != nil && record.failedAt != nil
    }

    private var failureLabel: String {
        if record.failureMessage == String(describing: AlgorithmState.State.transmitterFailed) {
            return LocalizedString("Transmitter Failed", comment: "Row label for when the previous sensor's transmitter was first seen to have failed")
        }
        return LocalizedString("Sensor Failed", comment: "Row label for when the previous sensor was first seen to have failed")
    }

    private var endLabel: String {
        switch record.endReason {
        case .replaced:
            return LocalizedString("Replaced", comment: "Row label for when the previous sensor was replaced")
        case .deleted:
            return LocalizedString("Removed", comment: "Row label for when the previous sensor's CGM was deleted")
        case .failed:
            return LocalizedString("Failed", comment: "Row label for when the previous sensor failed")
        case .sessionEnded:
            return LocalizedString("Session Ended", comment: "Row label for when the previous sensor's session ended")
        case .userEnded:
            return LocalizedString("Ended", comment: "Row label for when the previous sensor's session was ended before a replacement was paired")
        }
    }
}
