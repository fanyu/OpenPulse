import Foundation
import Testing
@testable import OpenPulseiPhone

struct QuotaAppStoreTests {
    @Test
    func windowExpirationTransitionsToUnknownAndStale() {
        let now = Date(timeIntervalSince1970: 2_000)
        let expired = QuotaWindowSnapshot(
            id: "5h",
            shortLabel: "5H",
            title: "5小时余量",
            remainingPercent: 0,
            fraction: 0,
            resetAt: now
        )
        let active = QuotaWindowSnapshot(
            id: "5h",
            shortLabel: "5H",
            title: "5小时余量",
            remainingPercent: 65,
            fraction: 0.65,
            resetAt: Date(timeIntervalSince1970: 5_000)
        )

        #expect(expired.isExpired(at: now))
        #expect(expired.effectiveFraction(at: now) == nil)
        #expect(expired.displayValue(at: now) == "—")
        #expect(expired.status(at: now) == .stale)

        #expect(!active.isExpired(at: now))
        #expect(active.effectivePercent(at: now) == 65)
        #expect(active.displayValue(at: now) == "65%")
        #expect(active.status(at: now) == .healthy)
    }

    @Test
    func unlimitedCopilotWindowNeverExpires() {
        let now = Date(timeIntervalSince1970: 5_000)
        let window = QuotaWindowSnapshot(
            id: "chat",
            shortLabel: "∞",
            title: "Chat",
            remainingPercent: 100,
            fraction: 1.0,
            resetAt: Date(timeIntervalSince1970: 1_000),
            isUnlimited: true
        )

        #expect(!window.isExpired(at: now))
        #expect(window.displayValue(at: now) == "∞")
        #expect(window.status(at: now) == .healthy)
    }

    @Test
    func deepLinkParsesToolAndOverviewRoutes() {
        for tool in Tool.allCases {
            let url = OpenPulseDeepLink.url(for: tool)
            #expect(OpenPulseDeepLink.parseTool(from: url) == tool)
        }
        #expect(OpenPulseDeepLink.parseTool(from: OpenPulseDeepLink.url(for: nil)) == nil)
    }

    @Test
    func syncClientPicksNewestAcrossKVSCloudKitAndAppGroupCache() async throws {
        let suite = "QuotaAppStoreTests.newestMerge"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let cacheStore = QuotaSnapshotAppGroupStore(suiteName: suite, key: "cached")

        let older = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 1_000))
        let newer = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 2_000))
        cacheStore.save(older)

        let kvsData = try QuotaSnapshotJSONCodec.encode(older)
        let client = QuotaSnapshotSyncClient(
            cacheStore: cacheStore,
            readKeyValueData: { kvsData },
            fetchCloudKitSnapshot: { newer }
        )

        // With preferCloudKit = false, valid KVS avoids CloudKit fetch and returns KVS/cache.
        let fast = try await client.fetchLatest(false)
        #expect(fast?.updatedAt == older.updatedAt)

        // With preferCloudKit = true, CloudKit is queried and wins because it's newer.
        let fresh = try await client.fetchLatest(true)
        #expect(fresh?.updatedAt == newer.updatedAt)
        #expect(cacheStore.load()?.updatedAt == newer.updatedAt)
    }

    @Test
    func syncClientFallsBackToCloudKitWhenKVSIsCorrupt() async throws {
        let suite = "QuotaAppStoreTests.corruptKVS"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let cacheStore = QuotaSnapshotAppGroupStore(suiteName: suite, key: "cached")

        let expected = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 3_000))
        let client = QuotaSnapshotSyncClient(
            cacheStore: cacheStore,
            readKeyValueData: { Data("not valid json".utf8) },
            fetchCloudKitSnapshot: { expected }
        )

        let result = try await client.fetchLatest(false)
        #expect(result == expected)
    }

    @MainActor
    @Test
    func appStorePreventsOlderSnapshotRegressionAndReloadsWidgetsOnChange() async {
        let oldSnapshot = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 1_000))
        let newSnapshot = QuotaSnapshot.previewSample(now: Date(timeIntervalSince1970: 2_000))
        let responses = QuotaResponseSequence([
            .success(newSnapshot),
            .success(oldSnapshot),
            .success(newSnapshot),
        ])
        let reloadCounter = WidgetReloadCounter()

        let store = QuotaAppStore(
            client: .init(fetchLatest: { _ in try await responses.next() }),
            reloadWidgetTimelines: { reloadCounter.increment() },
            now: { Date(timeIntervalSince1970: 2_010) }
        )

        await store.refresh()
        #expect(store.snapshot == newSnapshot)
        #expect(reloadCounter.count == 1)

        // Older snapshot must be ignored.
        await store.refresh()
        #expect(store.snapshot == newSnapshot)
        #expect(reloadCounter.count == 1)

        // Identical snapshot does not spuriously reload widgets.
        await store.refresh()
        #expect(reloadCounter.count == 1)
    }

    @MainActor
    @Test
    func appStoreHandleDeepLinkSelectsTool() {
        let store = QuotaAppStore(
            client: .init(fetchLatest: { _ in nil }),
            reloadWidgetTimelines: {}
        )
        store.handleDeepLink(OpenPulseDeepLink.url(for: .antigravity))
        #expect(store.selectedTool == .antigravity)

        store.handleDeepLink(OpenPulseDeepLink.url(for: nil))
        #expect(store.selectedTool == nil)
    }

    @Test
    func timelineBoundaryDatesAreSortedFutureResetTimestamps() {
        let now = Date(timeIntervalSince1970: 10_000)
        let snapshot = QuotaSnapshot.previewSample(now: now)
        let boundaries = snapshot.nextTimelineBoundaryDates(after: now, limit: 4)
        #expect(!boundaries.isEmpty)
        #expect(boundaries.allSatisfy { $0 > now })
        #expect(boundaries == boundaries.sorted())
    }

    @Test
    func multiAccountFiveHourExtractorUsesGeminiOnlyAndFlagsWeeklyBlocked() {
        let now = Date(timeIntervalSince1970: 10_000)
        let snapshot = QuotaSnapshot.previewSample(now: now)
        let agCard = snapshot.card(for: .antigravity)
        let items = QuotaAccountFiveHourItem.extract(from: agCard, tool: .antigravity, now: now)

        #expect(items.count == 5)
        #expect(items.map(\.handle) == ["alpha", "beta", "gamma", "delta", "epsilon"])
        #expect(items[0].primaryDisplayText == "100%")
        #expect(items[0].isUsable)
        #expect(items[0].footerText(now: now) == "满额")

        #expect(items[3].primaryDisplayText == "0%")
        #expect(items[3].isExhausted)
        #expect(!items[3].isUsable)

        #expect(items[4].isBlockedByWeekly)
        #expect(items[4].primaryDisplayText == "周限")
        #expect(!items[4].isUsable)

        let weeklyItems = QuotaAccountFiveHourItem.extract(from: agCard, tool: .antigravity, mode: .weekly, now: now)
        #expect(weeklyItems.count == 5)
        #expect(weeklyItems[0].primaryDisplayText == "94%")
        #expect(weeklyItems[3].primaryDisplayText == "68%")
        #expect(weeklyItems[3].isUsable)
        #expect(weeklyItems[4].primaryDisplayText == "0%")
        #expect(!weeklyItems[4].isBlockedByWeekly)
        #expect(weeklyItems[4].isExhausted)
        #expect(!weeklyItems[4].isUsable)

        let suite = "QuotaAppStoreTests.multiAccountMode"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        #expect(MultiAccountWindowModeStore.mode(for: .antigravity, defaults: defaults) == .fiveHour)
        #expect(MultiAccountWindowModeStore.toggle(for: .antigravity, defaults: defaults) == .weekly)
        #expect(MultiAccountWindowModeStore.mode(for: .antigravity, defaults: defaults) == .weekly)
        #expect(MultiAccountWindowModeStore.toggle(for: .antigravity, defaults: defaults) == .fiveHour)
    }
}

private enum QuotaTestError: Error { case unavailable }

private actor QuotaResponseSequence {
    private var items: [Result<QuotaSnapshot?, QuotaTestError>]
    init(_ items: [Result<QuotaSnapshot?, QuotaTestError>]) { self.items = items }
    func next() throws -> QuotaSnapshot? { try items.removeFirst().get() }
}

private final class WidgetReloadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}
