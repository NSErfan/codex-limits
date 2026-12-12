//
//  AutomaticBankedResetTests.swift
//  CodexLimitsTests
//
//  Created by Erfan on 12/12/26.
//

import CodexWidgetKit
import XCTest
@testable import CodexLimits

@MainActor
final class AutomaticBankedResetTests: XCTestCase {
    func testCollectorRecordsResetAndAppSeesItsResultOnRelaunch() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        await fixture.enableResets()
        fixture.restoresAllowance = true
        let collected = await fixture.collect()
        XCTAssertTrue(collected)
        XCTAssertEqual(try fixture.requests().count, 1)
        let history = UsageHistory(localDirectory: fixture.directory, installationID: "reader")
        let samples = await history.load().samples
        // Initial app reading, then both sides of the collector's redemption.
        XCTAssertEqual(samples.map(\.remainingPercent), [10, 10, 100])
        XCTAssertEqual(fixture.widgetStore.read()?.window?.remainingPercent, 100)
        XCTAssertTrue(fixture.monitor().resetMessage?.contains("used automatically") == true)
    }

    func testCollectorAndMenuCannotSpendConcurrentlyOrRetryAfterLostReply() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        await fixture.enableResets()
        fixture.reply = nil
        fixture.beforeAuthorization = { await fixture.monitor().refresh() }
        _ = await fixture.collect()
        let relaunched = fixture.monitor()
        XCTAssertTrue(relaunched.resetMessage?.contains("Couldn’t confirm") == true)
        await relaunched.refresh()
        _ = await fixture.collect()
        XCTAssertEqual(fixture.attempts, 1)
        XCTAssertEqual(try fixture.requests().count, 1)
    }

    func testCollectorRequiresBothPreferencesAndFreshUsage() async {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.defaults.set(true, forKey: BackgroundCollection.preferenceKey)
        _ = await fixture.collect()
        await fixture.enableResets()
        fixture.cached = true
        _ = await fixture.collect()
        fixture.cached = false
        fixture.defaults.set(false, forKey: BackgroundCollection.preferenceKey)
        _ = await fixture.collect()
        XCTAssertEqual(fixture.attempts, 0)
        await fixture.monitor().refresh()
        XCTAssertEqual(fixture.attempts, 1, "Disabling the helper must not turn off the menu app")
    }

    func testCollectorRechecksConsentBeforeSendingRequest() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        await fixture.enableResets()
        fixture.beforeAuthorization = {
            fixture.defaults.set(false, forKey: BackgroundCollection.preferenceKey)
        }
        let collected = await fixture.collect()
        XCTAssertTrue(collected)
        XCTAssertEqual(fixture.attempts, 1)
        XCTAssertTrue(try fixture.requests().isEmpty)
        XCTAssertEqual(fixture.widgetStore.read()?.window?.remainingPercent, 10)
    }

    func testSecondProfileOptInAndReservationAreRespectedAcrossProfiles() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.defaults.set(true, forKey: UsageAccount.secondCodexEnabledKey)
        fixture.defaults.set(true, forKey: BackgroundCollection.preferenceKey)
        let second = fixture.monitor(account: .secondaryCodex)
        await second.refresh()
        second.setAutomaticResetEnabled(true)
        _ = await fixture.collect()
        XCTAssertEqual(fixture.attempts, 0)
        _ = await fixture.collect(account: .secondaryCodex)
        XCTAssertEqual(fixture.profile, .secondary)
        let first = fixture.monitor()
        await first.refresh()
        first.setAutomaticResetEnabled(true)
        await first.refresh()
        XCTAssertEqual(fixture.attempts, 1)
        XCTAssertEqual(try fixture.requests().count, 1)
    }

    func testOptInPersistsAndRedeemsOnlySoonestCreditThenReadsBackUsage() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let monitor = fixture.monitor()
        await monitor.refresh()
        XCTAssertFalse(monitor.automaticResetEnabled)
        XCTAssertEqual(fixture.attempts, 0)
        monitor.setAutomaticResetEnabled(true)

        let relaunched = fixture.monitor()
        fixture.restoresAllowance = true
        await relaunched.refresh()
        XCTAssertTrue(relaunched.automaticResetEnabled)
        XCTAssertEqual(fixture.attempts, 1)
        XCTAssertEqual(relaunched.snapshot?.mainLimit.window.remainingPercent, 100)
        XCTAssertTrue(relaunched.resetMessage?.contains("used automatically") == true)
        let requests = try fixture.requests()
        XCTAssertEqual(requests.count, 1)
        let params = try XCTUnwrap(requests.first?["params"] as? [String: String])
        XCTAssertEqual(params["creditId"], "soon")
        XCTAssertNotNil(UUID(uuidString: params["idempotencyKey"] ?? ""))
    }

    func testRechecksAccountAndPaceBeforeWriting() async throws {
        for changed in [Fixture.Change.subscription, .pace] {
            let fixture = Fixture()
            defer { fixture.cleanUp() }
            let monitor = fixture.monitor()
            await monitor.refresh()
            monitor.setAutomaticResetEnabled(true)
            fixture.change = changed
            await monitor.refresh()
            XCTAssertEqual(fixture.attempts, 1)
            XCTAssertTrue(try fixture.requests().isEmpty)
        }
    }

    func testLostReplyDoesNotSpendAgainAcrossRefreshOrRelaunch() async throws {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        fixture.reply = nil
        let monitor = fixture.monitor()
        await monitor.refresh()
        monitor.setAutomaticResetEnabled(true)
        await monitor.refresh()
        XCTAssertTrue(monitor.resetMessage?.contains("Couldn’t confirm") == true)
        await monitor.refresh()
        await fixture.monitor().refresh()
        XCTAssertEqual(fixture.attempts, 1)
        XCTAssertEqual(try fixture.requests().count, 1)
    }

    func testCachedReadingsOtherProfilesAndNewSubscriptionsCannotSpend() async {
        let fixture = Fixture()
        defer { fixture.cleanUp() }
        let monitor = fixture.monitor()
        await monitor.refresh()
        monitor.setAutomaticResetEnabled(true)
        fixture.cached = true
        await monitor.refresh()
        fixture.cached = false
        await fixture.monitor(account: .secondaryCodex).refresh()
        fixture.workspace = "other"
        await monitor.refresh()
        XCTAssertFalse(monitor.automaticResetEnabled)
        XCTAssertEqual(fixture.attempts, 0)
    }

    @MainActor
    private final class Fixture {
        let suite = UUID().uuidString
        lazy var defaults = UserDefaults(suiteName: suite)!
        lazy var directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        lazy var widgetStore = WeeklyWidgetStore(directory: directory.appendingPathComponent("widget"))
        lazy var resetDirectory = directory.appendingPathComponent("BankedResets")
        var beforeAuthorization: (() async -> Void)?
        var workspace = "workspace"
        enum Change { case subscription, pace }
        var change: Change?
        var cached = false
        var attempts = 0
        var profile: CodexProfile?
        var restoresAllowance = false
        var reply: String? = #"{"id":5,"result":{"outcome":"reset"}}"#
        private let input = Pipe()
        private let output = Pipe()

        func enableResets() async {
            let app = monitor()
            await app.refresh()
            app.setAutomaticResetEnabled(true)
            defaults.set(true, forKey: BackgroundCollection.preferenceKey)
        }

        func collect(account: UsageAccount = .primaryCodex) async -> Bool {
            await BackgroundCollector.collectOnce(
                defaults: defaults, historyDirectory: directory, widgetStore: widgetStore, account: account,
                resetDirectory: resetDirectory, consumeReset: consumeReset, fetchUsage: { await self.fetch() }
            )
        }

        private var consumeReset: CodexClient.ConsumeReset {
            { profile, authorize in
                let connection = try await self.connection(profile: profile)
                return try await CodexClient.consumeReset(on: connection, authorize: authorize)
            }
        }

        func monitor(account: UsageAccount = .primaryCodex) -> UsageMonitor {
            UsageMonitor(
                account: account, defaults: defaults, historyDirectory: directory,
                fetchResult: { await self.fetch() },
                resetDirectory: resetDirectory, consumeReset: consumeReset,
                startsAutomatically: false
            )
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        private func fetch() -> UsageFetchResult {
            if cached { return .cached(reading(), nextRefreshAt: .distantFuture) }
            if attempts > 0, restoresAllowance { return .fetched(reading(used: 0)) }
            return .fetched(reading())
        }

        func reading(used: Int = 90) -> UsageSnapshot {
            try! CodexClient.decode(
                rateLimitsResponse: Data(limits(used: used).utf8), usageResponse: nil,
                fetchedAt: Date(), accountResponse: Data(accountResponse.utf8)
            )
        }

        private let accountResponse = #"{"id":4,"result":{"account":{"type":"chatgpt","email":"user@example.test"}}}"#

        private func limits(used: Int) -> String {
            let now = Int(Date().timeIntervalSince1970)
            return """
            {"id":2,"result":{"accountId":"\(workspace)","rateLimits":{"limitId":"codex","primary":{"usedPercent":\(used),"windowDurationMins":10080,"resetsAt":\(now + 345600)}},"rateLimitResetCredits":{"availableCount":2,"credits":[{"id":"later","status":"available","resetType":"codexRateLimits","expiresAt":\(now + 3000)},{"id":"soon","status":"available","resetType":"codexRateLimits","expiresAt":\(now + 1800)}]}}}
            """
        }

        private func connection(profile: CodexProfile) async throws -> CodexAppServerConnection {
            attempts += 1
            self.profile = profile
            let callback = beforeAuthorization
            beforeAuthorization = nil
            await callback?()
            if change == .subscription { workspace = "other" }
            let responses = [
                #"{"id":1,"result":{}}"#, limits(used: change == .pace ? 1 : 90),
                #"{"id":3,"result":{}}"#, accountResponse, reply
            ].compactMap { $0 }.joined(separator: "\n") + "\n"
            try output.fileHandleForWriting.write(contentsOf: Data(responses.utf8))
            try output.fileHandleForWriting.close()
            return CodexAppServerConnection(
                input: input.fileHandleForWriting, output: output.fileHandleForReading,
                start: {}, stop: { [input] in try? input.fileHandleForWriting.close() }
            )
        }

        func requests() throws -> [[String: Any]] {
            try? input.fileHandleForWriting.close()
            let data = input.fileHandleForReading.readDataToEndOfFile()
            return try data.split(separator: 0x0A).compactMap { line in
                let request = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                return request?["method"] as? String == "account/rateLimitResetCredit/consume" ? request : nil
            }
        }
    }
}
