//
//  BankedResetCoordinator.swift
//  CodexLimits
//
//  Created by Erfan on 12/12/26.
//

import Darwin
import Foundation

/// Shared by the menu app and its independently launched collector.
@MainActor
struct BankedResetCoordinator {
    nonisolated static var sharedDirectory: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.github.nserfan.CodexLimits")
            .appendingPathComponent("BankedResets", isDirectory: true)
    }

    let account: UsageAccount
    let defaults: UserDefaults
    let directory: URL
    let consumeReset: CodexClient.ConsumeReset

    var preferenceKey: String { account.preferenceKey("automaticResetSubscription") }

    func lastMessage(for subscription: UsageSubscriptionKey?) -> String? {
        guard account.provider == .codex, let subscription else { return nil }
        return try? receipt(for: subscription)?.message
    }

    struct Result {
        let message: String
        let updated: UsageSnapshot?
    }

    func check(
        _ reading: UsageSnapshot,
        isActive: @escaping @MainActor @Sendable () -> Bool,
        fetchUsage: @Sendable () async throws -> UsageFetchResult
    ) async -> Result? {
        guard let profile = account.codexProfile, let key = reading.subscriptionKey,
              isActive(), let candidate = candidate(in: reading, for: key) else { return nil }

        // Both profiles can point to the same subscription. Never queue a second
        // attempt behind an in-flight one; let the next scheduled check reassess.
        let lock = directory.appendingPathComponent(key.rawValue + ".lock")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        let descriptor = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return nil }

        do {
            if let previous = try receipt(for: key), previous.blocksAnotherAttempt { return nil }
        } catch {
            // An unreadable reservation could represent an interrupted redemption.
            return nil
        }

        let url = receiptURL(for: key)
        var reservation: Receipt?
        let outcome: CodexClient.ResetOutcome?
        do {
            outcome = try await consumeReset(profile) { fresh in
                guard isActive(), let credit = self.candidate(in: fresh, for: key),
                      credit.id == candidate.id, let expiry = credit.expiresAt else { return nil }
                // This must be on disk before the CLI gets permission to spend.
                // A timeout or process exit leaves the reservation in place.
                let pending = Receipt(date: Date(), expiresAt: expiry, outcome: nil)
                do { try pending.save(to: url) } catch { return nil }
                reservation = pending
                return credit.id
            }
            guard outcome != nil else { return nil }
        } catch {
            outcome = nil
        }

        guard let pending = reservation else {
            return Result(message: "Couldn’t recheck usage. No banked reset was requested.", updated: nil)
        }
        let result = Receipt(date: pending.date, expiresAt: pending.expiresAt, outcome: outcome)
        try? result.save(to: url)
        guard outcome != .nothingToReset, isActive() else {
            return Result(message: result.message, updated: nil)
        }
        // Use the server's new schedule without re-entering the reset check.
        guard case let .fetched(updated, _)? = try? await fetchUsage(),
              updated.subscriptionKey == key, updated.fetchedAt >= reading.fetchedAt else {
            return Result(message: result.message + " Refresh to update the balance.", updated: nil)
        }
        return Result(message: result.message, updated: updated)
    }

    private func candidate(in reading: UsageSnapshot, for key: UsageSubscriptionKey) -> ResetCredit? {
        guard !Task.isCancelled, reading.subscriptionKey == key,
              defaults.string(forKey: preferenceKey) == key.rawValue,
              ProviderEnablement.enabledProviders(in: defaults).contains(.codex),
              account != .secondaryCodex || defaults.bool(forKey: UsageAccount.secondCodexEnabledKey)
        else { return nil }
        let now = Date()
        // Honor a reservation made by a 0.7.0 app before upgrading.
        if let until = defaults.object(forKey: "resetPendingUntil.\(key.rawValue)") as? Date,
           until > now { return nil }
        let reserve = defaults.object(forKey: UsageMonitor.safetyBufferKey) as? Double ?? 3
        return BankedResetPace.candidate(in: reading, reserve: reserve, now: now)
    }

    private func receiptURL(for key: UsageSubscriptionKey) -> URL {
        directory.appendingPathComponent(key.rawValue + ".json")
    }

    private func receipt(for key: UsageSubscriptionKey) throws -> Receipt? {
        do {
            return try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptURL(for: key)))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    private struct Receipt: Codable {
        let date: Date
        let expiresAt: Date
        let outcome: CodexClient.ResetOutcome?

        var blocksAnotherAttempt: Bool { outcome != .nothingToReset && expiresAt > Date() }

        var message: String {
            let time = date.formatted(date: .abbreviated, time: .shortened)
            switch outcome {
            case .reset: return "Banked reset used automatically at \(time)."
            case .alreadyRedeemed: return "\(time): That banked reset had already been used."
            case .nothingToReset: return "\(time): Codex reported nothing to reset. Your credit wasn’t used."
            case .noCredit: return "\(time): That banked reset was no longer available."
            case nil: return "\(time): Couldn’t confirm the banked reset. Check usage in Codex."
            }
        }

        func save(to url: URL) throws {
            try JSONEncoder().encode(self).write(to: url, options: .atomic)
        }
    }
}
