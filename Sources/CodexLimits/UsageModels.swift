import Foundation

struct UsageWindow: Codable, Equatable, Sendable {
    static let resetTimestampTolerance: TimeInterval = 60

    let remainingPercent: Double
    let resetsAt: Date
    let durationMinutes: Int

    var startsAt: Date {
        resetsAt.addingTimeInterval(-Double(durationMinutes) * 60)
    }

    static func hasSameReset(_ lhs: Date, _ rhs: Date) -> Bool {
        abs(lhs.timeIntervalSince(rhs)) <= resetTimestampTolerance
    }
}

struct TokenDay: Codable, Equatable, Sendable {
    let date: Date
    let tokens: Int64
}

struct LimitReading: Codable, Equatable, Identifiable, Sendable {
    let limitId: String
    let name: String
    let window: UsageWindow

    var id: String { "\(limitId)-\(window.durationMinutes)" }
}

struct ResetCredit: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String?
    let expiresAt: Date?
    var resetType: String? = nil
}

struct UsageSnapshot: Codable, Equatable, Sendable {
    let mainLimit: LimitReading
    let otherLimits: [LimitReading]
    let tokenHistory: [TokenDay]
    let resetCredits: [ResetCredit]
    let fetchedAt: Date
    /// The signed-in account's email or username, when the provider reports one.
    let accountName: String?
    let subscriptionKey: UsageSubscriptionKey?
    let historyRequiresCLIUpdate: Bool

    init(
        mainLimit: LimitReading,
        otherLimits: [LimitReading],
        tokenHistory: [TokenDay],
        resetCredits: [ResetCredit],
        fetchedAt: Date,
        accountName: String? = nil,
        subscriptionKey: UsageSubscriptionKey? = nil,
        historyRequiresCLIUpdate: Bool = false
    ) {
        self.mainLimit = mainLimit
        self.otherLimits = otherLimits
        self.tokenHistory = tokenHistory
        self.resetCredits = resetCredits
        self.fetchedAt = fetchedAt
        self.accountName = accountName
        self.subscriptionKey = subscriptionKey
        self.historyRequiresCLIUpdate = historyRequiresCLIUpdate
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mainLimit = try container.decode(LimitReading.self, forKey: .mainLimit)
        otherLimits = try container.decode([LimitReading].self, forKey: .otherLimits)
        tokenHistory = try container.decode([TokenDay].self, forKey: .tokenHistory)
        resetCredits = try container.decodeIfPresent([ResetCredit].self, forKey: .resetCredits) ?? []
        fetchedAt = try container.decode(Date.self, forKey: .fetchedAt)
        accountName = try container.decodeIfPresent(String.self, forKey: .accountName)
        subscriptionKey = try container.decodeIfPresent(UsageSubscriptionKey.self, forKey: .subscriptionKey)
        historyRequiresCLIUpdate = try container.decodeIfPresent(Bool.self, forKey: .historyRequiresCLIUpdate) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case mainLimit
        case otherLimits
        case tokenHistory
        case resetCredits
        case fetchedAt
        case accountName = "accountEmail"
        case subscriptionKey
        case historyRequiresCLIUpdate
    }
}

enum PaceStatus: String, Codable, Equatable, Sendable {
    case slowDown
    case onTrack
    case roomToUseMore
}

struct Forecast: Equatable, Sendable {
    let status: PaceStatus
    let expectedRemainingAtReset: Double
    let safetyRemainingAtReset: Double
    let historicalRemainingAtReset: Double
    let recommendedPercentPerDay: Double
    let currentPercentPerDay: Double
    let historicalPercentPerDay: Double
    let safetyPercentPerDay: Double
}
