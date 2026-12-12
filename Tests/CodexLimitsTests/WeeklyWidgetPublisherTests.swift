import CodexWidgetKit
import Foundation
import XCTest
@testable import CodexLimits

final class WeeklyWidgetPublisherTests: XCTestCase {
    private let now = Date()

    func testWeeklySelectionIgnoresMoreConstrainedShortWindowAndModelLimits() {
        let usage = snapshot()
        let value = WeeklyWidgetPublisher.snapshot(from: usage)
        XCTAssertEqual(value.window?.remainingPercent, 68)
        XCTAssertEqual(value.samples.count, 1)
        XCTAssertEqual(value.samples.first?.remainingPercent, 68)
    }

    func testNoWeeklyLimitProducesUnavailableState() {
        let usage = snapshot(includeWeekly: false)
        let value = WeeklyWidgetPublisher.snapshot(from: usage)
        XCTAssertNil(value.window)
        XCTAssertNil(value.pace)
        XCTAssertEqual(value.status(at: now), .unavailable)
    }

    func testClaudeWeeklySelectionExcludesCodexAndModelAllowances() {
        let weekly = UsageWindow(remainingPercent: 42, resetsAt: now.addingTimeInterval(86_400), durationMinutes: 10_080)
        let model = UsageWindow(remainingPercent: 5, resetsAt: weekly.resetsAt, durationMinutes: 10_080)
        let short = UsageWindow(remainingPercent: 1, resetsAt: weekly.resetsAt, durationMinutes: 300)
        let usage = UsageSnapshot(
            mainLimit: .init(limitId: "claude", name: "Session", window: short),
            otherLimits: [
                .init(limitId: "claude-sonnet", name: "Sonnet", window: model),
                .init(limitId: "codex", name: "Codex", window: model),
                .init(limitId: "claude", name: "All models", window: weekly)
            ],
            tokenHistory: [], resetCredits: [], fetchedAt: now
        )

        let value = WeeklyWidgetPublisher.snapshot(from: usage, provider: .claude)
        XCTAssertEqual(value.window?.remainingPercent, 42)
        XCTAssertEqual(value.samples.map(\.remainingPercent), [42])

        let modelOnly = UsageSnapshot(
            mainLimit: .init(limitId: "claude-sonnet", name: "Sonnet", window: model),
            otherLimits: [], tokenHistory: [], resetCredits: [], fetchedAt: now
        )
        XCTAssertNil(WeeklyWidgetPublisher.snapshot(from: modelOnly, provider: .claude).window)
    }

    func testPublishingClaudeCannotOverwriteCodexStore() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let codex = WeeklyWidgetStore(directory: folder)
        let claude = WeeklyWidgetStore(directory: folder, provider: .claude)
        WeeklyWidgetPublisher.publish(snapshot(), writer: .app, store: codex)
        let previous = try XCTUnwrap(codex.read())
        let usage = UsageSnapshot(
            mainLimit: .init(limitId: "claude", name: "All models", window: .init(
                remainingPercent: 42, resetsAt: now.addingTimeInterval(86_400), durationMinutes: 10_080
            )),
            otherLimits: [], tokenHistory: [], resetCredits: [], fetchedAt: now.addingTimeInterval(60)
        )

        WeeklyWidgetPublisher.publish(usage, writer: .collector, store: codex, provider: .claude)
        XCTAssertEqual(codex.read(), previous)
        XCTAssertNil(claude.read())
        WeeklyWidgetPublisher.publish(usage, writer: .collector, store: claude, provider: .claude)
        XCTAssertEqual(claude.read()?.window?.remainingPercent, 42)
        XCTAssertEqual(codex.read(), previous)
    }

    func testWeeklyPaceUsesForecastRulesAndSafetyBuffer() {
        for (remaining, expected) in [(20.0, WeeklyPace.slowDown), (59, .onTrack), (80, .roomToUseMore)] {
            let weekly = UsageWindow(remainingPercent: remaining, resetsAt: now.addingTimeInterval(4 * 86_400), durationMinutes: 10_080)
            let usage = UsageSnapshot(mainLimit: .init(limitId: "codex", name: "Weekly", window: weekly),
                                      otherLimits: [], tokenHistory: [], resetCredits: [], fetchedAt: now)
            XCTAssertEqual(WeeklyWidgetPublisher.snapshot(from: usage).pace, expected)
            if remaining == 59 {
                XCTAssertEqual(WeeklyWidgetPublisher.snapshot(from: usage, safetyBuffer: 20).pace, .slowDown)
            }
        }
    }

    func testSuggestedDailyPaceMatchesDashboardForBothProvidersAndCustomReserve() throws {
        for provider in UsageProvider.allCases {
            let weekly = UsageWindow(remainingPercent: 68, resetsAt: now.addingTimeInterval(4 * 86_400), durationMinutes: 10_080)
            let usage = UsageSnapshot(mainLimit: .init(limitId: provider.rawValue, name: "Weekly", window: weekly),
                                      otherLimits: [], tokenHistory: [], resetCredits: [], fetchedAt: now)
            for reserve in [3.0, 8, 70] {
                let value = WeeklyWidgetPublisher.snapshot(from: usage, safetyBuffer: reserve, provider: provider)
                let forecast = ForecastEngine.evaluate(window: weekly, samples: [], tokenHistory: [],
                                                       safetyBuffer: reserve, now: now, previousStatus: nil)
                XCTAssertEqual(value.reservePercent, reserve)
                XCTAssertEqual(try XCTUnwrap(value.suggestedDailyPercent(at: now)), forecast.recommendedPercentPerDay, accuracy: 0.0001)
            }
        }
    }

    func testProviderWithoutAWeeklyAllowanceDoesNotPublishWidgetData() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = WeeklyWidgetStore(directory: folder, provider: .copilot)
        let monthly = UsageWindow(remainingPercent: 70, resetsAt: now.addingTimeInterval(10 * 86_400),
                                  durationMinutes: 31 * 1_440)
        let usage = UsageSnapshot(mainLimit: .init(limitId: "copilot", name: "Premium requests", window: monthly),
                                  otherLimits: [], tokenHistory: [], resetCredits: [], fetchedAt: now)

        WeeklyWidgetPublisher.publish(usage, writer: .app, store: store, provider: .copilot)

        XCTAssertNil(store.read())
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor
    func testMonitorPublishesWeeklyReadingAfterSuccessfulRefreshAndPreservesItOnFailure() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "WeeklyWidgetPublisherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = WeeklyWidgetStore(directory: folder.appendingPathComponent("widget"))
        let usage = snapshot()
        let monitor = UsageMonitor(
            defaults: defaults, historyDirectory: folder.appendingPathComponent("history"),
            widgetStore: store, fetchUsage: { usage }, startsAutomatically: false
        )
        await monitor.refresh()
        XCTAssertEqual(store.read()?.window?.remainingPercent, 68)
        let failing = UsageMonitor(
            defaults: defaults, historyDirectory: folder.appendingPathComponent("history"),
            widgetStore: store, fetchUsage: { throw CodexClientError.invalidResponse },
            recoveryDelaysNanoseconds: [], startsAutomatically: false
        )
        await failing.refresh()
        XCTAssertEqual(store.read()?.fetchedAt, usage.fetchedAt)
        XCTAssertEqual(store.read()?.window?.remainingPercent, 68)
    }

    func testBackgroundCollectorPublishesWeeklyLimitEvenWhenMainLimitIsShort() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "WeeklyWidgetPublisherTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = WeeklyWidgetStore(directory: folder.appendingPathComponent("widget"))
        let usage = snapshot()
        let success = await BackgroundCollector.collectOnce(
            defaults: defaults, historyDirectory: folder.appendingPathComponent("history"),
            widgetStore: store, fetchUsage: { .fetched(usage) }
        )
        XCTAssertTrue(success)
        XCTAssertEqual(store.read()?.window?.remainingPercent, 68)
    }

    private func snapshot(includeWeekly: Bool = true) -> UsageSnapshot {
        let weekly = UsageWindow(remainingPercent: 68, resetsAt: now.addingTimeInterval(86_400), durationMinutes: 10_080)
        return UsageSnapshot(
            mainLimit: .init(limitId: "codex", name: "Codex", window: .init(remainingPercent: 2, resetsAt: weekly.resetsAt, durationMinutes: 300)),
            otherLimits: [.init(limitId: "model", name: "Model", window: weekly)] + (includeWeekly ? [.init(limitId: "codex", name: "Weekly", window: weekly)] : []),
            tokenHistory: [], resetCredits: [], fetchedAt: now
        )
    }
}
