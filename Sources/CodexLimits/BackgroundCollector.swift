import Foundation
import CodexWidgetKit

/// The bundled LaunchAgent checks enabled accounts, applies opted-in resets
/// and records usage without starting the menu-bar app.
enum BackgroundCollector {
    static let argument = "--collect"
    static let installationIDKey = "collectorHistoryInstallationID"

    static func shouldRun(arguments: [String]) -> Bool {
        arguments.dropFirst().contains(argument)
    }

    static func collectOnce() async -> Bool {
        // Must precede any preference or history access.
        LegacyBundleMigration.run()
        return await collectEnabledAccounts(defaults: .standard) { account in
            await collectOnce(
                defaults: .standard,
                historyDirectory: UsageMonitor.historyDirectory(account: account),
                account: account,
                fetchUsage: {
                    try await scheduledFetch(provider: account.provider, fetch: { try await account.fetchUsage() })
                }
            )
        }
    }

    /// Collects each enabled account, in turn; true when any collection succeeded.
    static func collectEnabledAccounts(
        defaults: UserDefaults,
        collect: (UsageAccount) async -> Bool
    ) async -> Bool {
        var collectedAny = false
        let accounts = UsageAccount.enabledAccounts(
            providers: ProviderEnablement.enabledProviders(in: defaults),
            secondCodexEnabled: defaults.bool(forKey: UsageAccount.secondCodexEnabledKey)
        )
        for account in accounts {
            let collected = await collect(account)
            collectedAny = collectedAny || collected
        }
        return collectedAny
    }

    static func scheduledFetch(
        provider: UsageProvider,
        now: @Sendable () -> Date = { Date() },
        sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        fetch: @Sendable () async throws -> UsageFetchResult
    ) async throws -> UsageFetchResult {
        let result = try await fetch()
        guard provider.refreshSchedule == .fetchDeadline, let next = result.nextRefreshAt else { return result }
        let delay = next.timeIntervalSince(now())
        // launchd's fixed cadence can arrive just before the prior check's deadline.
        // Wait outside the lock, then recheck once so the collector doesn't skip a whole period.
        guard delay > 0, delay <= 60 else { return result }
        try await sleep(delay)
        return try await fetch()
    }

    @MainActor
    static func collectOnce(
        defaults: UserDefaults,
        historyDirectory: URL,
        widgetStore: WeeklyWidgetStore? = nil,
        account: UsageAccount = .primaryCodex,
        resetDirectory: URL = BankedResetCoordinator.sharedDirectory,
        consumeReset: @escaping CodexClient.ConsumeReset = CodexClient.redeem,
        fetchUsage: @Sendable () async throws -> UsageFetchResult
    ) async -> Bool {
        guard let result = try? await fetchUsage() else { return false }
        let snapshot: UsageSnapshot
        let updated: UsageSnapshot?
        switch result {
        case let .fetched(fresh, _):
            snapshot = fresh
            let resets = BankedResetCoordinator(account: account, defaults: defaults, directory: resetDirectory,
                                                consumeReset: consumeReset)
            updated = await resets.check(fresh, isActive: {
                defaults.bool(forKey: BackgroundCollection.preferenceKey)
            }, fetchUsage: fetchUsage)?.updated
        case let .cached(saved, _):
            snapshot = saved
            updated = nil
        case .deferred:
            return false
        }

        guard let location = account.historyLocation(at: historyDirectory, subscription: snapshot.subscriptionKey)
        else { return false }
        let provider = account.provider
        let history = UsageHistory(
            localDirectory: location.directory,
            installationID: installationID(in: defaults)
        )
        let periodHistory = UsagePeriodHistory(
            localDirectory: location.directory,
            installationID: installationID(in: defaults),
            provider: provider
        )
        var success = true
        for reading in [snapshot, updated].compactMap({ $0 }) {
            let window = reading.mainLimit.window
            let sample = UsageSample(
                observedAt: reading.fetchedAt,
                remainingPercent: window.remainingPercent,
                resetsAt: window.resetsAt,
                durationMinutes: window.durationMinutes
            )
            let recorded = await history.record(sample)
            let periods = await periodHistory.record(reading)
            if recorded.errorMessage != nil || periods.errorMessage != nil { success = false }
        }
        if account.publishesWeeklyWidget {
            let store = widgetStore ?? .shared(provider: provider) ?? WeeklyWidgetStore(
                directory: historyDirectory.appendingPathComponent("WeeklyWidget", isDirectory: true),
                provider: provider
            )
            WeeklyWidgetPublisher.publish(updated ?? snapshot, writer: .collector, store: store,
                                          safetyBuffer: defaults.object(forKey: UsageMonitor.safetyBufferKey) as? Double ?? 3,
                                          provider: provider)
        }
        return success
    }

    /// The collector writes under its own history installation so its files
    /// never race the app's uncoordinated writes to the same day file.
    static func installationID(in defaults: UserDefaults) -> String {
        if let existing = defaults.string(forKey: installationIDKey),
           let uuid = UUID(uuidString: existing) {
            return uuid.uuidString.lowercased()
        }
        let created = UUID().uuidString.lowercased()
        defaults.set(created, forKey: installationIDKey)
        return created
    }
}
