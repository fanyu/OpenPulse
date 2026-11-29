import Foundation
import Observation
#if canImport(WidgetKit)
import WidgetKit
#endif

@MainActor
@Observable
final class QuotaAppStore {
    var snapshot: QuotaSnapshot?
    var selectedTool: Tool?
    var isRefreshing = false
    var lastError: String?
    var showingWidgetGuide = false

    private let client: QuotaSnapshotSyncClient
    private let reloadWidgetTimelines: @Sendable () -> Void
    private let now: @Sendable () -> Date
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var kvsObserverTask: Task<Void, Never>?

    init(
        client: QuotaSnapshotSyncClient = QuotaSnapshotSyncClient(),
        reloadWidgetTimelines: @escaping @Sendable () -> Void = QuotaAppStore.defaultReloadWidgets,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.client = client
        self.reloadWidgetTimelines = reloadWidgetTimelines
        self.now = now
        self.snapshot = client.loadCached()
    }

    deinit {
        kvsObserverTask?.cancel()
    }

    var availableCards: [ToolQuotaCardSnapshot] {
        snapshot?.availableToolCards ?? []
    }

    var displayedCards: [ToolQuotaCardSnapshot] {
        let cards = availableCards
        guard let selectedTool else { return cards }
        let filtered = cards.filter { $0.tool == selectedTool }
        return filtered.isEmpty ? cards : filtered
    }

    func startObservingExternalChanges() {
        guard kvsObserverTask == nil else { return }
        kvsObserverTask = Task { @MainActor [weak self] in
            let stream = NotificationCenter.default.notifications(
                named: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default
            )
            for await _ in stream {
                guard !Task.isCancelled else { break }
                await self?.refresh(preferCloudKit: false)
            }
        }
    }

    func handleDeepLink(_ url: URL) {
        if let tool = OpenPulseDeepLink.parseTool(from: url) {
            selectedTool = tool
        } else if url.scheme?.lowercased() == OpenPulseDeepLink.scheme {
            selectedTool = nil
        }
    }

    func refresh(preferCloudKit: Bool = false) async {
        if let refreshTask {
            await refreshTask.value
            return
        }

        let task = Task { @MainActor in
            isRefreshing = true
            defer {
                isRefreshing = false
                refreshTask = nil
            }

            do {
                if let fetched = try await client.fetchLatest(preferCloudKit),
                   snapshot.map({ fetched.updatedAt >= $0.updatedAt }) ?? true {
                    let changed = snapshot != fetched
                    snapshot = fetched
                    if changed {
                        reloadWidgetTimelines()
                    }
                }
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
        }
        refreshTask = task
        await task.value
    }

    func reloadWidgetsNow() {
        reloadWidgetTimelines()
    }

    func syncStatusSummary(at referenceDate: Date? = nil) -> String {
        let date = referenceDate ?? now()
        if isRefreshing && snapshot == nil {
            return "正在同步..."
        }
        if let snapshot {
            let relative = QuotaSnapshotFormatters.relativeSyncText(updatedAt: snapshot.updatedAt, now: date)
            if snapshot.isStale(at: date) {
                return "同步较旧 · \(relative)"
            }
            return relative
        }
        if lastError != nil {
            return "iCloud 同步暂不可用"
        }
        return "等待 Mac 同步"
    }

    nonisolated private static func defaultReloadWidgets() {
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }
}
