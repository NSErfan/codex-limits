import AppKit
import Combine
import CodexWidgetKit
import Foundation

@MainActor
final class UsageMonitor: ObservableObject {
    nonisolated static let safetyBufferKey = "safetyBuffer"
    nonisolated static let paceTargetCreditIDKey = "paceTargetCreditID"

    let account: UsageAccount
    var provider: UsageProvider { account.provider }
    @Published private(set) var requiresLogin = false
    @Published private(set) var requiresInstallation = false
    @Published private(set) var snapshot: UsageSnapshot?
    @Published private(set) var forecast: Forecast?
    @Published private(set) var samples: [UsageSample] = []
    @Published private var periodSamples: [UsagePeriod: [UsageSample]] = [:]
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var refreshMessage: String?
    @Published private(set) var resetMessage: String?
    @Published private var resetSubscription: String?
    @Published private(set) var syncFolderName: String?
    @Published private(set) var syncErrorMessage: String?

    private var stateKey: String { account.preferenceKey("usageState") }
    private static let historyInstallationIDKey = "historyInstallationID"
    private let defaults: UserDefaults
    private let fetchUsage: @Sendable () async throws -> UsageFetchResult
    private let consumeReset: CodexClient.ConsumeReset
    private let recoveryDelaysNanoseconds: [UInt64]
    private let sleepBeforeRecovery: @Sendable (UInt64) async throws -> Void
    private let historyDirectory: URL
    private let historyInstallationID: String
    private let historyNow: @Sendable () -> Date
    private var history: HistoryStores?
    private let widgetStore: WeeklyWidgetStore?
    private var previousStatus: PaceStatus?
    private var cancellables: Set<AnyCancellable> = []
    private var recoveryTask: Task<Void, Never>?
    private var automaticRefreshTask: Task<Void, Never>?
    private var lifecycle = Lifecycle.idle
    private var historyPrepared = false
    private var historyUsesFiles = false
    private var periodHistoryUsesFiles = false
    private var configuredSyncDirectory: URL?
    private var historyConnectionActive = false

    init(
        account: UsageAccount = .primaryCodex,
        defaults: UserDefaults = .standard,
        historyDirectory: URL? = nil,
        historyNow: @escaping @Sendable () -> Date = { Date() },
        widgetStore: WeeklyWidgetStore? = nil,
        fetchUsage: (@Sendable () async throws -> UsageSnapshot)? = nil,
        fetchResult: (@Sendable () async throws -> UsageFetchResult)? = nil,
        consumeReset: @escaping CodexClient.ConsumeReset = { try await CodexClient.consumeReset(profile: $0, authorize: $1) },
        recoveryDelaysNanoseconds: [UInt64] = [
            2_000_000_000,
            10_000_000_000,
            30_000_000_000
        ],
        sleepBeforeRecovery: @escaping @Sendable (UInt64) async throws -> Void = {
            try await Task.sleep(nanoseconds: $0)
        },
        startsAutomatically: Bool = true
    ) {
        self.account = account
        self.defaults = defaults
        self.consumeReset = consumeReset
        resetSubscription = defaults.string(forKey: account.preferenceKey("automaticResetSubscription"))
        let provider = account.provider
        let localHistory = historyDirectory ?? Self.historyDirectory(account: account)
        self.historyDirectory = localHistory
        self.historyNow = historyNow
        self.widgetStore = account.publishesWeeklyWidget
            ? widgetStore ?? .shared(provider: provider) ?? WeeklyWidgetStore(
                directory: localHistory.appendingPathComponent("WeeklyWidget", isDirectory: true),
                provider: provider
            )
            : nil
        if let fetchResult {
            self.fetchUsage = fetchResult
        } else if let fetchUsage {
            self.fetchUsage = { .fetched(try await fetchUsage()) }
        } else {
            self.fetchUsage = { try await account.fetchUsage() }
        }
        self.recoveryDelaysNanoseconds = recoveryDelaysNanoseconds
        self.sleepBeforeRecovery = sleepBeforeRecovery
        if let data = defaults.data(forKey: account.preferenceKey("usageState")),
           let state = try? JSONDecoder().decode(StoredState.self, from: data) {
            snapshot = state.snapshot
            if account != .secondaryCodex || state.snapshot?.subscriptionKey != nil {
                samples = state.samples
                periodSamples = state.periodSamples ?? [:]
                previousStatus = state.previousStatus
            }
        }

        let installationID: String
        if let existing = defaults.string(forKey: Self.historyInstallationIDKey),
           let uuid = UUID(uuidString: existing) {
            installationID = uuid.uuidString.lowercased()
        } else {
            installationID = UUID().uuidString.lowercased()
            defaults.set(installationID, forKey: Self.historyInstallationIDKey)
        }
        historyInstallationID = installationID
        history = makeHistory(for: snapshot)
        if provider.periods.contains(.weekly) {
            periodSamples[.weekly] = Self.mergedSamples(
                periodSamples[.weekly] ?? [],
                Self.weeklySamples(from: self.widgetStore, provider: provider)
            )
        }
        recalculate()

        if startsAutomatically {
            Task { [weak self] in
                // A stop() before this task runs, such as for a turned-off provider, wins.
                guard self?.lifecycle == .idle else { return }
                await self?.start()
            }
        }
    }

    var menuBarText: String {
        Self.menuBarText(remainingPercent: snapshot?.mainLimit.window.remainingPercent)
    }

    var weeklyWidgetSnapshot: WeeklyWidgetSnapshot? { widgetStore?.read() }
    var allowsHistorySync: Bool { account != .secondaryCodex || snapshot?.subscriptionKey != nil }
    var historyRequiresCLIUpdate: Bool { !allowsHistorySync && snapshot?.historyRequiresCLIUpdate == true }

    var historyAvailabilityMessage: String? {
        guard !allowsHistorySync else { return nil }
        guard snapshot != nil else { return "Load Codex 2 usage to enable history sync." }
        if historyRequiresCLIUpdate {
            return "This version of Codex CLI can’t identify the subscription. Update Codex CLI, then refresh Codex 2."
        }
        return "History is paused until Codex reports the signed-in account and workspace."
    }

    var currentWindowSamples: [UsageSample] {
        Self.windowSamples(samples, reset: snapshot?.mainLimit.window.resetsAt)
    }

    func samples(for period: UsagePeriod) -> [UsageSample] {
        let saved = samples + (periodSamples[period] ?? [])
        let matching = saved.filter { period.includes(durationMinutes: $0.durationMinutes) }
        let observation = snapshot?.sample(for: period, provider: provider)
        return Self.mergedSamples(matching, observation.map { [$0] } ?? [])
    }

    nonisolated static func menuBarText(remainingPercent: Double?) -> String {
        guard let remainingPercent else { return "—" }
        return "\(Int(remainingPercent.rounded()))%"
    }

    nonisolated static func windowSamples(_ samples: [UsageSample], reset: Date?) -> [UsageSample] {
        guard let reset else { return [] }
        return samples
            .filter { UsageWindow.hasSameReset($0.resetsAt, reset) }
            .sorted { $0.observedAt < $1.observedAt }
    }

    private nonisolated static func weeklySamples(
        from store: WeeklyWidgetStore?,
        provider: UsageProvider
    ) -> [UsageSample] {
        guard let store, store.provider == provider, let snapshot = store.read(),
              snapshot.status(at: snapshot.fetchedAt) != .unavailable,
              let window = snapshot.window,
              window.resetsAt.timeIntervalSince(window.startsAt) == Double(UsagePeriod.weekly.durationMinutes) * 60
        else { return [] }
        return snapshot.samples.filter {
            $0.date >= window.startsAt && $0.date <= snapshot.fetchedAt
                && $0.remainingPercent.isFinite && (0 ... 100).contains($0.remainingPercent)
        }.map {
            UsageSample(
                observedAt: $0.date,
                remainingPercent: $0.remainingPercent,
                resetsAt: window.resetsAt,
                durationMinutes: UsagePeriod.weekly.durationMinutes
            )
        }
    }

    /// Begins automatic refreshes and refreshes once. Subscriptions are made before
    /// any suspension, so a stop() that arrives while that refresh runs always wins.
    func start() async {
        guard lifecycle != .running else { return }
        lifecycle = .running

        if provider.refreshSchedule == .fixedInterval {
            Timer.publish(every: provider.refreshInterval, on: .main, in: .common)
                .autoconnect()
                .sink { [weak self] _ in
                    Task { @MainActor in await self?.refreshAutomatically() }
                }
                .store(in: &cancellables)
        }

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in await self?.refreshAutomatically() }
            }
            .store(in: &cancellables)

        await refresh()
    }

    /// Ends automatic refreshes and retries, and refuses later refreshes until start().
    /// A fetch already in progress still completes and saves its reading.
    func stop() {
        lifecycle = .stopped
        cancellables.removeAll()
        automaticRefreshTask?.cancel()
        automaticRefreshTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
    }

    private func refreshAutomatically() async {
        guard lifecycle == .running else { return }
        await refresh()
    }

    @discardableResult
    func refresh() async -> Bool {
        recoveryTask?.cancel()
        recoveryTask = nil
        return await refresh(recoveryAttempt: 0)
    }

    @discardableResult
    private func refresh(recoveryAttempt: Int) async -> Bool {
        guard lifecycle != .stopped, !isRefreshing else { return false }
        isRefreshing = true
        var nextAutomaticRefresh: Date?
        defer {
            isRefreshing = false
            scheduleAutomaticRefresh(at: nextAutomaticRefresh)
        }

        await prepareHistory()
        if !historyUsesFiles || !periodHistoryUsesFiles {
            await loadHistory()
        }
        // stop() may have arrived while history loaded; only a fetch already started may finish.
        guard lifecycle != .stopped else { return false }

        let fetchUsage = self.fetchUsage
        let fetchTask = Task { try await fetchUsage() }
        let exchangeErrorMessage = await exchangeHistory()
        recalculate()
        persist()

        do {
            switch try await fetchTask.value {
            case let .fetched(newSnapshot, nextRefreshAt):
                nextAutomaticRefresh = nextRefreshAt
                await accept(newSnapshot, exchangeErrorMessage: exchangeErrorMessage)
                errorMessage = nil
                refreshMessage = historyAvailabilityMessage
                requiresLogin = false
                requiresInstallation = false
                await tryAutomaticReset(for: newSnapshot)
                return true
            case let .cached(cached, nextRefreshAt):
                nextAutomaticRefresh = nextRefreshAt
                await accept(cached, exchangeErrorMessage: exchangeErrorMessage)
                refreshMessage = "Using saved \(provider.displayName) usage. Next check available \(nextRefreshAt.formatted(date: .abbreviated, time: .shortened))."
                errorMessage = nil
                requiresLogin = false
                requiresInstallation = false
            case let .deferred(error, cached, nextRefreshAt):
                nextAutomaticRefresh = nextRefreshAt
                if let cached { await accept(cached, exchangeErrorMessage: exchangeErrorMessage) }
                applyFetchError(error, recoveryAttempt: recoveryAttempt)
            }
        } catch let error as any UsageFetchError {
            applyFetchError(error, recoveryAttempt: recoveryAttempt)
        } catch {
            errorMessage = "Couldn’t load \(provider.displayName) usage. Refresh to try again."
            refreshMessage = nil
            requiresLogin = false
            requiresInstallation = false
            scheduleRecovery(afterFailedAttempt: recoveryAttempt)
        }
        return false
    }

    var automaticResetEnabled: Bool {
        guard let key = snapshot?.subscriptionKey else { return false }
        return resetSubscription == key.rawValue
    }

    func setAutomaticResetEnabled(_ enabled: Bool) {
        guard provider == .codex else { return }
        resetSubscription = enabled ? snapshot?.subscriptionKey?.rawValue : nil
        defaults.set(resetSubscription, forKey: account.preferenceKey("automaticResetSubscription"))
    }

    private func resetCandidate(in reading: UsageSnapshot) -> ResetCredit? {
        guard lifecycle != .stopped, !Task.isCancelled, automaticResetEnabled,
              reading.subscriptionKey == snapshot?.subscriptionKey,
              let key = reading.subscriptionKey else { return nil }
        let now = Date()
        if let blockedUntil = defaults.object(forKey: "resetPendingUntil.\(key.rawValue)") as? Date,
           blockedUntil > now { return nil }
        let reserve = defaults.object(forKey: Self.safetyBufferKey) as? Double ?? 3
        return BankedResetPace.candidate(in: reading, reserve: reserve, now: now)
    }

    private func tryAutomaticReset(for reading: UsageSnapshot) async {
        guard let profile = account.codexProfile, reading == snapshot,
              let key = reading.subscriptionKey, let candidate = resetCandidate(in: reading) else { return }
        let pendingKey = "resetPendingUntil.\(key.rawValue)"
        do {
            let outcome = try await consumeReset(profile) { [weak self] fresh in
                guard let self, let credit = self.resetCandidate(in: fresh),
                      credit.id == candidate.id, let expiry = credit.expiresAt else { return nil }
                // If the reply is lost, don't try a second credit on the same
                // subscription, even after a relaunch or from the other profile.
                self.defaults.set(expiry, forKey: pendingKey)
                return credit.id
            }
            switch outcome {
            case nil: return
            case .reset:
                resetMessage = "Banked reset used automatically at \(Date().formatted(date: .abbreviated, time: .shortened))."
            case .nothingToReset:
                defaults.removeObject(forKey: pendingKey)
                resetMessage = "Codex reported nothing to reset. Your credit wasn’t used."
                return
            case .alreadyRedeemed, .noCredit:
                resetMessage = "That banked reset was no longer available."
            }
        } catch {
            resetMessage = "Couldn’t confirm the banked reset. Check usage in Codex."
        }
        // Read back the server's schedule without triggering another redemption.
        guard lifecycle != .stopped else { return }
        if case let .fetched(updated, _)? = try? await fetchUsage() {
            await accept(updated, exchangeErrorMessage: nil)
        } else {
            resetMessage = (resetMessage ?? "") + " Refresh to update the balance."
        }
    }

    private func accept(_ newSnapshot: UsageSnapshot, exchangeErrorMessage: String?) async {
        guard snapshot == nil || newSnapshot.fetchedAt >= snapshot!.fetchedAt else { return }
        if snapshot?.subscriptionKey != newSnapshot.subscriptionKey { resetMessage = nil }
        if newSnapshot != snapshot {
            let changedHistory = await selectHistory(for: newSnapshot)
            if let history {
                await record(newSnapshot, in: history)
                if !changedHistory, syncErrorMessage == nil { syncErrorMessage = exchangeErrorMessage }
            }
            snapshot = newSnapshot
            WeeklyWidgetPublisher.publish(newSnapshot, writer: .app, store: widgetStore,
                                          safetyBuffer: defaults.object(forKey: Self.safetyBufferKey) as? Double ?? 3,
                                          provider: provider)
        }
        recalculate()
        persist()
    }

    private func record(_ snapshot: UsageSnapshot, in history: HistoryStores) async {
        let window = snapshot.mainLimit.window
        let sample = UsageSample(observedAt: snapshot.fetchedAt, remainingPercent: window.remainingPercent,
                                 resetsAt: window.resetsAt, durationMinutes: window.durationMinutes)
        let recorded = await history.legacy.record(sample)
        let periods = await history.periods.record(snapshot)
        guard self.history === history else { return }
        apply(recorded, periodState: periods, configuredFolderName: configuredSyncDirectory?.lastPathComponent)
    }

    private func selectHistory(for snapshot: UsageSnapshot) async -> Bool {
        let location = account.historyLocation(at: historyDirectory, subscription: snapshot.subscriptionKey)
        guard history?.location != location else { return false }
        history = makeHistory(for: snapshot)
        samples = []
        periodSamples = [:]
        previousStatus = nil
        historyPrepared = false
        historyUsesFiles = false
        periodHistoryUsesFiles = false
        configuredSyncDirectory = nil
        historyConnectionActive = false
        syncFolderName = nil
        syncErrorMessage = nil
        self.snapshot = snapshot
        await prepareHistory()
        return true
    }

    private func makeHistory(for snapshot: UsageSnapshot?) -> HistoryStores? {
        account.historyLocation(at: historyDirectory, subscription: snapshot?.subscriptionKey).map { location in
            HistoryStores(location: location, installationID: historyInstallationID, provider: provider, now: historyNow)
        }
    }

    private func applyFetchError(_ error: any UsageFetchError, recoveryAttempt: Int) {
        errorMessage = error.localizedDescription
        refreshMessage = nil
        requiresLogin = error.requiresLogin
        requiresInstallation = error.requiresInstallation
        if error.shouldRetryAutomatically { scheduleRecovery(afterFailedAttempt: recoveryAttempt) }
    }

    private func scheduleAutomaticRefresh(at date: Date?) {
        guard lifecycle == .running, provider.refreshSchedule == .fetchDeadline else { return }
        automaticRefreshTask?.cancel()
        // Long server deadlines remain in the shared gate; wake at least daily
        // to re-read them without converting an unbounded header into Duration.
        let delay = min(max(date?.timeIntervalSinceNow ?? provider.refreshInterval, 1), 86_400)
        automaticRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, lifecycle == .running else { return }
            automaticRefreshTask = nil
            await refresh()
        }
    }

    private func scheduleRecovery(afterFailedAttempt attempt: Int) {
        // Monitors that were never started still retry; only stop() ends retries.
        guard lifecycle != .stopped, attempt < recoveryDelaysNanoseconds.count else { return }
        let delay = recoveryDelaysNanoseconds[attempt]
        let sleepBeforeRecovery = self.sleepBeforeRecovery
        recoveryTask?.cancel()
        recoveryTask = Task { [weak self] in
            do {
                try await sleepBeforeRecovery(delay)
                try Task.checkCancellation()
            } catch {
                return
            }
            guard let self else { return }
            recoveryTask = nil
            await refresh(recoveryAttempt: attempt + 1)
        }
    }

    func updateSafetyBuffer(_ value: Double) {
        if let snapshot {
            WeeklyWidgetPublisher.publish(snapshot, writer: .app, store: widgetStore, safetyBuffer: value, provider: provider)
        }
        recalculate(safetyBuffer: value)
        persist()
    }

    func updatePaceTarget(_ selectedCreditID: String) {
        defaults.set(selectedCreditID, forKey: account.preferenceKey(Self.paceTargetCreditIDKey))
        recalculate(selectedCreditID: selectedCreditID)
        persist()
    }

    func connectHistoryFolder(_ directory: URL) async {
        guard let history else { return }
        await prepareHistory()
        guard self.history === history else { return }
        await stopHistorySync()
        guard self.history === history else { return }
        let state = await history.legacy.connect(to: directory, subdirectory: history.location.syncSubdirectory)
        guard self.history === history else { return }
        apply(state)
        historyConnectionActive = state.folderName != nil
        guard historyConnectionActive else { return }
        let periods = await history.periods.connect(to: directory)
        guard self.history === history else { return }
        apply(state, periodState: periods, configuredFolderName: directory.lastPathComponent)

        do {
            let bookmark = try directory.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            defaults.set(bookmark, forKey: bookmarkKey(for: history))
            configuredSyncDirectory = directory
            syncFolderName = directory.lastPathComponent
        } catch {
            _ = await history.legacy.disconnect()
            _ = await history.periods.disconnect()
            guard self.history === history else { return }
            configuredSyncDirectory = nil
            historyConnectionActive = false
            syncFolderName = nil
            syncErrorMessage = "Couldn’t save access to the history folder. Choose it again."
        }
    }

    func stopHistorySync() async {
        guard let history else { return }
        defaults.removeObject(forKey: bookmarkKey(for: history))
        configuredSyncDirectory = nil
        historyConnectionActive = false
        let state = await history.legacy.disconnect()
        let periods = await history.periods.disconnect()
        guard self.history === history else { return }
        apply(state, periodState: periods)
    }

    private func recalculate(
        safetyBuffer: Double? = nil,
        selectedCreditID: String? = nil
    ) {
        guard let snapshot else { return }
        let storedBuffer = defaults.object(forKey: Self.safetyBufferKey) as? Double
        let buffer = safetyBuffer ?? storedBuffer ?? 3
        let result = ForecastEngine.evaluate(
            window: snapshot.mainLimit.window,
            samples: samples,
            tokenHistory: snapshot.tokenHistory,
            safetyBuffer: buffer,
            now: snapshot.fetchedAt,
            previousStatus: previousStatus,
            deadline: ForecastEngine.paceDeadline(
                window: snapshot.mainLimit.window,
                resetCredits: snapshot.resetCredits,
                now: snapshot.fetchedAt,
                selectedCreditID: selectedCreditID
                    ?? defaults.string(forKey: account.preferenceKey(Self.paceTargetCreditIDKey))
            )
        )
        forecast = result
        previousStatus = result.status
    }

    private func persist() {
        // A bounded copy of real samples is always persisted, so a cold launch
        // renders the charts at full fidelity instead of falling back to the
        // coarse daily token bootstrap while file history loads.
        let state = StoredState(
            snapshot: snapshot,
            samples: Self.samplesForPersistence(samples),
            previousStatus: previousStatus,
            periodSamples: periodSamples.mapValues(Self.samplesForPersistence)
        )
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: stateKey)
        }
    }

    private func prepareHistory() async {
        guard let history, !historyPrepared else { return }
        historyPrepared = true

        await loadHistory()

        let bookmarkKey = bookmarkKey(for: history)
        guard self.history === history, let bookmark = defaults.data(forKey: bookmarkKey) else {
            return
        }
        let directory: URL
        var isStale = false
        do {
            directory = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            defaults.removeObject(forKey: bookmarkKey)
            syncErrorMessage = "Couldn’t access the history folder. Choose it again."
            return
        }

        configuredSyncDirectory = directory
        let connectedState = await history.legacy.connect(to: directory, subdirectory: history.location.syncSubdirectory)
        guard self.history === history else { return }
        historyConnectionActive = connectedState.folderName != nil
        let periodState = historyConnectionActive ? await history.periods.connect(to: directory) : nil
        guard self.history === history else { return }
        apply(connectedState, periodState: periodState, configuredFolderName: directory.lastPathComponent)
        if isStale, historyConnectionActive {
            do {
                let refreshed = try directory.bookmarkData(
                    options: [],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                defaults.set(refreshed, forKey: bookmarkKey)
            } catch {
                syncErrorMessage = "Couldn’t renew access to the history folder. Choose it again."
            }
        }
    }

    private func loadHistory() async {
        guard let history else { return }
        let currentSamples = samples
        let currentPeriodSamples = periodSamples
        let currentSnapshot = snapshot
        let state = await history.legacy.load(legacySamples: currentSamples)
        let periodState = await history.periods.load(
            legacySamples: Self.mergedSamples(currentSamples, state.samples),
            savedSamples: currentPeriodSamples,
            snapshot: currentSnapshot
        )
        guard self.history === history else { return }
        apply(state, periodState: periodState)
        historyUsesFiles = state.errorMessage == nil
        periodHistoryUsesFiles = periodState.errorMessage == nil
        if historyUsesFiles && periodHistoryUsesFiles { persist() }
    }

    private func exchangeHistory() async -> String? {
        guard let history else { return nil }
        let state: UsageHistory.State
        let periods: UsagePeriodHistory.State
        if let configuredSyncDirectory, !historyConnectionActive {
            state = await history.legacy.connect(to: configuredSyncDirectory, subdirectory: history.location.syncSubdirectory)
            guard self.history === history else { return nil }
            historyConnectionActive = state.folderName != nil
            periods = historyConnectionActive
                ? await history.periods.connect(to: configuredSyncDirectory)
                : await history.periods.synchronize()
        } else {
            state = await history.legacy.synchronize()
            periods = await history.periods.synchronize()
        }
        guard self.history === history else { return nil }
        apply(state, periodState: periods, configuredFolderName: configuredSyncDirectory?.lastPathComponent)
        return state.errorMessage ?? periods.errorMessage
    }

    private func bookmarkKey(for history: HistoryStores) -> String {
        let key = account.preferenceKey("historySyncBookmark")
        return history.location.subscription.map { "\(key).\($0.rawValue)" } ?? key
    }

    private func apply(
        _ state: UsageHistory.State,
        periodState: UsagePeriodHistory.State? = nil,
        configuredFolderName: String? = nil
    ) {
        // Merge instead of replace: a partial or failed history read must
        // never shrink what the charts already know within this session.
        samples = Self.mergedSamples(samples, state.samples)
        for (period, incoming) in periodState?.samples ?? [:] {
            periodSamples[period] = Self.mergedSamples(
                periodSamples[period] ?? [],
                incoming.filter { period.includes(durationMinutes: $0.durationMinutes) }
            )
        }
        syncFolderName = configuredFolderName ?? state.folderName
        syncErrorMessage = state.errorMessage ?? periodState?.errorMessage
    }

    /// Union of both sample sets, deduplicated, restricted to the retention
    /// window, in the stable order the charts and forecast expect. Retention
    /// is measured from the newest sample, not the wall clock, so the result
    /// is self-consistent whatever the clock says.
    nonisolated static func mergedSamples(
        _ current: [UsageSample],
        _ incoming: [UsageSample]
    ) -> [UsageSample] {
        let union = Array(Set(current + incoming))
        guard let newest = union.map(\.observedAt).max() else { return [] }
        let cutoff = newest.addingTimeInterval(-90 * 86_400)
        return union
            .filter { $0.observedAt >= cutoff }
            .sorted(by: sampleOrder)
    }

    /// The trailing 30 days (what the charts can show), capped so the stored
    /// state stays small; the newest samples win when the cap bites.
    nonisolated static func samplesForPersistence(_ samples: [UsageSample]) -> [UsageSample] {
        guard let newest = samples.map(\.observedAt).max() else { return [] }
        let cutoff = newest.addingTimeInterval(-30 * 86_400)
        let recent = samples
            .filter { $0.observedAt >= cutoff }
            .sorted(by: sampleOrder)
        return Array(recent.suffix(4_000))
    }

    private nonisolated static func sampleOrder(_ lhs: UsageSample, _ rhs: UsageSample) -> Bool {
        if lhs.observedAt != rhs.observedAt { return lhs.observedAt < rhs.observedAt }
        if lhs.remainingPercent != rhs.remainingPercent {
            return lhs.remainingPercent > rhs.remainingPercent
        }
        return lhs.resetsAt < rhs.resetsAt
    }

    nonisolated static func historyDirectory(account: UsageAccount) -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent(
                Bundle.main.bundleIdentifier ?? LegacyBundleMigration.legacyIdentifier,
                isDirectory: true
            )
            .appendingPathComponent(account.localHistoryDirectoryName, isDirectory: true)
    }

    private final class HistoryStores {
        let location: UsageHistoryLocation
        let legacy: UsageHistory
        let periods: UsagePeriodHistory

        init(location: UsageHistoryLocation, installationID: String,
             provider: UsageProvider, now: @escaping @Sendable () -> Date) {
            self.location = location
            legacy = UsageHistory(localDirectory: location.directory, installationID: installationID, now: now)
            periods = UsagePeriodHistory(localDirectory: location.directory, installationID: installationID,
                                         provider: provider, historySubdirectory: location.syncSubdirectory, now: now)
        }
    }
}

private enum Lifecycle {
    /// Created without automatic refreshes; manual refreshes and retries still run.
    case idle
    case running
    /// Turned off: no automatic, manual, or retry refreshes.
    case stopped
}

private struct StoredState: Codable {
    let snapshot: UsageSnapshot?
    let samples: [UsageSample]
    let previousStatus: PaceStatus?
    let periodSamples: [UsagePeriod: [UsageSample]]?
}
