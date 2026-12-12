//
//  BankedResetSettings.swift
//  CodexLimits
//
//  Created by Erfan on 12/12/26.
//

import SwiftUI

struct BankedResetSettings: View {
    @ObservedObject var monitor: UsageMonitor
    let snapshot: UsageSnapshot
    @AppStorage(UsageMonitor.safetyBufferKey) private var reserve = 3.0

    var body: some View {
        Toggle("Automatically use expiring banked resets", isOn: Binding(
            get: { monitor.automaticResetEnabled },
            set: { enabled in
                monitor.setAutomaticResetEnabled(enabled)
                if enabled { Task { await monitor.refresh() } }
            }
        ))
        .disabled(snapshot.subscriptionKey == nil || (monitor.requiresLogin && !monitor.automaticResetEnabled))

        VStack(alignment: .leading, spacing: 4) {
            Text("Checks now and on refresh. Uses a banked reset in its last hour only if a new week gives you more per day after your reserve. This replaces your scheduled reset.")
            Text("With Background updates on, checks continue after you quit while your Mac is awake.")
            if snapshot.subscriptionKey == nil {
                Text("Update Codex CLI and refresh to identify this subscription.")
            } else if let weekly = snapshot.limit(for: .weekly, provider: .codex)?.window,
                      let pace = BankedResetPace(weekly: weekly, reserve: reserve, now: snapshot.fetchedAt) {
                Text("At last check: \(rate(pace.scheduled)) until reset · \(rate(pace.afterReset)) with reset")
                    .monospacedDigit()
            }
            if let message = monitor.resetMessage {
                Text(message)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func rate(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(2))))%/day"
    }
}
