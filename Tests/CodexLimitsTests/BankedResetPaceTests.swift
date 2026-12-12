//
//  BankedResetPaceTests.swift
//  CodexLimitsTests
//
//  Created by Erfan on 12/12/26.
//

import XCTest
@testable import CodexLimits

final class BankedResetPaceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testUsesActualWeeklyDeadlineEvenWhenFiveHourBalanceIsLower() throws {
        let reading = snapshot(remaining: 25, days: 2)
        let weekly = try XCTUnwrap(reading.limit(for: .weekly, provider: .codex)?.window)
        let pace = try XCTUnwrap(BankedResetPace(weekly: weekly, reserve: 3, now: now))
        XCTAssertEqual(pace.scheduled, 11)
        XCTAssertEqual(pace.afterReset, 97.0 / 7, accuracy: 0.0001)
        XCTAssertNotNil(candidate(reading))
        XCTAssertNil(candidate(snapshot(remaining: 25, days: 1)))
        XCTAssertNil(candidate(snapshot(remaining: 51.5, days: 3.5))) // Exactly 97/7 per day.
        XCTAssertNil(candidate(snapshot(remaining: 4, days: 1.0 / 24)))
        XCTAssertNotNil(candidate(snapshot(remaining: 0, days: 1.0 / 24)))
    }

    func testOnlyAvailableDuringLastHourWithKnownExpiryAndResetType() {
        XCTAssertNotNil(candidate(snapshot(expiry: 3_600)))
        XCTAssertNotNil(candidate(snapshot(expiry: 1)))
        XCTAssertNil(candidate(snapshot(expiry: 3_601)))
        XCTAssertNil(candidate(snapshot(expiry: 0)))
        XCTAssertNil(candidate(snapshot(expiry: -1)))
        XCTAssertNil(candidate(snapshot(expiry: nil)))
        XCTAssertNil(candidate(snapshot(type: "unknown")))
        XCTAssertNil(candidate(snapshot(type: nil)))
    }

    func testRejectsExpiredOrImplausibleWindowsAndStaleObservations() {
        XCTAssertNil(candidate(snapshot(days: 0)))
        XCTAssertNil(candidate(snapshot(days: 8)))
        XCTAssertNil(candidate(snapshot(age: 31)))
        XCTAssertNil(candidate(snapshot(age: -1)))
        XCTAssertNil(candidate(snapshot(subscription: nil)))
    }

    private func candidate(_ snapshot: UsageSnapshot) -> ResetCredit? {
        BankedResetPace.candidate(in: snapshot, reserve: 3, now: now)
    }

    private func snapshot(
        remaining: Double = 20, days: Double = 4, expiry: Double? = 1800,
        type: String? = "codexRateLimits", age: Double = 0,
        subscription: UsageSubscriptionKey? = .init(workspaceID: "w", accountName: "a")
    ) -> UsageSnapshot {
        let short = UsageWindow(remainingPercent: 0, resetsAt: now.addingTimeInterval(600), durationMinutes: 300)
        let weekly = UsageWindow(remainingPercent: remaining, resetsAt: now.addingTimeInterval(days * 86_400),
                                 durationMinutes: 10_080)
        return UsageSnapshot(
            mainLimit: .init(limitId: "codex", name: "Short", window: short),
            otherLimits: [.init(limitId: "codex", name: "Weekly", window: weekly)], tokenHistory: [],
            resetCredits: [.init(id: "c", title: nil, expiresAt: expiry.map(now.addingTimeInterval), resetType: type)],
            fetchedAt: now.addingTimeInterval(-age), subscriptionKey: subscription
        )
    }
}
