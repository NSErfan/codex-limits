//
//  AutomaticBankedResetTests.swift
//  CodexLimitsTests
//
//  Created by Erfan on 12/12/26.
//

import XCTest
@testable import CodexLimits

@MainActor
final class AutomaticBankedResetTests: XCTestCase {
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
        var workspace = "workspace"
        enum Change { case subscription, pace }
        var change: Change?
        var cached = false
        var attempts = 0
        var restoresAllowance = false
        var reply: String? = #"{"id":5,"result":{"outcome":"reset"}}"#
        private let input = Pipe()
        private let output = Pipe()

        func monitor(account: UsageAccount = .primaryCodex) -> UsageMonitor {
            UsageMonitor(
                account: account, defaults: defaults, historyDirectory: directory,
                fetchResult: { await self.fetch() },
                consumeReset: { _, authorize in
                    let connection = try await self.connection()
                    return try await CodexClient.consumeReset(on: connection, authorize: authorize)
                },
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

        private func connection() throws -> CodexAppServerConnection {
            attempts += 1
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
