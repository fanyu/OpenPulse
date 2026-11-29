import Foundation
import WidgetKit

struct QuotaOverviewEntry: TimelineEntry {
    let date: Date
    let snapshot: QuotaSnapshot?
    let isPlaceholder: Bool
}

struct QuotaToolEntry: TimelineEntry {
    let date: Date
    let tool: Tool
    let snapshot: QuotaSnapshot?
    let isPlaceholder: Bool
    var windowMode: MultiAccountWindowMode = .fiveHour

    var card: ToolQuotaCardSnapshot? {
        snapshot?.card(for: tool)
    }
}

enum QuotaWidgetTimelineLoader {
    static func loadCachedSnapshot() -> QuotaSnapshot? {
        QuotaSnapshotSyncClient().loadCached()
    }

    static func loadLatestSnapshot(preferCloudKit: Bool) async -> QuotaSnapshot? {
        let client = QuotaSnapshotSyncClient()
        do {
            if let latest = try await client.fetchLatest(preferCloudKit) {
                return latest
            }
        } catch {
            // Fall back silently to cached App Group / KVS snapshot so widgets stay resilient offline.
        }
        return client.loadCached()
    }

    static func buildEntryDates(from snapshot: QuotaSnapshot?, now: Date) -> (dates: [Date], nextRefresh: Date) {
        var dates = [now]
        if let snapshot {
            let boundaryDates = snapshot.nextTimelineBoundaryDates(after: now, limit: 4)
            for date in boundaryDates {
                let slightlyAfter = date.addingTimeInterval(2)
                if slightlyAfter > now && slightlyAfter.timeIntervalSince(now) <= 6 * 3_600 {
                    dates.append(slightlyAfter)
                }
            }
        }
        let nextRefresh = now.addingTimeInterval(15 * 60)
        return (dates, nextRefresh)
    }
}

private struct UncheckedSendableCompletion<Value>: @unchecked Sendable {
    let call: (Value) -> Void
}

// MARK: - Overview Provider

struct OverviewQuotaTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaOverviewEntry {
        QuotaOverviewEntry(date: Date(), snapshot: QuotaSnapshot.previewSample(), isPlaceholder: true)
    }

    func getSnapshot(in context: Context, completion: @escaping (QuotaOverviewEntry) -> Void) {
        let now = Date()
        if context.isPreview {
            let cached = QuotaWidgetTimelineLoader.loadCachedSnapshot() ?? QuotaSnapshot.previewSample(now: now)
            completion(QuotaOverviewEntry(date: now, snapshot: cached, isPlaceholder: false))
            return
        }
        let cached = QuotaWidgetTimelineLoader.loadCachedSnapshot()
        completion(QuotaOverviewEntry(date: now, snapshot: cached, isPlaceholder: false))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaOverviewEntry>) -> Void) {
        let box = UncheckedSendableCompletion(call: completion)
        Task {
            let now = Date()
            let snapshot = await QuotaWidgetTimelineLoader.loadLatestSnapshot(preferCloudKit: false)
            let (dates, nextRefresh) = QuotaWidgetTimelineLoader.buildEntryDates(from: snapshot, now: now)
            let entries = dates.map { QuotaOverviewEntry(date: $0, snapshot: snapshot, isPlaceholder: false) }
            box.call(Timeline(entries: entries, policy: .after(nextRefresh)))
        }
    }
}

// MARK: - Single Tool Provider

struct SingleToolQuotaTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> QuotaToolEntry {
        let now = Date()
        return QuotaToolEntry(
            date: now,
            tool: .codex,
            snapshot: QuotaSnapshot.previewSample(now: now),
            isPlaceholder: true
        )
    }

    func snapshot(for configuration: SelectToolWidgetIntent, in context: Context) async -> QuotaToolEntry {
        let now = Date()
        let tool = configuration.tool.tool
        if context.isPreview {
            let cached = QuotaWidgetTimelineLoader.loadCachedSnapshot() ?? QuotaSnapshot.previewSample(now: now)
            return QuotaToolEntry(date: now, tool: tool, snapshot: cached, isPlaceholder: false)
        }
        let cached = QuotaWidgetTimelineLoader.loadCachedSnapshot()
        return QuotaToolEntry(date: now, tool: tool, snapshot: cached, isPlaceholder: false)
    }

    func timeline(for configuration: SelectToolWidgetIntent, in context: Context) async -> Timeline<QuotaToolEntry> {
        let now = Date()
        let tool = configuration.tool.tool
        let snapshot = await QuotaWidgetTimelineLoader.loadLatestSnapshot(preferCloudKit: false)
        let (dates, nextRefresh) = QuotaWidgetTimelineLoader.buildEntryDates(from: snapshot, now: now)
        let entries = dates.map {
            QuotaToolEntry(date: $0, tool: tool, snapshot: snapshot, isPlaceholder: false)
        }
        return Timeline(entries: entries, policy: .after(nextRefresh))
    }
}

// MARK: - Multi-Account 5H Provider

struct MultiAccountQuotaTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> QuotaToolEntry {
        let now = Date()
        return QuotaToolEntry(
            date: now,
            tool: .antigravity,
            snapshot: QuotaSnapshot.previewSample(now: now),
            isPlaceholder: true
        )
    }

    func snapshot(for configuration: SelectAccountsWidgetIntent, in context: Context) async -> QuotaToolEntry {
        let now = Date()
        let tool = configuration.tool.tool
        let mode = MultiAccountWindowModeStore.mode(for: tool)
        if context.isPreview {
            let cached = QuotaWidgetTimelineLoader.loadCachedSnapshot() ?? QuotaSnapshot.previewSample(now: now)
            return QuotaToolEntry(date: now, tool: tool, snapshot: cached, isPlaceholder: false, windowMode: mode)
        }
        let cached = QuotaWidgetTimelineLoader.loadCachedSnapshot()
        return QuotaToolEntry(date: now, tool: tool, snapshot: cached, isPlaceholder: false, windowMode: mode)
    }

    func timeline(for configuration: SelectAccountsWidgetIntent, in context: Context) async -> Timeline<QuotaToolEntry> {
        let now = Date()
        let tool = configuration.tool.tool
        let mode = MultiAccountWindowModeStore.mode(for: tool)
        let snapshot = await QuotaWidgetTimelineLoader.loadLatestSnapshot(preferCloudKit: false)
        let (dates, nextRefresh) = QuotaWidgetTimelineLoader.buildEntryDates(from: snapshot, now: now)
        let entries = dates.map {
            QuotaToolEntry(date: $0, tool: tool, snapshot: snapshot, isPlaceholder: false, windowMode: mode)
        }
        return Timeline(entries: entries, policy: .after(nextRefresh))
    }
}
