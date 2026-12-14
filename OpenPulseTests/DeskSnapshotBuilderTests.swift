import CloudKit
import Foundation
import Testing
@testable import OpenPulse

private actor QuotaSnapshotPublishAttemptCounter {
    private(set) var count = 0

    func increment() {
        count += 1
    }
}

struct QuotaSnapshotBuilderTests {
    @Test
    func buildIncludesAllFourToolsWithMultiAccountAndAggregateData() throws {
        let now = Date(timeIntervalSince1970: 1_000)

        let codexAccounts: [CodexAccountSnapshot] = [
            .init(
                id: "codex-secondary",
                label: "Personal",
                email: "personal@example.com",
                accountID: "codex-secondary",
                planType: "plus",
                teamName: nil,
                addedAt: .distantPast,
                updatedAt: now,
                lastFetchedAt: now,
                limits: .init(
                    primary: .init(usedPercent: 12, windowMinutes: 300, windowSeconds: nil, resetsAt: 4_000),
                    secondary: .init(usedPercent: 25, windowMinutes: 10_080, windowSeconds: nil, resetsAt: 8_000),
                    credits: nil,
                    resetCredits: nil,
                    planType: "plus",
                    observedAt: now
                ),
                usageError: nil,
                isCurrent: false
            ),
            .init(
                id: "codex-current",
                label: "Work",
                email: "work@example.com",
                accountID: "codex-current",
                planType: "pro",
                teamName: nil,
                addedAt: .distantPast,
                updatedAt: now,
                lastFetchedAt: now,
                limits: .init(
                    primary: .init(usedPercent: 32, windowMinutes: 300, windowSeconds: nil, resetsAt: 2_000),
                    secondary: .init(usedPercent: 58, windowMinutes: 10_080, windowSeconds: nil, resetsAt: 5_000),
                    credits: nil,
                    resetCredits: nil,
                    planType: "pro",
                    observedAt: now,
                    additionalLimits: [
                        .init(
                            id: "gpt_5_3_pro",
                            name: "GPT-5.3 Pro",
                            primary: .init(usedPercent: 40, windowMinutes: 300, windowSeconds: nil, resetsAt: 2_500),
                            secondary: .init(usedPercent: 20, windowMinutes: 10_080, windowSeconds: nil, resetsAt: 9_000),
                            observedAt: now
                        )
                    ]
                ),
                usageError: nil,
                isCurrent: true
            ),
        ]

        let claudeUsage = ClaudeUsageResponse(
            fiveHour: .init(utilization: 86, resetsAt: "3000"),
            sevenDay: .init(utilization: 44, resetsAt: "6000")
        )

        let agAccounts = [
            AGAccountQuota(
                email: "visible@gmail.com",
                tier: AGTier(id: "pro", name: "Google AI Pro", source: .paidTier),
                groups: [
                    AGQuotaGroup(
                        id: "gemini",
                        displayName: "Gemini Models",
                        fiveHour: AGWindow(kind: .fiveHour, remainingFraction: 0.82, resetTime: Date(timeIntervalSince1970: 3_500), description: nil),
                        weekly: AGWindow(kind: .weekly, remainingFraction: 0.65, resetTime: Date(timeIntervalSince1970: 9_500), description: nil)
                    ),
                    AGQuotaGroup(
                        id: "3p",
                        displayName: "Claude and GPT Models",
                        fiveHour: AGWindow(kind: .fiveHour, remainingFraction: 0.45, resetTime: Date(timeIntervalSince1970: 3_600), description: nil),
                        weekly: AGWindow(kind: .weekly, remainingFraction: 0.55, resetTime: Date(timeIntervalSince1970: 9_600), description: nil)
                    ),
                ]
            ),
            AGAccountQuota(
                email: "hidden@gmail.com",
                tier: AGTier(id: "free-tier", name: "Free", source: .currentTier),
                groups: []
            ),
        ]

        let copilotSnapshots: [String: CopilotSnapshot] = [
            "premium_interactions": try JSONDecoder().decode(
                CopilotSnapshot.self,
                from: Data(#"{"quota_id":"premium_interactions","remaining":210,"entitlement":300,"percent_remaining":70.0,"unlimited":false}"#.utf8)
            ),
            "chat": try JSONDecoder().decode(
                CopilotSnapshot.self,
                from: Data(#"{"quota_id":"chat","unlimited":true}"#.utf8)
            ),
        ]

        let snapshot = try #require(QuotaSnapshotBuilder.build(from: .init(
            now: now,
            toolOrderRaw: "claude,codex,antigravity,copilot",
            codexAccounts: codexAccounts,
            claudeUsage: claudeUsage,
            claudeObservedAt: now,
            antigravityAccounts: agAccounts,
            antigravityHiddenEmailsRaw: "hidden@gmail.com",
            copilotSnapshots: copilotSnapshots,
            copilotResetAt: Date(timeIntervalSince1970: 50_000),
            copilotPlan: "individual",
            fallbackQuotas: []
        )))

        #expect(snapshot.schemaVersion == QuotaSnapshot.currentSchemaVersion)
        #expect(snapshot.orderedToolCards.map(\.tool) == [.claudeCode, .codex, .antigravity, .copilot])

        let codex = try #require(snapshot.card(for: .codex))
        #expect(codex.primaryPercent == 68)
        #expect(codex.secondaryPercent == 42)
        #expect(codex.accounts.count == 2)
        #expect(codex.accounts.first(where: \.isCurrent)?.rows.count == 2) // general + independent model
        #expect(codex.status == .healthy)

        let claude = try #require(snapshot.card(for: .claudeCode))
        #expect(claude.primaryPercent == 14)
        #expect(claude.secondaryPercent == 56)
        #expect(claude.status == .critical)

        let ag = try #require(snapshot.card(for: .antigravity))
        #expect(ag.primaryPercent == 82)
        #expect(ag.secondaryPercent == 65)
        #expect(ag.accounts.map(\.id) == ["visible@gmail.com"])
        #expect(ag.aggregateRows.count == 2)
        #expect(ag.status == .healthy)

        let copilot = try #require(snapshot.card(for: .copilot))
        #expect(copilot.primaryPercent == 70)
        #expect(copilot.planBadge == "Individual")
        #expect(copilot.footnote == "210/300")
        #expect(copilot.aggregateRows.count == 1)
        #expect(copilot.status == .healthy)
    }

    @Test
    func buildPublishesEvenWhenOnlySingleToolHasData() throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let agOnly = [
            AGAccountQuota(
                email: "solo@gmail.com",
                tier: nil,
                groups: [
                    AGQuotaGroup(
                        id: "gemini",
                        displayName: "Gemini Models",
                        fiveHour: AGWindow(kind: .fiveHour, remainingFraction: 0.5, resetTime: Date(timeIntervalSince1970: 5_000), description: nil),
                        weekly: nil
                    )
                ]
            )
        ]

        let snapshot = try #require(QuotaSnapshotBuilder.build(from: .init(
            now: now,
            antigravityAccounts: agOnly
        )))

        #expect(snapshot.availableToolCards.map(\.tool) == [.antigravity])
        #expect(snapshot.card(for: .antigravity)?.primaryPercent == 50)
    }

    @Test
    func weeklyExhaustionMarksPrimaryExhaustedWhilePreservingSessionWindow() throws {
        let now = Date(timeIntervalSince1970: 2_000)
        let snapshot = try #require(QuotaSnapshotBuilder.build(from: .init(
            now: now,
            claudeUsage: .init(
                fiveHour: .init(utilization: 25, resetsAt: "4000"),
                sevenDay: .init(utilization: 100, resetsAt: "8000")
            ),
            claudeObservedAt: now
        )))

        let claude = try #require(snapshot.card(for: .claudeCode))
        #expect(claude.status == .exhausted)
        #expect(claude.primaryPercent == 0)
        #expect(claude.secondaryPercent == 0)
        #expect(claude.aggregateRows.first?.fiveHourWindow?.remainingPercent == 75)
        #expect(claude.aggregateRows.first?.fiveHourWindow?.isBlockedByWeekly == true)
    }

    @Test
    func recordCodecRoundTripsFullSnapshotAndRejectsMissingFields() throws {
        let snapshot = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 10_000))
        let record = try QuotaSnapshotRecordCodec.makeRecord(snapshot: snapshot, zoneID: nil)
        let decoded = try QuotaSnapshotRecordCodec.decode(record)
        #expect(decoded == snapshot)

        for field in ["snapshotID", "sourceDeviceID", "schemaVersion", "updatedAt", "payloadData"] {
            let broken = try QuotaSnapshotRecordCodec.makeRecord(snapshot: snapshot, zoneID: nil)
            broken[field] = nil
            do {
                _ = try QuotaSnapshotRecordCodec.decode(broken)
                Issue.record("Decoding should fail when \(field) is missing")
            } catch {
                #expect(Bool(true))
            }
        }
    }

    @Test
    func publisherSkipsUnchangedSnapshotsWithinThrottleWindow() async {
        let suite = makeTestDefaultsSuite("QuotaSnapshotTests.throttle")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { removeTestDefaultsSuite(suite) }

        let store = QuotaSnapshotPublishStore(userDefaults: defaults, key: "test.state")
        let publisher = QuotaSnapshotPublisher(
            publishStore: store,
            now: { Date(timeIntervalSince1970: 1_000) }
        )

        #expect(await publisher.shouldPublish(hash: "same-hash") == true)
        await store.save(.init(lastHash: "same-hash", lastPublishedAt: Date(timeIntervalSince1970: 1_000)))
        #expect(await publisher.shouldPublish(hash: "same-hash") == false)
    }

    @Test
    func cloudKitFailureAfterKeyValuePublishStillMarksSuccess() async {
        let suite = makeTestDefaultsSuite("QuotaSnapshotTests.cloudkitFailure")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { removeTestDefaultsSuite(suite) }

        let store = QuotaSnapshotPublishStore(userDefaults: defaults, key: "test.state.failed")
        let attempts = QuotaSnapshotPublishAttemptCounter()
        let publisher = QuotaSnapshotPublisher(
            saveRecord: { _ in
                await attempts.increment()
                struct SaveFailure: Error {}
                throw SaveFailure()
            },
            publishStore: store,
            now: { Date(timeIntervalSince1970: 2_000) }
        )
        let snapshot = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 2_000))

        await publisher.publishIfNeeded(snapshot: snapshot)
        await publisher.publishIfNeeded(snapshot: snapshot)
        #expect(await attempts.count == 1)
        #expect(await store.load() != nil)
    }

    @Test
    func publishDebouncerCollapsesBurstSchedules() async throws {
        let attempts = QuotaSnapshotPublishAttemptCounter()
        let debouncer = QuotaSnapshotPublishDebouncer(delay: .milliseconds(20)) {
            await attempts.increment()
        }

        await debouncer.schedule()
        await debouncer.schedule()
        try await Task.sleep(for: .milliseconds(60))

        #expect(await attempts.count == 1)
    }
}

struct QuotaSnapshotCloudUpsertTests {
    @Test func fixedCurrentRecordUpdatesWithoutChangeTag() async throws {
        let cloud = QuotaSnapshotCloudStoreDouble()
        let first = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 1_000))
        let second = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 1_100))
        let firstRecord = try QuotaSnapshotRecordCodec.makeRecord(snapshot: first, zoneID: nil)
        let secondRecord = try QuotaSnapshotRecordCodec.makeRecord(snapshot: second, zoneID: nil)
        #expect(firstRecord.recordID == secondRecord.recordID)

        try await QuotaSnapshotPublisher.upsertCloudRecord(firstRecord) { records, policy in
            await cloud.modify(records, policy: policy)
        }
        try await QuotaSnapshotPublisher.upsertCloudRecord(secondRecord) { records, policy in
            await cloud.modify(records, policy: policy)
        }

        let saved = try #require(await cloud.record(for: secondRecord.recordID))
        #expect(try QuotaSnapshotRecordCodec.decode(saved) == second)
        #expect(await cloud.attemptCount == 2)
    }

    @Test func individualSaveFailureIsThrown() async throws {
        let record = try QuotaSnapshotRecordCodec.makeRecord(
            snapshot: QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 1_000)),
            zoneID: nil
        )
        do {
            try await QuotaSnapshotPublisher.upsertCloudRecord(record) { records, _ in
                [records[0].recordID: .failure(QuotaSnapshotCloudFixtureError.perRecordFailure)]
            }
            Issue.record("Individual save failure must throw")
        } catch QuotaSnapshotCloudFixtureError.perRecordFailure {
            // expected
        }
    }
}

private enum QuotaSnapshotCloudFixtureError: Error { case perRecordFailure }

private actor QuotaSnapshotCloudStoreDouble {
    private var records: [CKRecord.ID: CKRecord] = [:]
    private(set) var attemptCount = 0

    func modify(_ incoming: [CKRecord], policy: CKModifyRecordsOperation.RecordSavePolicy) -> [CKRecord.ID: Result<CKRecord, any Error>] {
        attemptCount += 1
        var results: [CKRecord.ID: Result<CKRecord, any Error>] = [:]
        for record in incoming {
            if records[record.recordID] != nil && policy == .ifServerRecordUnchanged {
                results[record.recordID] = .failure(CKError(.serverRecordChanged))
                continue
            }
            records[record.recordID] = record
            results[record.recordID] = .success(record)
        }
        return results
    }

    func record(for id: CKRecord.ID) -> CKRecord? { records[id] }
}

@Suite("OpenPulse 2.0 dashboard regressions")
@MainActor
struct DashboardSourceRegressionTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0, minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @Test("A seven-day overview includes the first day's midnight usage")
    func overviewIncludesFirstCalendarDay() {
        let period = OverviewCalendarRange.current(days: 7, at: date(2026, 10, 3, hour: 15, minute: 42), calendar: calendar)
        #expect(period.start == date(2026, 9, 27))
        #expect(period.end == date(2026, 10, 4))
        #expect(period.start <= date(2026, 9, 27))
        #expect(period.end > date(2026, 10, 3, hour: 23, minute: 59))
    }

    @Test("Adjacent ninety-day periods have one shared boundary")
    func overviewPreviousPeriodDoesNotOverlap() {
        let now = date(2026, 10, 3, hour: 12)
        let current = OverviewCalendarRange.current(days: 90, at: now, calendar: calendar)
        let previous = OverviewCalendarRange.previous(days: 90, at: now, calendar: calendar)
        #expect(current.start == date(2026, 7, 6))
        #expect(current.end == date(2026, 10, 4))
        #expect(previous.start == date(2026, 4, 7))
        #expect(previous.end == current.start)
        #expect(date(2026, 7, 5, hour: 23, minute: 59) < current.start)
        #expect(current.duration == 90 * 86_400)
        #expect(previous.duration == 90 * 86_400)
    }

    @Test("This week follows the calendar's Monday boundary")
    func quotaWeekExcludesPriorWeekendAndFutureDay() {
        let records = [
            DailyStatsRecord(date: date(2026, 9, 26), tool: .claudeCode, totalInputTokens: 100),
            DailyStatsRecord(date: date(2026, 9, 27), tool: .claudeCode, totalInputTokens: 25),
            DailyStatsRecord(date: date(2026, 9, 28), tool: .claudeCode, totalInputTokens: 20),
            DailyStatsRecord(date: date(2026, 9, 29), tool: .codex, totalInputTokens: 30),
            DailyStatsRecord(date: date(2026, 10, 3), tool: .codex, totalInputTokens: 40, totalOutputTokens: 10),
            DailyStatsRecord(date: date(2026, 10, 4), tool: .codex, totalInputTokens: 999)
        ]
        let result = QuotaUsageTotals.summarize(records, at: date(2026, 10, 3, hour: 12), calendar: calendar)
        #expect(result.week == 100)
        #expect(result.total == 225)
        #expect(result.today == 50)
        #expect(result.byTool == [.codex: 50])
    }

    @Test("Today's quota summary rolls over without adding or deleting records")
    func quotaDayRolloverClearsTodayOnly() {
        let records = [DailyStatsRecord(date: date(2026, 10, 3), tool: .codex, totalInputTokens: 40, totalOutputTokens: 10)]
        let before = QuotaUsageTotals.summarize(records, at: date(2026, 10, 3, hour: 23, minute: 59), calendar: calendar)
        let after = QuotaUsageTotals.summarize(records, at: date(2026, 10, 4), calendar: calendar)
        #expect(before.today == 50)
        #expect(after.today == 0)
        #expect(after.byTool.isEmpty)
        #expect(after.week == 50)
        #expect(after.total == 50)
    }

    @Test("Updating an existing daily row changes the quota summary")
    func quotaSummaryReflectsInPlaceTokenUpdate() {
        let record = DailyStatsRecord(date: date(2026, 10, 3), tool: .claudeCode, totalInputTokens: 10)
        let before = QuotaUsageTotals.summarize([record], at: date(2026, 10, 3, hour: 12), calendar: calendar)
        record.totalInputTokens = 70
        record.totalOutputTokens = 20
        let after = QuotaUsageTotals.summarize([record], at: date(2026, 10, 3, hour: 12), calendar: calendar)
        #expect(before.today == 10)
        #expect(after.today == 90)
        #expect(after.byTool[.claudeCode] == 90)
    }

    @Test("A past Codex reset does not prove a full unused window")
    func codexPastResetBecomesUnknown() {
        let now = date(2026, 10, 3, hour: 12, minute: 30)
        let window = CodexWindow(usedPercent: 88, windowMinutes: 300, windowSeconds: nil, resetsAt: date(2026, 10, 3, hour: 12).timeIntervalSince1970)
        let result = CodexQuotaWindowDisplay(window: window, at: now)
        #expect(result.isStale)
        #expect(result.used == nil)
        #expect(result.remaining == nil)
        #expect(result.fraction == nil)
    }

    @Test("Codex allowance is invalid at the exact reset boundary")
    func codexResetBoundaryBecomesUnknown() {
        let now = date(2026, 10, 3, hour: 12)
        let window = CodexWindow(usedPercent: 88, windowMinutes: 300, windowSeconds: nil, resetsAt: now.timeIntervalSince1970)
        let result = CodexQuotaWindowDisplay(window: window, at: now)
        #expect(result.isStale)
        #expect(result.remaining == nil)
        #expect(result.fraction == nil)
    }

    @Test("A known future Codex window with missing usage stays unknown")
    func codexMissingUsageIsNotZeroUsage() {
        let now = date(2026, 10, 3, hour: 12)
        let window = CodexWindow(usedPercent: nil, windowMinutes: 300, windowSeconds: nil, resetsAt: date(2026, 10, 3, hour: 13).timeIntervalSince1970)
        let result = CodexQuotaWindowDisplay(window: window, at: now)
        #expect(!result.isStale)
        #expect(result.used == nil)
        #expect(result.remaining == nil)
        #expect(result.fraction == nil)
    }

    @Test("A fresh Codex observation retains its reported allowance")
    func codexFreshUsageKeepsReportedPercentage() {
        let now = date(2026, 10, 3, hour: 12)
        let window = CodexWindow(usedPercent: 88, windowMinutes: 300, windowSeconds: nil, resetsAt: date(2026, 10, 3, hour: 13).timeIntervalSince1970)
        let result = CodexQuotaWindowDisplay(window: window, at: now)
        #expect(!result.isStale)
        #expect(result.used == 88)
        #expect(result.remaining == 12)
        #expect(result.fraction == 0.12)
    }

    @Test("The Sunday-aligned leap-year 2028 heatmap needs 54 columns")
    func activityLeapYearIncludesLastWeek() {
        #expect(activityHeatmapColumnCount(year: 2028, calendar: calendar) == 54)
        #expect(activityHeatmapColumnCount(year: 2026, calendar: calendar) == 53)
    }

    @Test("Activity heatmaps exclude future dates and other years")
    func activityHeatmapExcludesFutureSamples() {
        let samples = [
            ActivityHeatmapSample(date: date(2027, 12, 31), tokens: 500),
            ActivityHeatmapSample(date: date(2028, 1, 31), tokens: 75),
            ActivityHeatmapSample(date: date(2028, 2, 2), tokens: 300)
        ]
        let totals = activityHeatmapDailyTotals(samples: samples, year: 2028, now: date(2028, 2, 1, hour: 12), calendar: calendar)
        #expect(totals == [date(2028, 1, 31): 75])
    }

    @Test("Heatmap totals follow same-count sample updates")
    func activityHeatmapSameCountUpdateChangesTotals() {
        let before = [ActivityHeatmapSample(date: date(2026, 10, 3), tokens: 10)]
        let after = [ActivityHeatmapSample(date: date(2026, 10, 3), tokens: 70)]
        let now = date(2026, 10, 3, hour: 12)
        #expect(before.count == after.count)
        #expect(activityHeatmapDailyTotals(samples: before, year: 2026, now: now, calendar: calendar)[date(2026, 10, 3)] == 10)
        #expect(activityHeatmapDailyTotals(samples: after, year: 2026, now: now, calendar: calendar)[date(2026, 10, 3)] == 70)
    }

    @Test("Menu-bar today's totals exclude yesterday and tomorrow")
    func menuBarTodayUsesHalfOpenCalendarDay() {
        let stats = [
            MenuBarDailyStatsSnapshot(date: date(2026, 10, 2), tool: .codex, inputTokens: 999, outputTokens: 1),
            MenuBarDailyStatsSnapshot(date: date(2026, 10, 3), tool: .codex, inputTokens: 40, outputTokens: 10),
            MenuBarDailyStatsSnapshot(date: date(2026, 10, 3), tool: .claudeCode, inputTokens: 20, outputTokens: 5),
            MenuBarDailyStatsSnapshot(date: date(2026, 10, 4), tool: .codex, inputTokens: 999, outputTokens: 1)
        ]
        let result = menuBarTodayTokens(from: stats, dayStart: date(2026, 10, 3), calendar: calendar)
        #expect(result == [.codex: 50, .claudeCode: 25])
    }

    @Test("Menu-bar fractions reject expired or nonfinite allowance")
    func menuBarExpiredAndInvalidFractionsStayUnknown() {
        let now = date(2026, 10, 3, hour: 12)
        #expect(menuBarQuotaFraction(remainingFraction: 0.68, resetAt: date(2026, 10, 3, hour: 11), now: now) == nil)
        #expect(menuBarQuotaFraction(remainingFraction: 0.68, resetAt: now, now: now) == nil)
        #expect(menuBarQuotaFraction(remainingFraction: Double.nan, resetAt: date(2026, 10, 3, hour: 13), now: now) == nil)
        #expect(menuBarQuotaFraction(remainingFraction: Double.infinity, resetAt: nil, now: now) == nil)
        #expect(menuBarQuotaFraction(remainingFraction: nil, resetAt: nil, now: now) == nil)
        #expect(menuBarQuotaFraction(remainingFraction: 0.68, resetAt: date(2026, 10, 3, hour: 13), now: now) == 0.68)
    }

    @Test("Hidden Antigravity accounts are removed before menu-bar aggregation")
    func menuBarAntigravityHidingPreservesVisibleAccountOrder() {
        let accounts = [
            AGAccountQuota(email: "first@example.com", tier: nil, groups: []),
            AGAccountQuota(email: "hidden@example.com", tier: nil, groups: []),
            AGAccountQuota(email: "last@example.com", tier: nil, groups: [])
        ]
        let visible = menuBarVisibleAntigravityAccounts(accounts, hiddenAccountEmailsRaw: "hidden@example.com,,")
        #expect(visible.map(\.email) == ["first@example.com", "last@example.com"])
        #expect(menuBarVisibleAntigravityAccounts(accounts, hiddenAccountEmailsRaw: "first@example.com,hidden@example.com,last@example.com").isEmpty)
    }

    @Test("Copilot missing or nonfinite allowance remains unknown")
    func copilotInvalidAllowanceIsNotZero() {
        let invalidValues: [Double?] = [nil, Double.nan, Double.infinity, -Double.infinity]
        for value in invalidValues {
            #expect(copilotAnalysisRemainingFraction(percentRemaining: value) == nil)
        }
        #expect(copilotAnalysisRemainingFraction(percentRemaining: 75) == 0.75)
        #expect(copilotAnalysisRemainingFraction(percentRemaining: 120) == 1)
        #expect(copilotAnalysisRemainingFraction(percentRemaining: -5) == 0)
    }
}
