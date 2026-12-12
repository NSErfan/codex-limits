//
//  BankedResetPace.swift
//  CodexLimits
//
//  Created by Erfan on 12/12/26.
//

import CodexWidgetKit
import Foundation

struct BankedResetPace {
    let scheduled: Double
    let afterReset: Double

    init?(weekly: UsageWindow, reserve: Double, now: Date) {
        guard UsagePeriod.weekly.includes(durationMinutes: weekly.durationMinutes),
              weekly.startsAt <= now,
              let scheduled = AllowancePace.dailyPercent(
                remainingPercent: weekly.remainingPercent, reservePercent: reserve,
                resetsAt: weekly.resetsAt, date: now
              ),
              let afterReset = AllowancePace.dailyPercent(
                remainingPercent: 100, reservePercent: reserve,
                resetsAt: now.addingTimeInterval(7 * 86_400), date: now
              ) else { return nil }
        self.scheduled = scheduled
        self.afterReset = afterReset
    }

    static func candidate(
        in snapshot: UsageSnapshot, reserve: Double, now: Date
    ) -> ResetCredit? {
        guard snapshot.subscriptionKey != nil,
              (0...30).contains(now.timeIntervalSince(snapshot.fetchedAt)),
              let weekly = snapshot.limit(for: .weekly, provider: .codex)?.window,
              let pace = Self(weekly: weekly, reserve: reserve, now: now),
              pace.afterReset > pace.scheduled else { return nil }
        // CodexClient orders available credits by expiry. Count-only placeholders
        // and unknown reset types must never turn into a request to spend a credit.
        return snapshot.resetCredits.first {
            guard $0.resetType == "codexRateLimits", let expiry = $0.expiresAt,
                  !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
            return expiry > now && expiry.timeIntervalSince(now) <= 3_600
        }
    }
}
