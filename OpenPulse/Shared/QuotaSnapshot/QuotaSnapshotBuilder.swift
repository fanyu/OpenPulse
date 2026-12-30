import Foundation

#if os(macOS)
enum QuotaSnapshotBuilder {
    struct Input: Sendable {
        var now: Date
        var toolOrderRaw: String?
        var codexAccounts: [CodexAccountSnapshot]
        var codexSortModeRaw: String?
        var codexManualOrderRaw: String?
        var claudeUsage: ClaudeUsageResponse?
        var claudeAccountInfo: ClaudeAccountInfo?
        var claudeObservedAt: Date?
        var antigravityAccounts: [AGAccountQuota]?
        var antigravityHiddenEmailsRaw: String?
        var antigravitySortModeRaw: String?
        var antigravityManualOrderRaw: String?
        var copilotSnapshots: [String: CopilotSnapshot]?
        var copilotResetAt: Date?
        var copilotPlan: String?
        var workbuddyQuota: WorkBuddyQuotaSnapshot?
        var fallbackQuotas: [ToolQuota]

        init(
            now: Date = Date(),
            toolOrderRaw: String? = nil,
            codexAccounts: [CodexAccountSnapshot] = [],
            codexSortModeRaw: String? = nil,
            codexManualOrderRaw: String? = nil,
            claudeUsage: ClaudeUsageResponse? = nil,
            claudeAccountInfo: ClaudeAccountInfo? = nil,
            claudeObservedAt: Date? = nil,
            antigravityAccounts: [AGAccountQuota]? = nil,
            antigravityHiddenEmailsRaw: String? = nil,
            antigravitySortModeRaw: String? = nil,
            antigravityManualOrderRaw: String? = nil,
            copilotSnapshots: [String: CopilotSnapshot]? = nil,
            copilotResetAt: Date? = nil,
            copilotPlan: String? = nil,
            workbuddyQuota: WorkBuddyQuotaSnapshot? = nil,
            fallbackQuotas: [ToolQuota] = []
        ) {
            self.now = now
            self.toolOrderRaw = toolOrderRaw
            self.codexAccounts = codexAccounts
            self.codexSortModeRaw = codexSortModeRaw
            self.codexManualOrderRaw = codexManualOrderRaw
            self.claudeUsage = claudeUsage
            self.claudeAccountInfo = claudeAccountInfo
            self.claudeObservedAt = claudeObservedAt
            self.antigravityAccounts = antigravityAccounts
            self.antigravityHiddenEmailsRaw = antigravityHiddenEmailsRaw
            self.antigravitySortModeRaw = antigravitySortModeRaw
            self.antigravityManualOrderRaw = antigravityManualOrderRaw
            self.copilotSnapshots = copilotSnapshots
            self.copilotResetAt = copilotResetAt
            self.copilotPlan = copilotPlan
            self.workbuddyQuota = workbuddyQuota
            self.fallbackQuotas = fallbackQuotas
        }
    }

    static func build(from input: Input) -> QuotaSnapshot? {
        let orderedTools = Tool.orderedTools(from: input.toolOrderRaw)
        var cards: [ToolQuotaCardSnapshot] = []

        for tool in orderedTools {
            let card: ToolQuotaCardSnapshot?
            switch tool {
            case .codex:
                card = buildCodexCard(from: input)
            case .claudeCode:
                card = buildClaudeCard(from: input)
            case .antigravity:
                card = buildAntigravityCard(from: input)
            case .copilot:
                card = buildCopilotCard(from: input)
            case .workbuddy:
                card = buildWorkBuddyCard(from: input)
            }
            if let card, card.hasData {
                cards.append(card)
            }
        }

        guard !cards.isEmpty else { return nil }

        return QuotaSnapshot(
            snapshotID: QuotaSnapshot.canonicalSnapshotID,
            sourceDeviceID: sourceDeviceID(),
            schemaVersion: QuotaSnapshot.currentSchemaVersion,
            updatedAt: input.now,
            toolOrder: orderedTools,
            tools: cards
        )
    }

    // MARK: - Codex

    private static func buildCodexCard(from input: Input) -> ToolQuotaCardSnapshot? {
        let now = input.now
        let sortMode = MenuBarAccountSortMode(rawValueOrDefault: input.codexSortModeRaw ?? "")
        let sortedAccounts = MenuBarAccountOrdering.sortCodexAccounts(
            input.codexAccounts,
            mode: sortMode,
            manualOrderRaw: input.codexManualOrderRaw ?? "",
            now: now
        )

        if !sortedAccounts.isEmpty {
            let accountSnapshots = sortedAccounts.map { makeCodexAccountSnapshot($0, now: now) }
            let primaryAccount = sortedAccounts.first(where: \.isCurrent) ?? sortedAccounts.first
            let primaryLimits = primaryAccount?.limits
            let fiveHour = primaryLimits?.fiveHourWindow
            let weekly = primaryLimits?.oneWeekWindow

            let fiveHourFrac = validCodexFraction(fiveHour, now: now)
            let weeklyFrac = validCodexFraction(weekly, now: now)
            let fiveHourPct = fiveHourFrac.map { Int(($0 * 100).rounded()) }
            let weeklyPct = weeklyFrac.map { Int(($0 * 100).rounded()) }
            let isWeeklyExhausted = weeklyPct == 0
            let isExpired = (fiveHour?.resetDate.map { $0 <= now } ?? false)
                || (weekly?.resetDate.map { $0 <= now } ?? false)

            let observedAt = primaryLimits?.observedAt ?? primaryAccount?.updatedAt ?? now
            let isStale = isExpired || now.timeIntervalSince(observedAt) > 1_200

            let effectivePrimaryFrac = isWeeklyExhausted ? 0.0 : (fiveHourFrac ?? weeklyFrac)
            let effectivePrimaryPct = isWeeklyExhausted ? 0 : (fiveHourPct ?? weeklyPct)
            let primaryLabel = fiveHour != nil ? "5H" : "7D"
            let primaryReset = isWeeklyExhausted ? (weekly?.resetDate ?? fiveHour?.resetDate) : (fiveHour?.resetDate ?? weekly?.resetDate)

            let status = QuotaHealthStatus.resolve(
                fraction: effectivePrimaryFrac,
                isExhaustedOverride: isWeeklyExhausted,
                isStale: isStale
            )

            let primaryRows = primaryAccount.map { makeCodexRows(for: $0.limits, now: now) } ?? []
            let badge: String? = sortedAccounts.count > 1
                ? "\(sortedAccounts.count) 账号"
                : primaryAccount?.displaySubscriptionName

            return ToolQuotaCardSnapshot(
                tool: .codex,
                updatedAt: observedAt,
                planBadge: badge,
                primaryPercent: effectivePrimaryPct,
                primaryFraction: effectivePrimaryFrac,
                primaryWindowLabel: primaryLabel,
                primaryResetAt: primaryReset,
                secondaryPercent: fiveHour != nil ? weeklyPct : nil,
                secondaryFraction: fiveHour != nil ? weeklyFrac : nil,
                secondaryWindowLabel: (fiveHour != nil && weekly != nil) ? "7D" : nil,
                secondaryResetAt: (fiveHour != nil && weekly != nil) ? weekly?.resetDate : nil,
                status: status,
                aggregateRows: primaryRows,
                accounts: accountSnapshots,
                footnote: accountSnapshots.first(where: \.isCurrent)?.resetCreditsSummary
            )
        }

        if let fallback = bestFallbackQuota(for: .codex, in: input.fallbackQuotas) {
            return makeFallbackCard(tool: .codex, quota: fallback, windowLabel: "5H", title: "5小时余量", now: now)
        }

        return nil
    }

    private static func makeCodexAccountSnapshot(_ account: CodexAccountSnapshot, now: Date) -> QuotaAccountSnapshot {
        let rows = makeCodexRows(for: account.limits, now: now)
        let creditsSummary: String? = {
            guard let credits = account.limits?.resetCredits, credits.hasDisplayableCredits(now: now) else {
                return nil
            }
            let count = credits.resolvedAvailableCount(now: now)
            let expiries = credits.expiryDates(now: now).map { QuotaSnapshotFormatters.shortResetString($0, now: now) }
            if expiries.isEmpty {
                return "可用重置券 \(count)"
            }
            return "可用重置券 \(count) · 过期 \(expiries.joined(separator: ", "))"
        }()

        return QuotaAccountSnapshot(
            id: account.id,
            title: account.titleText,
            subtitle: account.subtitleText,
            planBadge: account.displaySubscriptionName,
            isPaid: account.displaySubscriptionName?.lowercased() != "free",
            isCurrent: account.isCurrent,
            rows: rows,
            statusNote: rows.isEmpty ? account.usageError : nil,
            resetCreditsSummary: creditsSummary
        )
    }

    private static func makeCodexRows(for limits: CodexRateLimits?, now: Date) -> [QuotaMetricRowSnapshot] {
        let rows = codexMenuBarQuotaRows(for: limits)
        return rows.map { row in
            let weeklyFrac = validCodexFraction(row.oneWeekWindow, now: now)
            let isWeeklyExhausted = weeklyFrac.map { $0 <= 0.001 } ?? false
            var windows: [QuotaWindowSnapshot] = []

            if let w5 = row.fiveHourWindow {
                let frac = validCodexFraction(w5, now: now)
                windows.append(QuotaWindowSnapshot(
                    id: "5h",
                    shortLabel: "5H",
                    title: "5小时余量",
                    remainingPercent: frac.map { Int(($0 * 100).rounded()) },
                    fraction: frac,
                    resetAt: w5.resetDate,
                    isBlockedByWeekly: isWeeklyExhausted
                ))
            }
            if let w7 = row.oneWeekWindow {
                windows.append(QuotaWindowSnapshot(
                    id: "7d",
                    shortLabel: "7D",
                    title: "本周余量",
                    remainingPercent: weeklyFrac.map { Int(($0 * 100).rounded()) },
                    fraction: weeklyFrac,
                    resetAt: w7.resetDate
                ))
            }

            return QuotaMetricRowSnapshot(
                id: row.id,
                title: row.title,
                shortTitle: row.id == "codex" ? "通用" : row.title,
                windows: windows
            )
        }
    }

    private static func validCodexFraction(_ window: CodexWindow?, now: Date) -> Double? {
        guard let window, let used = window.usedPercent, used.isFinite else { return nil }
        if let resetDate = window.resetDate, resetDate <= now { return nil }
        let clamped = min(100, max(0, used))
        return (100 - clamped) / 100.0
    }

    // MARK: - Claude Code

    private static func buildClaudeCard(from input: Input) -> ToolQuotaCardSnapshot? {
        let now = input.now

        if let usage = input.claudeUsage, (usage.fiveHour != nil || usage.sevenDay != nil) {
            let fiveHourFrac = claudeRemainingFraction(usage.fiveHour, now: now)
            let weeklyFrac = claudeRemainingFraction(usage.sevenDay, now: now)
            let fiveHourPct = fiveHourFrac.map { Int(($0 * 100).rounded()) }
            let weeklyPct = weeklyFrac.map { Int(($0 * 100).rounded()) }
            let isWeeklyExhausted = weeklyPct == 0

            let observedAt = input.claudeObservedAt ?? .distantPast
            let isExpired = (usage.fiveHour?.resetDate.map { $0 <= now } ?? false)
                || (usage.sevenDay?.resetDate.map { $0 <= now } ?? false)
            let isStale = isExpired || now.timeIntervalSince(observedAt) > 1_200

            var windows: [QuotaWindowSnapshot] = []
            if let fiveHour = usage.fiveHour {
                windows.append(QuotaWindowSnapshot(
                    id: "5h",
                    shortLabel: "5H",
                    title: "5小时余量",
                    remainingPercent: fiveHourPct,
                    fraction: fiveHourFrac,
                    resetAt: fiveHour.resetDate,
                    isBlockedByWeekly: isWeeklyExhausted
                ))
            }
            if let sevenDay = usage.sevenDay {
                windows.append(QuotaWindowSnapshot(
                    id: "7d",
                    shortLabel: "7D",
                    title: "本周余量",
                    remainingPercent: weeklyPct,
                    fraction: weeklyFrac,
                    resetAt: sevenDay.resetDate
                ))
            }

            let resetsSummary: String? = {
                guard let limitResets = usage.cedarEmber, limitResets.hasDisplayableResets(now: now) else {
                    return nil
                }
                let parts = limitResets.groupedResets(now: now).map { bucket -> String in
                    let expiry = bucket.expiryDates.map { QuotaSnapshotFormatters.shortResetString($0, now: now) }.joined(separator: ", ")
                    if expiry.isEmpty {
                        return "\(bucket.kind.displayTitle) \(bucket.count)"
                    }
                    return "\(bucket.kind.displayTitle) \(bucket.count) · 过期 \(expiry)"
                }
                return parts.isEmpty ? nil : parts.joined(separator: " / ")
            }()

            let row = QuotaMetricRowSnapshot(
                id: "claude",
                title: "Claude 订阅",
                shortTitle: "订阅",
                windows: windows
            )
            let planBadge = input.claudeAccountInfo?.displaySubscriptionName
            let account = QuotaAccountSnapshot(
                id: "claude-primary",
                title: "Claude Code",
                planBadge: planBadge,
                isPaid: planBadge != nil && planBadge?.lowercased() != "free",
                isCurrent: true,
                rows: [row],
                resetCreditsSummary: resetsSummary
            )

            let effectivePrimaryFrac = isWeeklyExhausted ? 0.0 : (fiveHourFrac ?? weeklyFrac)
            let effectivePrimaryPct = isWeeklyExhausted ? 0 : (fiveHourPct ?? weeklyPct)
            let primaryLabel = usage.fiveHour != nil ? "5H" : "7D"
            let primaryReset = isWeeklyExhausted
                ? (usage.sevenDay?.resetDate ?? usage.fiveHour?.resetDate)
                : (usage.fiveHour?.resetDate ?? usage.sevenDay?.resetDate)

            let status = QuotaHealthStatus.resolve(
                fraction: effectivePrimaryFrac,
                isExhaustedOverride: isWeeklyExhausted,
                isStale: isStale
            )

            return ToolQuotaCardSnapshot(
                tool: .claudeCode,
                updatedAt: observedAt == .distantPast ? now : observedAt,
                planBadge: planBadge,
                primaryPercent: effectivePrimaryPct,
                primaryFraction: effectivePrimaryFrac,
                primaryWindowLabel: primaryLabel,
                primaryResetAt: primaryReset,
                secondaryPercent: usage.fiveHour != nil ? weeklyPct : nil,
                secondaryFraction: usage.fiveHour != nil ? weeklyFrac : nil,
                secondaryWindowLabel: (usage.fiveHour != nil && usage.sevenDay != nil) ? "7D" : nil,
                secondaryResetAt: (usage.fiveHour != nil && usage.sevenDay != nil) ? usage.sevenDay?.resetDate : nil,
                status: status,
                aggregateRows: [row],
                accounts: [account],
                footnote: resetsSummary
            )
        }

        if let fallback = bestFallbackQuota(for: .claudeCode, in: input.fallbackQuotas) {
            return makeFallbackCard(tool: .claudeCode, quota: fallback, windowLabel: "5H", title: "5小时余量", now: now)
        }

        return nil
    }

    private static func claudeRemainingFraction(_ window: UsageWindow?, now: Date) -> Double? {
        guard let window, let utilization = window.utilization, utilization.isFinite else { return nil }
        if let resetDate = window.resetDate, resetDate <= now { return nil }
        return min(1.0, max(0.0, (100.0 - utilization) / 100.0))
    }

    // MARK: - Antigravity

    private static func buildAntigravityCard(from input: Input) -> ToolQuotaCardSnapshot? {
        let now = input.now

        if let allAccounts = input.antigravityAccounts {
            let visible = menuBarVisibleAntigravityAccounts(
                allAccounts,
                hiddenAccountEmailsRaw: input.antigravityHiddenEmailsRaw ?? ""
            )
            let sortMode = MenuBarAccountSortMode(rawValueOrDefault: input.antigravitySortModeRaw ?? "")
            let sortedVisible = MenuBarAccountOrdering.sortAntigravityAccounts(
                visible,
                mode: sortMode,
                manualOrderRaw: input.antigravityManualOrderRaw ?? ""
            )

            if !sortedVisible.isEmpty {
                let aggregate = AntigravityProAggregator.aggregate(accounts: sortedVisible)
                let aggregateRows = aggregate.groups.map { makeAGRow(from: $0, now: now) }
                let accountSnapshots = sortedVisible.map { makeAGAccountSnapshot($0, now: now) }

                let primaryGroup = aggregate.groups.first(where: { $0.id.caseInsensitiveCompare("gemini") == .orderedSame })
                    ?? aggregate.groups.first
                let primaryFiveHour = primaryGroup?.fiveHour?.remainingFraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
                let primaryWeekly = primaryGroup?.weekly?.remainingFraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
                let isWeeklyExhausted = primaryWeekly.map { $0 <= 0.001 } ?? false

                let effectivePrimaryFrac = isWeeklyExhausted ? 0.0 : (primaryFiveHour ?? primaryWeekly)
                let effectivePrimaryPct = effectivePrimaryFrac.map { Int(($0 * 100).rounded()) }
                let secondaryPct = primaryFiveHour != nil ? primaryWeekly.map { Int(($0 * 100).rounded()) } : nil

                let primaryReset = isWeeklyExhausted
                    ? primaryGroup?.weekly?.validatedResetDate
                    : (primaryGroup?.fiveHour?.validatedResetDate ?? primaryGroup?.weekly?.validatedResetDate)
                let secondaryReset = primaryFiveHour != nil ? primaryGroup?.weekly?.validatedResetDate : nil

                let usesPro = sortedVisible.contains(where: \.isPaid)
                let tierLabel = usesPro ? "Pro" : "Free"
                let badge = sortedVisible.count > 1 ? "\(tierLabel) · \(sortedVisible.count)" : tierLabel

                let status = QuotaHealthStatus.resolve(
                    fraction: effectivePrimaryFrac,
                    isExhaustedOverride: isWeeklyExhausted,
                    isStale: false
                )

                return ToolQuotaCardSnapshot(
                    tool: .antigravity,
                    updatedAt: now,
                    planBadge: badge,
                    primaryPercent: effectivePrimaryPct,
                    primaryFraction: effectivePrimaryFrac,
                    primaryWindowLabel: primaryFiveHour != nil ? "5H" : "7D",
                    primaryResetAt: primaryReset,
                    secondaryPercent: secondaryPct,
                    secondaryFraction: primaryFiveHour != nil ? primaryWeekly : nil,
                    secondaryWindowLabel: (primaryFiveHour != nil && primaryWeekly != nil) ? "7D" : nil,
                    secondaryResetAt: secondaryReset,
                    status: status,
                    aggregateRows: aggregateRows,
                    accounts: accountSnapshots
                )
            }
        }

        if let fallback = bestFallbackQuota(for: .antigravity, in: input.fallbackQuotas) {
            return makeFallbackCard(tool: .antigravity, quota: fallback, windowLabel: "5H", title: "总余量", now: now)
        }

        return nil
    }

    private static func makeAGAccountSnapshot(_ account: AGAccountQuota, now: Date) -> QuotaAccountSnapshot {
        QuotaAccountSnapshot(
            id: account.email,
            title: account.email,
            planBadge: account.isPaid ? (account.badgeLabel.contains("Ultra") ? "Ultra" : "Pro") : "Free",
            isPaid: account.isPaid,
            isCurrent: false,
            rows: account.groups.map { makeAGRow(from: $0, now: now) }
        )
    }

    private static func makeAGRow(from group: AGQuotaGroup, now: Date) -> QuotaMetricRowSnapshot {
        let fiveHourFrac = agValidFraction(group.fiveHour, now: now)
        let weeklyFrac = agValidFraction(group.weekly, now: now)
        let isWeeklyExhausted = weeklyFrac.map { $0 <= 0.001 } ?? false

        var windows: [QuotaWindowSnapshot] = []
        if let fh = group.fiveHour {
            windows.append(QuotaWindowSnapshot(
                id: "5h",
                shortLabel: "5H",
                title: "5小时余量",
                remainingPercent: fiveHourFrac.map { Int(($0 * 100).rounded()) },
                fraction: fiveHourFrac,
                resetAt: fh.resetTime.flatMap { $0 > now ? $0 : nil },
                isBlockedByWeekly: isWeeklyExhausted
            ))
        }
        if let wk = group.weekly {
            windows.append(QuotaWindowSnapshot(
                id: "7d",
                shortLabel: "7D",
                title: "本周余量",
                remainingPercent: weeklyFrac.map { Int(($0 * 100).rounded()) },
                fraction: weeklyFrac,
                resetAt: wk.resetTime.flatMap { $0 > now ? $0 : nil }
            ))
        }

        return QuotaMetricRowSnapshot(
            id: group.id,
            title: group.displayName,
            shortTitle: QuotaSnapshotFormatters.shortAGGroupTitle(group.displayName),
            windows: windows
        )
    }

    private static func agValidFraction(_ window: AGWindow?, now: Date) -> Double? {
        guard let frac = window?.remainingFraction, frac.isFinite else { return nil }
        return min(1.0, max(0.0, frac))
    }

    // MARK: - GitHub Copilot

    private static func buildCopilotCard(from input: Input) -> ToolQuotaCardSnapshot? {
        let now = input.now

        if let snapshots = input.copilotSnapshots, !snapshots.isEmpty {
            let focused = snapshots.filter { $0.key != "chat" && $0.key != "completions" }
            let source = focused.isEmpty ? snapshots : focused
            let ordered = source.sorted { a, b in
                if a.key == "premium_interactions" { return true }
                if b.key == "premium_interactions" { return false }
                return a.key < b.key
            }

            let resetAt = input.copilotResetAt
            let isExpired = resetAt.map { $0 <= now } ?? false
            let planBadge = normalizedCopilotPlanDisplayName(input.copilotPlan)

            let rows: [QuotaMetricRowSnapshot] = ordered.map { key, snap in
                let isUnlimited = snap.unlimited ?? false
                let fraction: Double? = {
                    if isUnlimited { return 1.0 }
                    if isExpired { return nil }
                    if let pct = snap.percentRemaining, pct.isFinite {
                        return min(1.0, max(0.0, pct / 100.0))
                    }
                    if let rem = snap.remaining, let total = snap.entitlement, total > 0 {
                        return min(1.0, max(0.0, Double(rem) / Double(total)))
                    }
                    return nil
                }()
                let countsText: String? = {
                    if let rem = snap.remaining, let total = snap.entitlement {
                        return "\(max(0, rem))/\(total)"
                    }
                    return nil
                }()
                let window = QuotaWindowSnapshot(
                    id: key,
                    shortLabel: isUnlimited ? "∞" : "月度",
                    title: snap.displayName,
                    remainingPercent: fraction.map { Int(($0 * 100).rounded()) },
                    fraction: fraction,
                    resetAt: isUnlimited ? nil : resetAt,
                    detailText: countsText,
                    isUnlimited: isUnlimited
                )
                return QuotaMetricRowSnapshot(
                    id: key,
                    title: snap.displayName,
                    shortTitle: key == "premium_interactions" ? "Premium" : snap.displayName,
                    windows: [window]
                )
            }

            let primaryRow = rows.first
            let primaryWindow = primaryRow?.windows.first
            let allUnlimited = ordered.allSatisfy { $0.value.unlimited == true }
            let headlinePercent = CopilotSnapshot.menuBarRemainingPercent(
                from: snapshots,
                resetAt: resetAt,
                now: now
            )
            let headlineFraction: Double? = allUnlimited
                ? 1.0
                : (primaryWindow?.fraction ?? headlinePercent.map { Double($0) / 100.0 })

            let status = QuotaHealthStatus.resolve(
                fraction: headlineFraction,
                isUnlimited: allUnlimited,
                isStale: !allUnlimited && isExpired
            )

            let account = QuotaAccountSnapshot(
                id: "copilot",
                title: "GitHub Copilot",
                planBadge: planBadge,
                isPaid: true,
                isCurrent: true,
                rows: rows
            )

            return ToolQuotaCardSnapshot(
                tool: .copilot,
                updatedAt: now,
                planBadge: planBadge,
                primaryPercent: allUnlimited ? 100 : (headlinePercent ?? primaryWindow?.remainingPercent),
                primaryFraction: headlineFraction,
                primaryWindowLabel: allUnlimited ? "∞" : (primaryRow?.shortTitle ?? "月度"),
                primaryResetAt: allUnlimited ? nil : resetAt,
                isUnlimited: allUnlimited,
                status: status,
                aggregateRows: rows,
                accounts: [account],
                footnote: primaryWindow?.detailText
            )
        }

        if let fallback = bestFallbackQuota(for: .copilot, in: input.fallbackQuotas) {
            return makeFallbackCard(tool: .copilot, quota: fallback, windowLabel: "月度", title: "Copilot 余量", now: now)
        }

        return nil
    }

    // MARK: - WorkBuddy

    private static func buildWorkBuddyCard(from input: Input) -> ToolQuotaCardSnapshot? {
        let now = input.now

        if let wb = input.workbuddyQuota {
            let isExpired = wb.resetAt.map { $0 <= now } ?? false
            let summaryText = "\(WorkBuddyQuotaSnapshot.formatCredits(wb.generalRemainingCredits))/\(WorkBuddyQuotaSnapshot.formatCredits(wb.generalTotalCredits))"
            let mainWindow = QuotaWindowSnapshot(
                id: "credits",
                shortLabel: "积分",
                title: String(localized: "通用积分"),
                remainingPercent: wb.remainingPercent,
                fraction: wb.remainingFraction,
                resetAt: wb.resetAt,
                detailText: summaryText
            )
            var rows: [QuotaMetricRowSnapshot] = [
                QuotaMetricRowSnapshot(
                    id: "general",
                    title: String(localized: "通用积分"),
                    shortTitle: String(localized: "积分"),
                    windows: [mainWindow]
                )
            ]
            for group in wb.visibleGroups {
                let detail = "\(WorkBuddyQuotaSnapshot.formatCredits(group.remaining))/\(WorkBuddyQuotaSnapshot.formatCredits(group.total))"
                let window = QuotaWindowSnapshot(
                    id: group.kind,
                    shortLabel: group.displayName,
                    title: group.displayName,
                    remainingPercent: group.remainingPercent,
                    fraction: group.remainingFraction,
                    resetAt: group.isExclusive ? nil : wb.resetAt,
                    detailText: detail
                )
                rows.append(
                    QuotaMetricRowSnapshot(
                        id: group.kind,
                        title: group.displayName,
                        shortTitle: group.displayName,
                        windows: [window]
                    )
                )
            }

            let status = QuotaHealthStatus.resolve(
                fraction: wb.remainingFraction,
                isStale: isExpired
            )
            let account = QuotaAccountSnapshot(
                id: "workbuddy",
                title: wb.accountLabel ?? "WorkBuddy",
                planBadge: wb.planDisplayName,
                isPaid: wb.isPaidUser,
                isCurrent: true,
                rows: rows
            )

            return ToolQuotaCardSnapshot(
                tool: .workbuddy,
                updatedAt: wb.fetchedAt,
                planBadge: wb.planDisplayName,
                primaryPercent: wb.remainingPercent,
                primaryFraction: wb.remainingFraction,
                primaryWindowLabel: String(localized: "积分"),
                primaryResetAt: wb.resetAt,
                status: status,
                aggregateRows: rows,
                accounts: [account],
                footnote: summaryText
            )
        }

        if let fallback = bestFallbackQuota(for: .workbuddy, in: input.fallbackQuotas) {
            return makeFallbackCard(tool: .workbuddy, quota: fallback, windowLabel: String(localized: "积分"), title: String(localized: "WorkBuddy 积分"), now: now)
        }

        return nil
    }

    // MARK: - Fallback Helpers

    private static func bestFallbackQuota(for tool: Tool, in quotas: [ToolQuota]) -> ToolQuota? {
        let matching = quotas.filter { quota in
            guard quota.tool == tool,
                  let remaining = quota.remaining,
                  let total = quota.total,
                  total > 0,
                  remaining >= 0 else {
                return false
            }
            return true
        }
        if tool == .codex {
            if let generic = newestQuota(from: matching.filter { $0.accountKey == nil }) {
                return generic
            }
        }
        return newestQuota(from: matching)
    }

    private static func newestQuota(from quotas: [ToolQuota]) -> ToolQuota? {
        quotas.max { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return (lhs.resetAt ?? .distantPast) < (rhs.resetAt ?? .distantPast)
        }
    }

    private static func makeFallbackCard(
        tool: Tool,
        quota: ToolQuota,
        windowLabel: String,
        title: String,
        now: Date
    ) -> ToolQuotaCardSnapshot {
        let isExpired = quota.resetAt.map { $0 <= now } ?? false
        let fraction = isExpired ? nil : quota.fraction.map { min(1.0, max(0.0, $0)) }
        let percent = fraction.map { Int(($0 * 100).rounded()) }
        let maxAge: TimeInterval = tool == .copilot ? 7_200 : 1_200
        let isStale = isExpired || now.timeIntervalSince(quota.updatedAt) > maxAge
        let status = QuotaHealthStatus.resolve(fraction: fraction, isStale: isStale)
        let detailText: String? = (tool == .copilot && quota.remaining != nil && quota.total != nil)
            ? "\(max(0, quota.remaining!))/\(quota.total!)"
            : nil

        let window = QuotaWindowSnapshot(
            id: windowLabel.lowercased(),
            shortLabel: windowLabel,
            title: title,
            remainingPercent: percent,
            fraction: fraction,
            resetAt: quota.resetAt,
            detailText: detailText
        )
        let row = QuotaMetricRowSnapshot(
            id: tool.rawValue,
            title: title,
            shortTitle: windowLabel,
            windows: [window]
        )
        let account = QuotaAccountSnapshot(
            id: quota.id,
            title: quota.accountLabel ?? tool.displayName,
            isCurrent: true,
            rows: [row]
        )

        return ToolQuotaCardSnapshot(
            tool: tool,
            updatedAt: quota.updatedAt,
            primaryPercent: percent,
            primaryFraction: fraction,
            primaryWindowLabel: windowLabel,
            primaryResetAt: quota.resetAt,
            status: status,
            aggregateRows: [row],
            accounts: [account],
            footnote: detailText
        )
    }

    private static func sourceDeviceID() -> String {
        Host.current().localizedName ?? "Mac"
    }
}
#endif
