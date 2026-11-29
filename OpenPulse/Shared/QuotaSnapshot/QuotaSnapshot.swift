import Foundation

// MARK: - Health Status

enum QuotaHealthStatus: String, Codable, Equatable, Sendable {
    case healthy
    case warning
    case critical
    case exhausted
    case stale
    case unavailable

    static func resolve(
        fraction: Double?,
        isUnlimited: Bool = false,
        isExhaustedOverride: Bool = false,
        isStale: Bool = false
    ) -> QuotaHealthStatus {
        if isStale {
            return .stale
        }
        if isUnlimited {
            return .healthy
        }
        if isExhaustedOverride {
            return .exhausted
        }
        guard let fraction, fraction.isFinite else {
            return .unavailable
        }
        if fraction <= 0.001 {
            return .exhausted
        }
        if fraction < 0.15 {
            return .critical
        }
        if fraction < 0.40 {
            return .warning
        }
        return .healthy
    }
}

// MARK: - Window Snapshot

struct QuotaWindowSnapshot: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let shortLabel: String
    let title: String
    let remainingPercent: Int?
    let fraction: Double?
    let resetAt: Date?
    let detailText: String?
    let isUnlimited: Bool
    let isBlockedByWeekly: Bool

    init(
        id: String,
        shortLabel: String,
        title: String,
        remainingPercent: Int?,
        fraction: Double?,
        resetAt: Date?,
        detailText: String? = nil,
        isUnlimited: Bool = false,
        isBlockedByWeekly: Bool = false
    ) {
        self.id = id
        self.shortLabel = shortLabel
        self.title = title
        self.remainingPercent = remainingPercent
        self.fraction = fraction
        self.resetAt = resetAt
        self.detailText = detailText
        self.isUnlimited = isUnlimited
        self.isBlockedByWeekly = isBlockedByWeekly
    }

    func isExpired(at now: Date) -> Bool {
        guard !isUnlimited, let resetAt else { return false }
        return resetAt <= now
    }

    func effectiveFraction(at now: Date) -> Double? {
        if isUnlimited { return 1.0 }
        guard !isExpired(at: now) else { return nil }
        if let fraction, fraction.isFinite {
            return min(1.0, max(0.0, fraction))
        }
        if let remainingPercent {
            return min(1.0, max(0.0, Double(remainingPercent) / 100.0))
        }
        return nil
    }

    func effectivePercent(at now: Date) -> Int? {
        if isUnlimited { return 100 }
        guard !isExpired(at: now) else { return nil }
        if let remainingPercent {
            return min(100, max(0, remainingPercent))
        }
        guard let fraction = effectiveFraction(at: now) else { return nil }
        return min(100, max(0, Int((fraction * 100).rounded())))
    }

    func isEffectivelyExhausted(at now: Date) -> Bool {
        guard !isUnlimited, !isExpired(at: now) else { return false }
        if isBlockedByWeekly { return true }
        guard let fraction = effectiveFraction(at: now) else { return false }
        return fraction <= 0.001
    }

    func displayValue(at now: Date) -> String {
        if isUnlimited { return "∞" }
        guard let pct = effectivePercent(at: now) else { return "—" }
        return "\(pct)%"
    }

    func status(at now: Date) -> QuotaHealthStatus {
        QuotaHealthStatus.resolve(
            fraction: effectiveFraction(at: now),
            isUnlimited: isUnlimited,
            isExhaustedOverride: isEffectivelyExhausted(at: now),
            isStale: isExpired(at: now)
        )
    }
}

// MARK: - Metric Row Snapshot

struct QuotaMetricRowSnapshot: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let shortTitle: String
    let windows: [QuotaWindowSnapshot]

    var fiveHourWindow: QuotaWindowSnapshot? {
        windows.first(where: { $0.id == "5h" })
    }

    var weeklyWindow: QuotaWindowSnapshot? {
        windows.first(where: { $0.id == "7d" })
    }
}

// MARK: - Account Snapshot

struct QuotaAccountSnapshot: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let planBadge: String?
    let isPaid: Bool
    let isCurrent: Bool
    let rows: [QuotaMetricRowSnapshot]
    let statusNote: String?
    let resetCreditsSummary: String?

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        planBadge: String? = nil,
        isPaid: Bool = false,
        isCurrent: Bool = false,
        rows: [QuotaMetricRowSnapshot],
        statusNote: String? = nil,
        resetCreditsSummary: String? = nil
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.planBadge = planBadge
        self.isPaid = isPaid
        self.isCurrent = isCurrent
        self.rows = rows
        self.statusNote = statusNote
        self.resetCreditsSummary = resetCreditsSummary
    }
}

// MARK: - Tool Quota Card Snapshot

struct ToolQuotaCardSnapshot: Codable, Equatable, Sendable, Identifiable {
    var id: Tool { tool }

    let tool: Tool
    let updatedAt: Date
    let planBadge: String?
    let primaryPercent: Int?
    let primaryFraction: Double?
    let primaryWindowLabel: String
    let primaryResetAt: Date?
    let secondaryPercent: Int?
    let secondaryFraction: Double?
    let secondaryWindowLabel: String?
    let secondaryResetAt: Date?
    let isUnlimited: Bool
    let status: QuotaHealthStatus
    let aggregateRows: [QuotaMetricRowSnapshot]
    let accounts: [QuotaAccountSnapshot]
    let footnote: String?

    init(
        tool: Tool,
        updatedAt: Date,
        planBadge: String? = nil,
        primaryPercent: Int? = nil,
        primaryFraction: Double? = nil,
        primaryWindowLabel: String = "5H",
        primaryResetAt: Date? = nil,
        secondaryPercent: Int? = nil,
        secondaryFraction: Double? = nil,
        secondaryWindowLabel: String? = nil,
        secondaryResetAt: Date? = nil,
        isUnlimited: Bool = false,
        status: QuotaHealthStatus = .unavailable,
        aggregateRows: [QuotaMetricRowSnapshot] = [],
        accounts: [QuotaAccountSnapshot] = [],
        footnote: String? = nil
    ) {
        self.tool = tool
        self.updatedAt = updatedAt
        self.planBadge = planBadge
        self.primaryPercent = primaryPercent
        self.primaryFraction = primaryFraction
        self.primaryWindowLabel = primaryWindowLabel
        self.primaryResetAt = primaryResetAt
        self.secondaryPercent = secondaryPercent
        self.secondaryFraction = secondaryFraction
        self.secondaryWindowLabel = secondaryWindowLabel
        self.secondaryResetAt = secondaryResetAt
        self.isUnlimited = isUnlimited
        self.status = status
        self.aggregateRows = aggregateRows
        self.accounts = accounts
        self.footnote = footnote
    }

    var hasData: Bool {
        status != .unavailable
            || primaryPercent != nil
            || primaryFraction != nil
            || isUnlimited
            || !accounts.isEmpty
            || !aggregateRows.isEmpty
    }

    var isPrimaryExpiredAt: (Date) -> Bool {
        { now in
            guard !isUnlimited, let primaryResetAt else { return false }
            return primaryResetAt <= now
        }
    }

    func effectivePrimaryFraction(at now: Date) -> Double? {
        if isUnlimited { return 1.0 }
        if let primaryResetAt, primaryResetAt <= now { return nil }
        if let primaryFraction, primaryFraction.isFinite {
            return min(1.0, max(0.0, primaryFraction))
        }
        if let primaryPercent {
            return min(1.0, max(0.0, Double(primaryPercent) / 100.0))
        }
        return nil
    }

    func effectivePrimaryPercent(at now: Date) -> Int? {
        if isUnlimited { return 100 }
        if let primaryResetAt, primaryResetAt <= now { return nil }
        if let primaryPercent {
            return min(100, max(0, primaryPercent))
        }
        guard let frac = effectivePrimaryFraction(at: now) else { return nil }
        return min(100, max(0, Int((frac * 100).rounded())))
    }

    func effectiveSecondaryFraction(at now: Date) -> Double? {
        if let secondaryResetAt, secondaryResetAt <= now { return nil }
        if let secondaryFraction, secondaryFraction.isFinite {
            return min(1.0, max(0.0, secondaryFraction))
        }
        if let secondaryPercent {
            return min(1.0, max(0.0, Double(secondaryPercent) / 100.0))
        }
        return nil
    }

    func effectiveSecondaryPercent(at now: Date) -> Int? {
        if let secondaryResetAt, secondaryResetAt <= now { return nil }
        if let secondaryPercent {
            return min(100, max(0, secondaryPercent))
        }
        guard let frac = effectiveSecondaryFraction(at: now) else { return nil }
        return min(100, max(0, Int((frac * 100).rounded())))
    }

    func primaryDisplayText(at now: Date) -> String {
        if isUnlimited { return "∞" }
        guard let pct = effectivePrimaryPercent(at: now) else { return "—" }
        return "\(pct)%"
    }

    func secondaryDisplayText(at now: Date) -> String? {
        guard secondaryWindowLabel != nil else { return nil }
        guard let pct = effectiveSecondaryPercent(at: now) else { return "—" }
        return "\(pct)%"
    }

    func effectiveStatus(at now: Date, snapshotUpdatedAt: Date? = nil) -> QuotaHealthStatus {
        guard hasData else { return .unavailable }
        if status == .stale {
            return .stale
        }
        let maxAge: TimeInterval = tool == .copilot ? 7_200 : 1_200
        let referenceTime = snapshotUpdatedAt.map { max($0, updatedAt) } ?? updatedAt
        if now.timeIntervalSince(referenceTime) > maxAge {
            return .stale
        }
        if !isUnlimited, let primaryResetAt, primaryResetAt <= now {
            return .stale
        }
        if let secondaryResetAt, secondaryResetAt <= now {
            return .stale
        }
        if status == .exhausted {
            return .exhausted
        }
        if let secondaryPct = effectiveSecondaryPercent(at: now), secondaryPct == 0 {
            return .exhausted
        }
        return QuotaHealthStatus.resolve(
            fraction: effectivePrimaryFraction(at: now),
            isUnlimited: isUnlimited,
            isExhaustedOverride: false,
            isStale: false
        )
    }

    /// Returns upcoming reset timestamps so WidgetKit can schedule exact boundary refreshes.
    func futureResetDates(after now: Date) -> [Date] {
        var dates: [Date] = []
        if let primaryResetAt, primaryResetAt > now { dates.append(primaryResetAt) }
        if let secondaryResetAt, secondaryResetAt > now { dates.append(secondaryResetAt) }
        for row in aggregateRows {
            for window in row.windows {
                if let resetAt = window.resetAt, resetAt > now { dates.append(resetAt) }
            }
        }
        for account in accounts {
            for row in account.rows {
                for window in row.windows {
                    if let resetAt = window.resetAt, resetAt > now { dates.append(resetAt) }
                }
            }
        }
        return dates
    }
}

// MARK: - Root Quota Snapshot

struct QuotaSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 3
    static let canonicalSnapshotID = "quota-current"

    let snapshotID: String
    let sourceDeviceID: String
    let schemaVersion: Int
    let updatedAt: Date
    let toolOrder: [Tool]
    let tools: [ToolQuotaCardSnapshot]

    var orderedToolCards: [ToolQuotaCardSnapshot] {
        let byTool = Dictionary(uniqueKeysWithValues: tools.map { ($0.tool, $0) })
        let ordered = (toolOrder + Tool.allCases.filter { !toolOrder.contains($0) })
        return ordered.compactMap { byTool[$0] }
    }

    var availableToolCards: [ToolQuotaCardSnapshot] {
        orderedToolCards.filter(\.hasData)
    }

    func card(for tool: Tool) -> ToolQuotaCardSnapshot? {
        tools.first(where: { $0.tool == tool })
    }

    func isStale(at now: Date, threshold: TimeInterval = 1_200) -> Bool {
        now.timeIntervalSince(updatedAt) > threshold
    }

    /// Upcoming dates when widget display should re-evaluate (window resets or staleness thresholds).
    func nextTimelineBoundaryDates(after now: Date, limit: Int = 4) -> [Date] {
        let resetDates = tools.flatMap { $0.futureResetDates(after: now) }
        let sorted = Array(Set(resetDates)).sorted()
        return Array(sorted.prefix(limit))
    }
}

// MARK: - Formatting Helpers

enum QuotaSnapshotFormatters {
    static func compactClock(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    static func compactDate(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) {
            return compactClock(date)
        }
        let comps = calendar.dateComponents([.month, .day], from: date)
        return String(format: "%02d/%02d", comps.month ?? 0, comps.day ?? 0)
    }

    static func shortResetString(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) {
            return compactClock(date)
        }
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return String(
            format: "%02d/%02d %02d:%02d",
            comps.month ?? 0,
            comps.day ?? 0,
            comps.hour ?? 0,
            comps.minute ?? 0
        )
    }

    static func relativeSyncText(updatedAt: Date, now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(updatedAt)))
        if elapsed < 45 {
            return "刚刚同步"
        }
        if elapsed < 3_600 {
            return "\(elapsed / 60) 分钟前"
        }
        if elapsed < 86_400 {
            return "\(elapsed / 3_600) 小时前"
        }
        return "\(elapsed / 86_400) 天前"
    }

    static func shortAGGroupTitle(_ displayName: String) -> String {
        let lower = displayName.lowercased()
        if lower == "gemini models" { return "Gemini" }
        if lower == "claude and gpt models" { return "Claude & GPT" }
        return displayName
    }
}

// MARK: - Preview & Widget Gallery Sample Data

extension QuotaSnapshot {
    static func previewSample(now: Date = Date()) -> QuotaSnapshot {
        let in2h = now.addingTimeInterval(2 * 3_600 + 25 * 60)
        let in4h = now.addingTimeInterval(4 * 3_600 + 10 * 60)
        let in3d = now.addingTimeInterval(3 * 86_400 + 5 * 3_600)
        let in5d = now.addingTimeInterval(5 * 86_400 + 2 * 3_600)
        let in14d = now.addingTimeInterval(14 * 86_400)

        let codexCard = ToolQuotaCardSnapshot(
            tool: .codex,
            updatedAt: now.addingTimeInterval(-30),
            planBadge: "Pro",
            primaryPercent: 78,
            primaryFraction: 0.78,
            primaryWindowLabel: "5H",
            primaryResetAt: in2h,
            secondaryPercent: 64,
            secondaryFraction: 0.64,
            secondaryWindowLabel: "7D",
            secondaryResetAt: in3d,
            status: .healthy,
            aggregateRows: [
                QuotaMetricRowSnapshot(
                    id: "codex",
                    title: "通用额度",
                    shortTitle: "通用",
                    windows: [
                        QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 78, fraction: 0.78, resetAt: in2h),
                        QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 64, fraction: 0.64, resetAt: in3d),
                    ]
                )
            ],
            accounts: [
                QuotaAccountSnapshot(
                    id: "codex-work",
                    title: "work@company.com",
                    planBadge: "Pro",
                    isPaid: true,
                    isCurrent: true,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "codex",
                            title: "通用额度",
                            shortTitle: "通用",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 78, fraction: 0.78, resetAt: in2h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 64, fraction: 0.64, resetAt: in3d),
                            ]
                        )
                    ]
                ),
                QuotaAccountSnapshot(
                    id: "codex-personal",
                    title: "personal@me.com",
                    planBadge: "Plus",
                    isPaid: true,
                    isCurrent: false,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "codex",
                            title: "通用额度",
                            shortTitle: "通用",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 95, fraction: 0.95, resetAt: in4h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 88, fraction: 0.88, resetAt: in5d),
                            ]
                        )
                    ]
                ),
            ]
        )

        let claudeCard = ToolQuotaCardSnapshot(
            tool: .claudeCode,
            updatedAt: now.addingTimeInterval(-45),
            planBadge: "Max",
            primaryPercent: 52,
            primaryFraction: 0.52,
            primaryWindowLabel: "5H",
            primaryResetAt: in2h,
            secondaryPercent: 71,
            secondaryFraction: 0.71,
            secondaryWindowLabel: "7D",
            secondaryResetAt: in5d,
            status: .healthy,
            aggregateRows: [
                QuotaMetricRowSnapshot(
                    id: "claude",
                    title: "Claude 订阅",
                    shortTitle: "订阅",
                    windows: [
                        QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 52, fraction: 0.52, resetAt: in2h),
                        QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 71, fraction: 0.71, resetAt: in5d),
                    ]
                )
            ],
            accounts: [
                QuotaAccountSnapshot(
                    id: "claude-primary",
                    title: "Claude Code",
                    planBadge: "Max",
                    isPaid: true,
                    isCurrent: true,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "claude",
                            title: "Claude 订阅",
                            shortTitle: "订阅",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 52, fraction: 0.52, resetAt: in2h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 71, fraction: 0.71, resetAt: in5d),
                            ]
                        )
                    ]
                )
            ]
        )

        let agCard = ToolQuotaCardSnapshot(
            tool: .antigravity,
            updatedAt: now.addingTimeInterval(-60),
            planBadge: "Pro · 5",
            primaryPercent: 64,
            primaryFraction: 0.64,
            primaryWindowLabel: "5H",
            primaryResetAt: in2h,
            secondaryPercent: 52,
            secondaryFraction: 0.52,
            secondaryWindowLabel: "7D",
            secondaryResetAt: in3d,
            status: .healthy,
            aggregateRows: [
                QuotaMetricRowSnapshot(
                    id: "gemini",
                    title: "Gemini Models",
                    shortTitle: "Gemini",
                    windows: [
                        QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 64, fraction: 0.64, resetAt: in2h),
                        QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 52, fraction: 0.52, resetAt: in3d),
                    ]
                ),
                QuotaMetricRowSnapshot(
                    id: "3p",
                    title: "Claude and GPT Models",
                    shortTitle: "Claude & GPT",
                    windows: [
                        QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 88, fraction: 0.88, resetAt: in4h),
                        QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 74, fraction: 0.74, resetAt: in5d),
                    ]
                ),
            ],
            accounts: [
                QuotaAccountSnapshot(
                    id: "alpha@gmail.com",
                    title: "alpha@gmail.com",
                    planBadge: "Pro",
                    isPaid: true,
                    isCurrent: false,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "gemini",
                            title: "Gemini Models",
                            shortTitle: "Gemini",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 100, fraction: 1.0, resetAt: in4h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 94, fraction: 0.94, resetAt: in5d),
                            ]
                        ),
                        QuotaMetricRowSnapshot(
                            id: "3p",
                            title: "Claude and GPT Models",
                            shortTitle: "Claude & GPT",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 100, fraction: 1.0, resetAt: in4h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 100, fraction: 1.0, resetAt: in5d),
                            ]
                        ),
                    ]
                ),
                QuotaAccountSnapshot(
                    id: "beta@gmail.com",
                    title: "beta@gmail.com",
                    planBadge: "Pro",
                    isPaid: true,
                    isCurrent: false,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "gemini",
                            title: "Gemini Models",
                            shortTitle: "Gemini",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 76, fraction: 0.76, resetAt: in2h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 62, fraction: 0.62, resetAt: in3d),
                            ]
                        ),
                    ]
                ),
                QuotaAccountSnapshot(
                    id: "gamma@gmail.com",
                    title: "gamma@gmail.com",
                    planBadge: "Pro",
                    isPaid: true,
                    isCurrent: false,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "gemini",
                            title: "Gemini Models",
                            shortTitle: "Gemini",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 34, fraction: 0.34, resetAt: in4h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 45, fraction: 0.45, resetAt: in3d),
                            ]
                        ),
                    ]
                ),
                QuotaAccountSnapshot(
                    id: "delta@gmail.com",
                    title: "delta@gmail.com",
                    planBadge: "Pro",
                    isPaid: true,
                    isCurrent: false,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "gemini",
                            title: "Gemini Models",
                            shortTitle: "Gemini",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 0, fraction: 0.0, resetAt: in2h),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 68, fraction: 0.68, resetAt: in3d),
                            ]
                        ),
                    ]
                ),
                QuotaAccountSnapshot(
                    id: "epsilon@gmail.com",
                    title: "epsilon@gmail.com",
                    planBadge: "Pro",
                    isPaid: true,
                    isCurrent: false,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "gemini",
                            title: "Gemini Models",
                            shortTitle: "Gemini",
                            windows: [
                                QuotaWindowSnapshot(id: "5h", shortLabel: "5H", title: "5小时余量", remainingPercent: 100, fraction: 1.0, resetAt: in2h, isBlockedByWeekly: true),
                                QuotaWindowSnapshot(id: "7d", shortLabel: "7D", title: "本周余量", remainingPercent: 0, fraction: 0.0, resetAt: in5d),
                            ]
                        ),
                    ]
                ),
            ]
        )

        let copilotCard = ToolQuotaCardSnapshot(
            tool: .copilot,
            updatedAt: now.addingTimeInterval(-120),
            planBadge: "Individual",
            primaryPercent: 68,
            primaryFraction: 0.68,
            primaryWindowLabel: "Premium",
            primaryResetAt: in14d,
            status: .healthy,
            aggregateRows: [
                QuotaMetricRowSnapshot(
                    id: "premium_interactions",
                    title: "Premium Interactions",
                    shortTitle: "Premium",
                    windows: [
                        QuotaWindowSnapshot(
                            id: "premium_interactions",
                            shortLabel: "月度",
                            title: "Premium Interactions",
                            remainingPercent: 68,
                            fraction: 0.68,
                            resetAt: in14d,
                            detailText: "204/300"
                        )
                    ]
                )
            ],
            accounts: [
                QuotaAccountSnapshot(
                    id: "copilot",
                    title: "GitHub Copilot",
                    planBadge: "Individual",
                    isPaid: true,
                    isCurrent: true,
                    rows: [
                        QuotaMetricRowSnapshot(
                            id: "premium_interactions",
                            title: "Premium Interactions",
                            shortTitle: "Premium",
                            windows: [
                                QuotaWindowSnapshot(
                                    id: "premium_interactions",
                                    shortLabel: "月度",
                                    title: "Premium Interactions",
                                    remainingPercent: 68,
                                    fraction: 0.68,
                                    resetAt: in14d,
                                    detailText: "204/300"
                                )
                            ]
                        )
                    ]
                )
            ],
            footnote: "204/300"
        )

        return QuotaSnapshot(
            snapshotID: canonicalSnapshotID,
            sourceDeviceID: "MacBook Pro",
            schemaVersion: currentSchemaVersion,
            updatedAt: now.addingTimeInterval(-30),
            toolOrder: [.codex, .claudeCode, .antigravity, .copilot],
            tools: [codexCard, claudeCard, agCard, copilotCard]
        )
    }
}
