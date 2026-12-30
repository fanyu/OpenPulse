import Foundation
import SwiftData

// MARK: - DataSyncService

/// Orchestrates all parsers with:
///   • Per-tool independent refresh (no global lock — tools run concurrently)
///   • ConsecutiveFailureGate so transient errors don't flash-clear UI data
///   • Heavy parsing work off MainActor via Task.detached(priority: .utility)
///   • FSEvents debounce + path filtering to avoid spurious re-parses
@MainActor
@Observable
final class DataSyncService {

    // MARK: - Public observable state

    /// Per-tool sync state (replacing single global isSyncing).
    let states = SyncStateMap()

    /// Invalidates derived usage caches after a successful usage write, including
    /// in-place updates that leave SwiftData query counts unchanged.
    private(set) var dataRevision: UInt64 = 0

    /// Latest Codex multi-account snapshots.
    private(set) var latestCodexAccounts: [CodexAccountSnapshot] = []

    /// Latest Claude subscription quota response (nil when no subscription).
    private(set) var latestClaudeUsage: ClaudeUsageResponse?
    private(set) var latestClaudeQuotaObservedAt: Date?
    private(set) var latestClaudeAccountInfo: ClaudeAccountInfo?

    /// Latest Antigravity account quota list.
    private(set) var latestAntigravityAccounts: [AGAccountQuota]?
    private(set) var latestAntigravityAccountErrors: [String: String] = [:]
    private(set) var latestAntigravityQuotaObservedAt: Date?
    private(set) var antigravityQuotaSourceMode: AntigravityQuotaSourceMode
    private(set) var refreshingAntigravityAccountEmails: Set<String> = []

    /// Latest Copilot quota snapshots keyed by quota_id.
    private(set) var latestCopilotSnapshots: [String: CopilotSnapshot]?
    private(set) var latestCopilotResetAt: Date?
    private(set) var latestCopilotPlan: String?

    /// Latest local-only WorkBuddy usage summary (strictly parsed from local JSONL, zero network requests).
    private(set) var latestWorkBuddySummary: WorkBuddyLocalUsageSummary?
    /// Latest manually-refreshed WorkBuddy cloud billing quota snapshot (cached across restarts).
    private(set) var latestWorkBuddyQuota: WorkBuddyQuotaSnapshot?

    // MARK: - MenuBarView compatibility helpers

    /// True when any user-visible (network / manual / scheduled) sync is running.
    /// Silent background FSEvents local parses intentionally keep this false so the
    /// sidebar and dashboard headers don't flash "Syncing" every few seconds while coding.
    var isSyncingActive: Bool { isRefreshAllInFlight || Tool.allCases.contains { states[$0].isUserVisibleRefreshing } }

    /// True when any refresh (including silent local file parses) owns a write lock.
    var hasAnyRefreshInFlight: Bool { isRefreshAllInFlight || Tool.allCases.contains { states[$0].isRefreshing } }

    /// Next scheduled poll fire date per tool (nil when manual-only or stopped).
    private(set) var nextScheduledPollDates: [Tool: Date] = [:]

    /// Most recent sync date across all tools.
    var lastSyncDate: Date? { Tool.allCases.compactMap { states[$0].lastSyncDate }.max() }

    /// First non-nil error message across all tools (for status indicator).
    var syncError: String? { Tool.allCases.compactMap { states[$0].lastError }.first }

    /// Refresh a single tool (called from MenuBarView after account switch).
    func sync(tool: Tool) async { await refreshTool(tool) }

    /// Refresh all tools (called from MenuBarView manual refresh button).
    func sync() async { await refreshAll() }

    /// Read back a committed account switch without another API request or relaunch.
    func reloadCodexAccountSnapshots() async throws {
        let accounts = try await codexAccountService.listAccounts()
        latestCodexAccounts = accounts
    }

    func setAntigravityQuotaSourceMode(_ mode: AntigravityQuotaSourceMode) async {
        antigravityQuotaSourceMode = mode
        cacheDefaults.set(mode.rawValue, forKey: AntigravityQuotaSourceMode.storageKey)
        await refreshTool(.antigravity)
    }

    func refreshAntigravityAccount(email: String) async {
        guard !refreshingAntigravityAccountEmails.contains(email) else { return }
        await performQuotaOnlyRefresh(for: .antigravity, refreshKind: .full) {
            self.refreshingAntigravityAccountEmails.insert(email)
            defer { self.refreshingAntigravityAccountEmails.remove(email) }
            do {
                let account = try await antigravityParser.fetchQuota(
                    forAccountEmail: email,
                    mode: antigravityQuotaSourceMode
                )
                let merged = mergeAntigravityAccounts(
                    current: latestAntigravityAccounts ?? [],
                    refreshed: [account],
                    orderedEmails: antigravityOrderedEmails(current: latestAntigravityAccounts ?? [], refreshed: [account])
                )
                let observedAt = account.isFromT3Cache
                    ? (merged.compactMap(\.checkedAt).max() ?? Date())
                    : Date()
                let context = makeWriteContext()
                upsertQuota(antigravityAggregateQuota(from: merged, observedAt: observedAt), context: context)
                try saveUsageContext(context)
                latestAntigravityAccounts = merged
                latestAntigravityQuotaObservedAt = observedAt
                for key in latestAntigravityAccountErrors.keys where key.caseInsensitiveCompare(email) == .orderedSame {
                    latestAntigravityAccountErrors.removeValue(forKey: key)
                }
                Self.persistAntigravityAccountsCache(merged, defaults: cacheDefaults)
                return true
            } catch {
                let message = error.localizedDescription
                latestAntigravityAccountErrors[email] = message
                AppLogger.shared.recordDiagnostic(level: .warning, scope: "antigravity.quota", message: message)
                throw error
            }
        }
    }

    func removeAntigravityAccount(email: String) async {
        for key in refreshingAntigravityAccountEmails where key.caseInsensitiveCompare(email) == .orderedSame {
            refreshingAntigravityAccountEmails.remove(key)
        }
        for key in latestAntigravityAccountErrors.keys where key.caseInsensitiveCompare(email) == .orderedSame {
            latestAntigravityAccountErrors.removeValue(forKey: key)
        }

        let remaining = (latestAntigravityAccounts ?? []).filter {
            $0.email.caseInsensitiveCompare(email) != .orderedSame
        }

        let context = makeWriteContext()
        let toolRaw = Tool.antigravity.rawValue
        let desc = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == toolRaw && $0.accountKey == nil })
        if remaining.isEmpty {
            latestAntigravityAccounts = nil
            latestAntigravityQuotaObservedAt = nil
            cacheDefaults.removeObject(forKey: "cached.antigravityAccountsData")
            if let existing = try? context.fetch(desc) {
                for record in existing {
                    context.delete(record)
                }
            }
            states[.antigravity].reset()
            failureGates[.antigravity]?.reset()
        } else {
            latestAntigravityAccounts = remaining
            Self.persistAntigravityAccountsCache(remaining, defaults: cacheDefaults)
            let observedAt = (try? context.fetch(desc).first?.updatedAt) ?? Date()
            latestAntigravityQuotaObservedAt = observedAt
            upsertQuota(antigravityAggregateQuota(from: remaining, observedAt: observedAt), context: context)
            if latestAntigravityAccountErrors.isEmpty {
                states[.antigravity].clearError()
                failureGates[.antigravity]?.reset()
            }
        }
        try? saveUsageContext(context)
        await scheduleQuotaSnapshotPublishIfNeeded()
    }

    /// Default background poll intervals per tool (seconds).
    static let defaultPollInterval: [Tool: TimeInterval] = [
        .claudeCode:   300,
        .codex:        300,
        .antigravity:  180,
        .copilot:     3600,
        .workbuddy:      0,
    ]

    /// Deterministic initial phase offsets (seconds) so tools never collide on
    /// startup or share harmonic timer alignments (e.g. 3m / 5m / 60m LCM).
    static let pollPhaseOffset: [Tool: TimeInterval] = [
        .codex:        0,
        .claudeCode:  25,
        .antigravity: 50,
        .copilot:     75,
        .workbuddy:  100,
    ]

    /// Staggered startup launch offsets (seconds) to avoid simultaneous cold-start spikes.
    private static let launchStaggerOffset: [Tool: TimeInterval] = [
        .codex:       0.0,
        .claudeCode:  0.6,
        .antigravity: 1.2,
        .copilot:     1.8,
        .workbuddy:   2.0,
    ]

    static let localFileWatchEnabledKey = "sync.localFileWatch.enabled"
    private static let localEventDebounceDuration: Duration = .milliseconds(1500)
    private static let localEventCooldown: TimeInterval = 8

    static func pollIntervalKey(for tool: Tool) -> String {
        "sync.pollInterval.\(tool.rawValue)"
    }

    static func minimumPollInterval(for tool: Tool) -> TimeInterval {
        tool == .copilot ? 300 : 60
    }

    /// User-selectable polling presets per tool (seconds; `0` means manual-only).
    static func pollIntervalOptions(for tool: Tool) -> [TimeInterval] {
        switch tool {
        case .copilot:
            [300, 900, 1800, 3600, 7200, 0]
        case .workbuddy:
            [1800, 3600, 7200, 0]
        case .claudeCode, .codex, .antigravity:
            [60, 180, 300, 600, 900, 1800, 3600, 0]
        }
    }

    static func normalizedPollInterval(_ raw: TimeInterval, for tool: Tool) -> TimeInterval {
        guard raw.isFinite else { return defaultPollInterval[tool] ?? 300 }
        if raw <= 0 { return 0 }
        return max(minimumPollInterval(for: tool), raw)
    }

    static func pollInterval(for tool: Tool, defaults: UserDefaults = .standard) -> TimeInterval {
        let key = pollIntervalKey(for: tool)
        guard defaults.object(forKey: key) != nil else {
            return defaultPollInterval[tool] ?? 300
        }
        return normalizedPollInterval(defaults.double(forKey: key), for: tool)
    }

    /// Computes the next one-shot timer delay with phase staggering and bounded jitter
    /// (`jitterUnit` in `[-1, 1]`). Returns `nil` when `baseInterval <= 0` (manual-only).
    static func nextPollDelay(
        for tool: Tool,
        baseInterval: TimeInterval,
        isInitial: Bool,
        jitterUnit: Double = Double.random(in: -1...1)
    ) -> TimeInterval? {
        guard baseInterval > 0 else { return nil }
        let clampedJitterUnit = max(-1, min(1, jitterUnit))
        let maxJitter = min(15.0, baseInterval * 0.05)
        let jitter = clampedJitterUnit * maxJitter
        let phase = isInitial
            ? (pollPhaseOffset[tool] ?? 0).truncatingRemainder(dividingBy: max(60, baseInterval))
            : 0
        return max(30, baseInterval + phase + jitter)
    }

    func currentPollInterval(for tool: Tool) -> TimeInterval {
        Self.pollInterval(for: tool, defaults: cacheDefaults)
    }

    func setPollInterval(_ interval: TimeInterval, for tool: Tool) {
        let normalized = Self.normalizedPollInterval(interval, for: tool)
        cacheDefaults.set(normalized, forKey: Self.pollIntervalKey(for: tool))
        if isRunning {
            schedulePollTimer(for: tool, isInitial: true)
        }
    }

    func resetPollIntervalsToDefaults() {
        for tool in Tool.allCases {
            cacheDefaults.removeObject(forKey: Self.pollIntervalKey(for: tool))
            if isRunning {
                schedulePollTimer(for: tool, isInitial: true)
            }
        }
    }

    var isLocalFileWatchEnabled: Bool {
        guard cacheDefaults.object(forKey: Self.localFileWatchEnabledKey) != nil else { return true }
        return cacheDefaults.bool(forKey: Self.localFileWatchEnabledKey)
    }

    func setLocalFileWatchEnabled(_ enabled: Bool) {
        cacheDefaults.set(enabled, forKey: Self.localFileWatchEnabledKey)
        guard isRunning else { return }
        if enabled {
            if fsEventStream == nil {
                startFSEventWatching()
            }
        } else {
            fsEventStream?.stop()
            fsEventStream = nil
            fsDebounceTask?.cancel()
            fsDebounceTask = nil
            clearPendingLocalRefreshes()
        }
    }

    /// Lightweight paths watched even when only the Menu Bar is active (for live local quota updates).
    private static let quotaOnlyFSWatchRoots: [(path: String, tool: Tool)] = [
        (.homeDirectory + "/.codex/config.toml",                                     .codex),
        (.homeDirectory + "/.codex/sessions",                                        .codex),
    ]

    /// Full local session paths watched only while the main app window is open.
    private static let fsWatchRoots: [(path: String, tool: Tool)] = [
        (.homeDirectory + "/.claude/projects",                                       .claudeCode),
        (.homeDirectory + "/.config/claude/projects",                                .claudeCode),
        (.homeDirectory + "/.codex/config.toml",                                     .codex),
        (.homeDirectory + "/.codex/sessions",                                        .codex),
        (.homeDirectory + "/Library/Application Support/orca/codex-runtime-home/home", .codex),
        (.homeDirectory + "/.gemini/antigravity",                                    .antigravity),
        (.homeDirectory + "/.gemini/antigravity-cli",                                .antigravity),
        (.homeDirectory + "/.gemini/antigravity-acp",                                .antigravity),
        (.homeDirectory + "/.t3/userdata/providers/antigravity",                     .antigravity),
        (.homeDirectory + "/.workbuddy/projects",                                    .workbuddy),
        (.homeDirectory + "/.workbuddy-ai/projects",                                 .workbuddy),
        (.homeDirectory + "/.codebuddy/projects",                                    .workbuddy),
    ]
    private static let antigravityFilteredRoots: [String] = [
        .homeDirectory + "/.t3/userdata/providers/antigravity",
        .homeDirectory + "/.gemini/antigravity",
        .homeDirectory + "/.gemini/antigravity-cli",
        .homeDirectory + "/.gemini/antigravity-acp",
    ]
    private static let piAgentSessionWatchRoots: [String] = [
        .homeDirectory + "/.omp/agent/sessions",
        .homeDirectory + "/.pi/agent/sessions",
    ]

    /// Claude Code bridge cache dir/file (triggers quota refresh, not session parse).
    private static let claudeBridgeRoot: String = ClaudeCodeBridgeInstaller.cacheURL
        .deletingLastPathComponent().path
    private static let claudeBridgeCachePath: String = ClaudeCodeBridgeInstaller.cacheURL.path
    private static let t3CachesRoot: String = AntigravityParser.defaultT3CachesDir.path
    private static let t3SettingsRoot: String = AntigravityParser.defaultT3SettingsURL.deletingLastPathComponent().path
    private static let t3SettingsPath: String = AntigravityParser.defaultT3SettingsURL.path
    private static let claudeDesktopRoot: String = .homeDirectory + "/Library/Application Support/Claude"
    private static let claudeDesktopBuddyTokensPath: String = claudeDesktopRoot + "/buddy-tokens.json"

    private static func isT3AntigravityCachePath(_ path: String) -> Bool {
        if path == t3SettingsPath { return true }
        guard path.hasPrefix(t3CachesRoot + "/") else { return false }
        let fileName = (path as NSString).lastPathComponent
        return fileName.hasPrefix("antigravity") && fileName.hasSuffix(".json")
    }

    // MARK: - Private state

    private let claudeParser: ClaudeCodeParser
    private let codexParser: CodexParser
    private let antigravityParser: AntigravityParser
    private let workbuddyParser: WorkBuddyParser
    private let workbuddyQuotaClient: WorkBuddyQuotaClient
    private let copilotClient = CopilotAPIClient()
    private let codexAccountService: CodexAccountService
    private let quotaSnapshotPublisher: QuotaSnapshotPublisher?
    private let cacheDefaults: UserDefaults
    @ObservationIgnored private let postRefreshOverride: (@MainActor (Tool?) async -> Void)?
    @ObservationIgnored private let antigravityQuotaFetchOverride: (@MainActor () async throws -> AGQuotaFetchResult)?
    private var dotTextAPIService = DotTextAPIService()

    private let modelContainer: ModelContainer
    /// Dedicated read-only context for cheap lookups (hasStoredData, notifications).
    /// Reused across calls to avoid repeated context allocation overhead.
    private var readContext: ModelContext

    // Per-tool failure gates
    private var failureGates: [Tool: ConsecutiveFailureGate] = {
        Dictionary(uniqueKeysWithValues: Tool.allCases.map { ($0, ConsecutiveFailureGate()) })
    }()

    // Poll timers and background tasks
    private var isRunning = false
    private var pollTimers: [Tool: Timer] = [:]
    private var fsEventStream: FSEventStream?
    private var fsDebounceTask: Task<Void, Never>?
    private var pendingFSPaths: Set<String> = []
    private var pendingLocalRefreshTools: Set<Tool> = []
    private var pendingBridgeQuotaRefresh = false
    private var pendingCodexLocalQuotaRefresh = false
    private var pendingT3AntigravityQuotaRefresh = false
    private var lastLocalRefreshAt: [Tool: Date] = [:]
    @ObservationIgnored private var localCatchUpTasks: [Tool: Task<Void, Never>] = [:]
    @ObservationIgnored private var localWorkGeneration: UInt64 = 0
    private var acceptingLocalEvents = true
    private var isRefreshAllInFlight = false

    // Tracks when Claude supplemental API metadata (cedar_ember / extra_usage) was last refreshed
    private var lastClaudeSupplementFetchAt: Date?
    private static let claudeSupplementTTL: TimeInterval = 900

    // Tracks the last sync cutoff date used per-tool for incremental parsing
    private var lastParsedAt: [Tool: Date] = [:]

    /// True while the main dashboard window is visible (or in unit tests).
    /// When false (Menu Bar background mode), OpenPulse skips historical session scans
    /// and shrinks FSEvents to lightweight quota-only paths.
    private(set) var sessionScanningActive: Bool
    private var lastTodayUsageRefreshAt: Date?
    private static let todayUsagePopoverCooldown: TimeInterval = 60
    @ObservationIgnored private var mainWindowSessionSyncTask: Task<Void, Never>?

    // One-time flag: backfill Codex placeholder model names at most once per launch
    private var codexBackfillDone = false

    // Dot-text push debounce
    @ObservationIgnored private var dotTextPushTask: Task<Void, Never>?
    @ObservationIgnored private var quotaSnapshotPublishDebouncer: QuotaSnapshotPublishDebouncer?

    // MARK: - Init / lifecycle

    init(
        modelContainer: ModelContainer,
        codexAccountService: CodexAccountService,
        quotaSnapshotPublisher: QuotaSnapshotPublisher? = QuotaSnapshotPublisher.makeIfAvailable(),
        restoreCachedSnapshots: Bool = true,
        sessionScanningActive: Bool = true,
        claudeParser: ClaudeCodeParser = ClaudeCodeParser(),
        codexParser: CodexParser = CodexParser(),
        antigravityParser: AntigravityParser = AntigravityParser(),
        workbuddyParser: WorkBuddyParser = WorkBuddyParser(),
        workbuddyQuotaClient: WorkBuddyQuotaClient = WorkBuddyQuotaClient(),
        cacheDefaults: UserDefaults = .standard,
        postRefresh: (@MainActor (Tool?) async -> Void)? = nil,
        antigravityQuotaFetch: (@MainActor () async throws -> AGQuotaFetchResult)? = nil
    ) {
        self.modelContainer = modelContainer
        self.codexAccountService = codexAccountService
        self.sessionScanningActive = sessionScanningActive
        self.claudeParser = claudeParser
        self.codexParser = codexParser
        self.antigravityParser = antigravityParser
        self.workbuddyParser = workbuddyParser
        self.workbuddyQuotaClient = workbuddyQuotaClient
        self.quotaSnapshotPublisher = quotaSnapshotPublisher
        self.cacheDefaults = cacheDefaults
        self.postRefreshOverride = postRefresh
        self.antigravityQuotaFetchOverride = antigravityQuotaFetch
        self.antigravityQuotaSourceMode = AntigravityQuotaSourceMode.current(defaults: cacheDefaults)
        let restoredAGAccounts = restoreCachedSnapshots ? Self.restoredAntigravityAccountsCache(defaults: cacheDefaults) : nil
        self.latestAntigravityAccounts = restoredAGAccounts
        self.latestAntigravityQuotaObservedAt = restoredAGAccounts?.compactMap(\.checkedAt).max()
        self.latestClaudeUsage = restoreCachedSnapshots ? Self.restoredClaudeUsageCache(defaults: cacheDefaults) : nil
        self.latestClaudeQuotaObservedAt = restoreCachedSnapshots ? cacheDefaults.object(forKey: "cached.claudeQuotaObservedAt") as? Date : nil
        self.latestWorkBuddyQuota = restoreCachedSnapshots ? Self.restoredWorkBuddyQuotaCache(defaults: cacheDefaults) : nil
        let ctx = ModelContext(modelContainer)
        ctx.autosaveEnabled = false
        self.readContext = ctx
        if quotaSnapshotPublisher != nil {
            self.quotaSnapshotPublishDebouncer = QuotaSnapshotPublishDebouncer(delay: .milliseconds(500)) { [weak self] in
                await self?.publishQuotaSnapshotIfNeeded()
            }
        }
    }

    func start() {
        isRunning = true
        acceptingLocalEvents = true
        purgeLegacyRefreshPreferences()
        purgeOrphanedQuotas()
        for tool in Tool.allCases { schedulePollTimer(for: tool, isInitial: true) }
        if isLocalFileWatchEnabled {
            startFSEventWatching()
        }
        if UserDefaults.standard.bool(forKey: "notifications.enabled") {
            NotificationService.shared.requestPermission()
        }
        Task {
            await scheduleQuotaSnapshotPublishIfNeeded()
            await refreshAllStaggeredOnLaunch()
        }
    }

    func stop() {
        isRunning = false
        acceptingLocalEvents = false
        pollTimers.values.forEach { $0.invalidate() }
        pollTimers.removeAll()
        nextScheduledPollDates.removeAll()
        fsEventStream?.stop()
        fsEventStream = nil
        fsDebounceTask?.cancel()
        fsDebounceTask = nil
        mainWindowSessionSyncTask?.cancel()
        mainWindowSessionSyncTask = nil
        clearPendingLocalRefreshes()
        dotTextPushTask?.cancel()
        Task { await quotaSnapshotPublishDebouncer?.cancel() }
    }

    /// Toggles full local session scanning and FSEvents scope based on whether the main window is open.
    /// When the main window is closed, OpenPulse stays in lightweight Menu Bar mode (quota only).
    func setMainWindowVisible(_ visible: Bool) {
        guard sessionScanningActive != visible else { return }
        sessionScanningActive = visible
        AppLogger.shared.info("[sync] main window visible=\(visible) (session scanning \(visible ? "active" : "paused"))")

        if isRunning && isLocalFileWatchEnabled {
            restartFSEventWatching()
        }

        if visible {
            mainWindowSessionSyncTask?.cancel()
            mainWindowSessionSyncTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.syncLocalSessionsForMainWindow()
            }
        } else {
            mainWindowSessionSyncTask?.cancel()
            mainWindowSessionSyncTask = nil
            pendingLocalRefreshTools.removeAll()
        }
    }

    /// Lightweight today-only local usage refresh when the user opens the Menu Bar popover
    /// while the main window is closed, throttled so rapid popover opens stay zero-cost.
    func refreshTodayUsageIfNeeded() async {
        guard !sessionScanningActive else { return }
        let now = Date()
        if let last = lastTodayUsageRefreshAt, now.timeIntervalSince(last) < Self.todayUsagePopoverCooldown {
            return
        }
        lastTodayUsageRefreshAt = now
        let todayStart = Calendar.current.startOfDay(for: now)
        await withTaskGroup(of: Void.self) { group in
            for tool in [Tool.claudeCode, .codex, .antigravity, .workbuddy] {
                group.addTask {
                    await self.refreshLocalFiles(for: tool, cutoffOverride: todayStart, advanceParseCursor: false)
                }
            }
        }
        guard !Task.isCancelled, !sessionScanningActive else { return }
        let sourcesChanged = await Task.detached(priority: .utility) {
            SessionSourceRegistry.shared.rediscoverIfStale()
        }.value
        guard sourcesChanged, !Task.isCancelled, !sessionScanningActive else { return }
        lastParsedAt.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for tool in [Tool.claudeCode, .codex, .antigravity, .workbuddy] {
                group.addTask {
                    await self.refreshLocalFiles(for: tool, cutoffOverride: todayStart, advanceParseCursor: false)
                }
            }
        }
    }

    /// Reloads local session source configuration (after discovery, toggling, or adding custom folders).
    func reloadSessionSources(rediscover: Bool = false) async {
        if rediscover {
            await Task.detached(priority: .utility) {
                SessionSourceRegistry.shared.rediscover()
            }.value
        }
        lastParsedAt.removeAll()
        if isRunning && isLocalFileWatchEnabled {
            restartFSEventWatching()
        }
        if sessionScanningActive {
            await syncLocalSessionsForMainWindow()
        }
    }

    private func syncLocalSessionsForMainWindow() async {
        await Task.detached(priority: .utility) {
            SessionSourceRegistry.shared.ensureDiscovered()
        }.value
        await withTaskGroup(of: Void.self) { group in
            for tool in [Tool.claudeCode, .codex, .antigravity, .workbuddy] {
                group.addTask {
                    await self.refreshLocalFiles(for: tool)
                }
            }
        }
        guard !Task.isCancelled else { return }
        let sourcesChanged = await Task.detached(priority: .utility) {
            SessionSourceRegistry.shared.rediscoverIfStale()
        }.value
        guard sourcesChanged, !Task.isCancelled, sessionScanningActive else { return }
        lastParsedAt.removeAll()
        if isRunning && isLocalFileWatchEnabled {
            restartFSEventWatching()
        }
        await withTaskGroup(of: Void.self) { group in
            for tool in [Tool.claudeCode, .codex, .antigravity, .workbuddy] {
                group.addTask {
                    await self.refreshLocalFiles(for: tool)
                }
            }
        }
    }

    // MARK: - Public refresh API

    /// Refresh all tools concurrently. This is the primary manual entry point.
    func refreshAll() async {
        guard !isRefreshAllInFlight else { return }
        isRefreshAllInFlight = true
        defer {
            isRefreshAllInFlight = false
        }
        await withTaskGroup(of: Void.self) { group in
            for tool in Tool.allCases {
                group.addTask { await self.refreshTool(tool) }
            }
        }
        await publishAfterSuccessfulRefresh()
    }

    /// Gentle staggered launch sweep so cold startup does not spike disk & network across all 4 tools at t=0.
    private func refreshAllStaggeredOnLaunch() async {
        guard !isRefreshAllInFlight else { return }
        isRefreshAllInFlight = true
        defer {
            isRefreshAllInFlight = false
        }
        await withTaskGroup(of: Void.self) { group in
            for tool in Tool.allCases {
                let offset = Self.launchStaggerOffset[tool] ?? 0
                let skipRemoteOnLaunch = tool == .workbuddy && currentPollInterval(for: .workbuddy) <= 0
                group.addTask {
                    if offset > 0 {
                        try? await Task.sleep(for: .milliseconds(Int(offset * 1000)))
                    }
                    guard !Task.isCancelled else { return }
                    // Conservative safety: when WorkBuddy is manual-only (default), never hit its
                    // remote billing endpoint on cold start — only load local JSONL summary.
                    if skipRemoteOnLaunch {
                        await self.refreshLocalFiles(for: .workbuddy)
                    } else {
                        await self.refreshTool(tool)
                    }
                }
            }
        }
        await publishAfterSuccessfulRefresh()
    }

    /// Refresh a single tool (called by per-tool timers and manual refresh).
    func refreshTool(_ tool: Tool) async {
        guard states[tool].beginRefresh(kind: .full) else { return }
        defer {
            endRefreshAndScheduleLocalCatchUp(for: tool)
            if isRunning {
                schedulePollTimer(for: tool, isInitial: false)
            }
        }

        do {
            try await performToolRefresh(tool)
            states[tool].recordSuccess()
            failureGates[tool]?.recordSuccess()
            if sessionScanningActive {
                lastParsedAt[tool] = Date()
            }
            if !isRefreshAllInFlight {
                await publishAfterSuccessfulRefresh(for: tool)
            } else {
                await scheduleQuotaSnapshotPublishIfNeeded()
            }
        } catch {
            let hasPriorData = hasStoredData(for: tool)
            let shouldSurface = failureGates[tool]?.shouldSurfaceError(onFailureWithPriorData: hasPriorData) ?? true
            if shouldSurface {
                states[tool].recordError(error.localizedDescription)
            } else {
                // Suppress transient error — keep showing last-known data silently
                states[tool].clearError()
            }
            AppLogger.shared.warning("[\(tool.rawValue)] refresh error (surfaced=\(shouldSurface)): \(error.localizedDescription)")
        }
    }

    /// Quota-only work owns the same per-tool gate as polling and session imports.
    /// An accepted, saved snapshot advances sync time, never the session parse cursor.
    func performQuotaOnlyRefresh(
        for tool: Tool,
        refreshKind: SyncRefreshKind = .full,
        onBusy: (@MainActor () -> Void)? = nil,
        operation: @MainActor () async throws -> Bool
    ) async {
        guard !Task.isCancelled else { return }
        guard states[tool].beginRefresh(kind: refreshKind) else { onBusy?(); return }
        defer { endRefreshAndScheduleLocalCatchUp(for: tool) }
        do {
            guard try await operation() else { return }
            states[tool].recordSuccess()
            failureGates[tool]?.recordSuccess()
            if !isRefreshAllInFlight {
                await publishAfterSuccessfulRefresh(for: tool)
            }
        } catch {
            // Keep the last successful snapshot and error state on local read failures.
            AppLogger.shared.warning("[\(tool.rawValue)] quota-only refresh failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Private: dispatch per tool

    private func performToolRefresh(_ tool: Tool) async throws {
        // All heavy parsing runs off MainActor so the UI stays responsive.
        let context = makeWriteContext()

        switch tool {
        case .claudeCode:
            try await refreshClaudeCode(context: context)
        case .codex:
            try await refreshCodex(context: context)
        case .antigravity:
            try await refreshAntigravity(context: context)
            return // Local tasks and quota have independent save boundaries.
        case .copilot:
            try await refreshCopilot(context: context)
        case .workbuddy:
            try await refreshWorkBuddy(context: context)
        }

        try saveUsageContext(context)
    }

    /// Shared save boundary; failed saves never announce a new usage snapshot.
    func saveUsageContext(_ context: ModelContext) throws {
        let usageChanged = (context.insertedModelsArray + context.changedModelsArray + context.deletedModelsArray)
            .contains { $0 is SessionRecord || $0 is DailyStatsRecord }
        try context.save()
        readContext = makeWriteContext()
        if usageChanged { dataRevision &+= 1 }
    }

    /// Notify observers (Trends, Activity, Settings) after external session deletions/restorations.
    func notifyUsageRecordsMutated() {
        readContext = makeWriteContext()
        dataRevision &+= 1
    }

    /// Clear hidden session IDs and force a full rescan so restored historical sessions reappear immediately.
    func restoreHiddenSessionsAndResync() async {
        SessionManagementService.unhideAllSessions(defaults: cacheDefaults)
        lastParsedAt.removeAll()
        await refreshAll()
    }

    func usageCacheWasCleared() {
        fsDebounceTask?.cancel()
        fsDebounceTask = nil
        clearPendingLocalRefreshes()
        lastParsedAt.removeAll()
        lastClaudeSupplementFetchAt = nil
        codexBackfillDone = false
        latestCodexAccounts = []
        latestClaudeUsage = nil
        latestClaudeQuotaObservedAt = nil
        latestClaudeAccountInfo = nil
        latestAntigravityAccounts = nil
        latestAntigravityAccountErrors = [:]
        latestAntigravityQuotaObservedAt = nil
        latestCopilotSnapshots = nil
        latestCopilotResetAt = nil
        latestCopilotPlan = nil
        latestWorkBuddySummary = nil
        latestWorkBuddyQuota = nil
        readContext = makeWriteContext()
        for tool in Tool.allCases {
            states[tool].reset()
            failureGates[tool]?.reset()
        }
        for key in ["cached.claudeUsageData", "cached.claudeQuotaObservedAt", "cached.antigravityAccountsData", "cached.codexLimitsData", "cached.workbuddyQuotaData"] {
            cacheDefaults.removeObject(forKey: key)
        }
        dataRevision &+= 1
    }

    // MARK: - Claude Code

    private func refreshClaudeCode(context: ModelContext) async throws {
        // 1. Parse local session files only when the main window is active.
        if sessionScanningActive {
            let since = incrementalCutoff(for: .claudeCode)
            let todayStart = Calendar.current.startOfDay(for: Date())
            let (sessions, cacheStats) = try await Task.detached(priority: .utility) {
                let sessions  = try await self.claudeParser.parseSessions(since: since)
                let cliStats  = (try? await self.claudeParser.parseDailyStatsFromCache()) ?? []
                let desktopStats = (try? await self.claudeParser.parseDailyStatsFromClaudeDesktop()) ?? []
                return (sessions, cliStats + desktopStats)
            }.value

            try await upsertSessions(sessions, context: context)

            // Merge cache stats with session-derived stats so today's tokens are always present.
            // stats-cache.json may not cover today yet; sessions are always fresh.
            var mergedStats = try mergeDailyStats(cacheStats, sessions: sessions, tool: .claudeCode, context: context)

            // If today still has no tokens after the merge (incremental cutoff may have skipped
            // earlier sessions), do a full scan of today's sessions to fill the gap.
            let todayHasTokens = mergedStats.contains {
                $0.date == todayStart && ($0.totalInputTokens + $0.totalOutputTokens) > 0
            }
            if !todayHasTokens {
                let todaySessions = try await Task.detached(priority: .utility) {
                    try await self.claudeParser.parseSessions(since: todayStart)
                }.value
                try await upsertSessions(todaySessions, context: context)
                mergedStats = try mergeDailyStats(mergedStats, sessions: todaySessions, tool: .claudeCode, context: context)
            }

            mergedStats.forEach { upsertDailyStats($0, context: context) }
        }

        // 2. Account info (cheap local read, do once or on first miss)
        if latestClaudeAccountInfo == nil {
            latestClaudeAccountInfo = await claudeParser.readAccountInfo()
        }

        // 3. Quota — prefer bridge cache, fall back to API
        await refreshClaudeQuota(context: context)
    }

    private func refreshClaudeQuota(context: ModelContext) async {
        // Restore persisted quota on first run so UI isn't empty at launch
        if latestClaudeUsage == nil, let cached = Self.restoredClaudeUsageCache(defaults: cacheDefaults) {
            latestClaudeUsage = cached
            latestClaudeQuotaObservedAt = cacheDefaults.object(forKey: "cached.claudeQuotaObservedAt") as? Date
            upsertQuota(toolQuotaFromClaudeUsage(cached), context: context)
        }

        // Try bridge cache first (zero network cost for 5h/7d windows)
        do {
            let quota = try await claudeParser.readSubscriptionQuotaFromBridge()
            if let bridgeUsage = quota.raw as? ClaudeUsageResponse {
                var merged = bridgeUsage.mergingSupplementalMetadata(from: latestClaudeUsage)
                let needsSupplement = merged.cedarEmber == nil
                    || lastClaudeSupplementFetchAt.map { Date().timeIntervalSince($0) >= Self.claudeSupplementTTL } ?? true
                if needsSupplement, let supplement = await fetchClaudeSupplementalUsage() {
                    merged = bridgeUsage.mergingSupplementalMetadata(from: supplement)
                    lastClaudeSupplementFetchAt = Date()
                }
                latestClaudeUsage = merged
                latestClaudeQuotaObservedAt = quota.updatedAt
                persistClaudeUsageCache(merged, observedAt: quota.updatedAt)
            }
            upsertQuota(quota, context: context)
            return
        } catch {
            AppLogger.shared.info("[claude] bridge quota unavailable: \(error.localizedDescription); falling back to API")
        }

        // API fallback when bridge cache is unavailable
        do {
            let quota = try await claudeParser.fetchSubscriptionQuotaFromClaudeDesktop()
            if let usage = quota.raw as? ClaudeUsageResponse {
                let merged = usage.mergingSupplementalMetadata(from: latestClaudeUsage)
                latestClaudeUsage = merged
                latestClaudeQuotaObservedAt = quota.updatedAt
                lastClaudeSupplementFetchAt = Date()
                persistClaudeUsageCache(merged, observedAt: quota.updatedAt)
            }
            upsertQuota(quota, context: context)
            return
        } catch {
            AppLogger.shared.info("[claude] desktop quota unavailable: \(error.localizedDescription); falling back to CLI OAuth API")
        }

        // CLI OAuth API fallback when desktop usage is unavailable
        do {
            let quota = try await claudeParser.fetchSubscriptionQuota()
            if let usage = quota.raw as? ClaudeUsageResponse {
                let merged = usage.mergingSupplementalMetadata(from: latestClaudeUsage)
                latestClaudeUsage = merged
                latestClaudeQuotaObservedAt = quota.updatedAt
                lastClaudeSupplementFetchAt = Date()
                persistClaudeUsageCache(merged, observedAt: quota.updatedAt)
            }
            upsertQuota(quota, context: context)
        } catch {
            AppLogger.shared.warning("[claude] API quota failed: \(error.localizedDescription)")
        }
    }

    private func fetchClaudeSupplementalUsage() async -> ClaudeUsageResponse? {
        if let desktop = try? await claudeParser.fetchSubscriptionQuotaFromClaudeDesktop(),
           let usage = desktop.raw as? ClaudeUsageResponse {
            return usage
        }
        if let oauth = try? await claudeParser.fetchSubscriptionQuota(),
           let usage = oauth.raw as? ClaudeUsageResponse {
            return usage
        }
        return nil
    }

    /// File events consume bridge data only; unavailable caches await the normal poll.
    func refreshClaudeQuotaFromBridge() async {
        await performQuotaOnlyRefresh(for: .claudeCode, refreshKind: .local, onBusy: { self.pendingBridgeQuotaRefresh = true }) {
            let quota = try await claudeParser.readSubscriptionQuotaFromBridge()
            try Task.checkCancellation()
            let context = makeWriteContext()
            upsertQuota(quota, context: context)
            try saveUsageContext(context)
            if let usage = quota.raw as? ClaudeUsageResponse {
                let merged = usage.mergingSupplementalMetadata(from: latestClaudeUsage)
                latestClaudeUsage = merged
                latestClaudeQuotaObservedAt = quota.updatedAt
                persistClaudeUsageCache(merged, observedAt: quota.updatedAt)
            }
            return true
        }
    }

    // MARK: - Codex

    private func refreshCodex(context: ModelContext) async throws {
        // 1. Parse local sessions + daily stats only when the main window is open;
        //    always keep lightweight local rate limits fresh for Menu Bar quota.
        let rateLimitSnapshot: CodexParser.LocalRateLimitSnapshot?
        if sessionScanningActive {
            let since = incrementalCutoff(for: .codex)
            let needsBackfill = !codexBackfillDone && hasCodexPlaceholderModels(context: context)
            let effectiveSince: Date? = needsBackfill ? nil : since

            let (sessions, dailyStats, rl) = try await Task.detached(priority: .utility) {
                let sessions = try await self.codexParser.parseSessions(since: effectiveSince)
                let stats    = try await self.codexParser.parseDailyStats(since: since)
                let rl       = await self.codexParser.parseLatestRateLimitsSnapshot()
                return (sessions, stats, rl)
            }.value

            try await upsertSessions(sessions, context: context)
            if needsBackfill && !sessions.isEmpty { codexBackfillDone = true }
            dailyStats.forEach { upsertDailyStats($0, context: context) }
            rateLimitSnapshot = rl
        } else {
            rateLimitSnapshot = await Task.detached(priority: .utility) {
                await self.codexParser.parseLatestRateLimitsSnapshot()
            }.value
        }

        // 2. Account sync + quota
        try await codexAccountService.syncCurrentSelectionFromAuthFile()
        let smartSwitch = UserDefaults.standard.bool(forKey: "codex.smartSwitch.enabled")
        let knownCount  = try await codexAccountService.listAccounts().count
        let currentHasResetCreditDetails = try await codexAccountService.currentAccountHasResetCreditDetails()

        var accounts: [CodexAccountSnapshot]
        if !smartSwitch,
           currentHasResetCreditDetails,
           let snapshot = rateLimitSnapshot,
           shouldPreferLocalCodexLimits(snapshot, accountCount: knownCount)
        {
            _ = try await codexAccountService.refreshCurrentUsage(force: true)
            _ = try await codexAccountService.applyLocalRateLimitsToCurrentAccount(snapshot.limits)
            accounts = try await codexAccountService.refreshStaleUsage(excludingCurrentAccount: true)
        } else {
            accounts = try await codexAccountService.refreshAllUsage()
        }

        // Auto smart-switch
        if smartSwitch,
           let decision = try? await codexAccountService.autoSmartSwitchIfNeeded(accounts: accounts)
        {
            AppLogger.shared.warning("[codex] auto switch → \(decision.account.titleText)\(decision.usedCLIFallback ? " (CLI)" : "")")
            accounts = try await codexAccountService.listAccounts()
        } else if !smartSwitch,
                  let snapshot = rateLimitSnapshot,
                  shouldPreferLocalCodexLimits(snapshot, accountCount: accounts.count)
        {
            accounts = try await codexAccountService.applyLocalRateLimitsToCurrentAccount(snapshot.limits)
        }

        latestCodexAccounts = accounts
        removeStaleCodexQuotas(validAccountKeys: Set(accounts.map(\.accountID)), context: context)
        accounts.compactMap(\.generalQuota).forEach { upsertQuota($0, context: context) }

        // Fallback quota from local rate limits when API returned nothing
        if accounts.isEmpty,
           let limits = rateLimitSnapshot?.limits,
           limits.hasUsableGeneralWindow()
        {
            let fallback = ToolQuota(
                id: Tool.codex.rawValue, tool: .codex,
                accountKey: nil, accountLabel: nil,
                remaining: limits.fiveHourWindow?.remainingPercent.map { Int($0) },
                total: 100, unit: .tokens,
                resetAt: limits.fiveHourWindow?.resetDate,
                updatedAt: Date(), raw: limits
            )
            upsertQuota(fallback, context: context)
        }
    }

    // MARK: - Antigravity

    private func refreshAntigravity(context: ModelContext) async throws {
        // 1. Parse local markdown / T3 / Orca / OMP transcript files only when main window is open.
        if sessionScanningActive {
            let since = incrementalCutoff(for: .antigravity)
            let sessions = try await Task.detached(priority: .utility) {
                try await self.antigravityParser.parseSessions(since: since)
            }.value
            try await upsertSessions(sessions, context: context)
            try mergeDailyStats([], sessions: sessions, tool: .antigravity, context: context)
                .forEach { upsertDailyStats($0, context: context) }
            try Task.checkCancellation()
            try saveUsageContext(context)
            lastParsedAt[.antigravity] = Date()
        }

        // 2. Quota (T3 Code local cache or Google Cloud Code Assist API)
        do {
            let result: AGQuotaFetchResult
            if let antigravityQuotaFetchOverride {
                result = try await antigravityQuotaFetchOverride()
            } else {
                result = try await antigravityParser.fetchAllAccountQuotas(mode: antigravityQuotaSourceMode)
            }
            try Task.checkCancellation()
            let refreshedEmails = Set(result.accounts.map(\.email))
            let failedEmails = result.orderedEmails.filter { !refreshedEmails.contains($0) }
            let validEmails = Set(result.orderedEmails)
            var nextErrors = latestAntigravityAccountErrors.filter { validEmails.contains($0.key) && !refreshedEmails.contains($0.key) }
            for (email, message) in result.accountErrors where !refreshedEmails.contains(email) {
                nextErrors[email] = message
            }
            let mergedAccounts = mergeAntigravityAccounts(
                current: latestAntigravityAccounts ?? [],
                refreshed: result.accounts,
                orderedEmails: result.orderedEmails
            )
            if !mergedAccounts.isEmpty {
                // A partial response includes older retained accounts. Do not give the
                // aggregate a new observation time until every credentialed account succeeds.
                let observedAt: Date
                if failedEmails.isEmpty {
                    observedAt = result.observedAt ?? Date()
                } else {
                    let toolRaw = Tool.antigravity.rawValue
                    var previous = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == toolRaw && $0.accountKey == nil })
                    previous.fetchLimit = 1
                    observedAt = try context.fetch(previous).first?.updatedAt ?? .distantPast
                }
                upsertQuota(antigravityAggregateQuota(from: mergedAccounts, observedAt: observedAt), context: context)
                try saveUsageContext(context)
                latestAntigravityAccounts = mergedAccounts
                latestAntigravityQuotaObservedAt = observedAt
                Self.persistAntigravityAccountsCache(mergedAccounts, defaults: cacheDefaults)
            }
            latestAntigravityAccountErrors = nextErrors
            if !failedEmails.isEmpty {
                let detail = failedEmails.compactMap { nextErrors[$0] }.first
                let summary = detail.map {
                    "Quota refresh failed for \(failedEmails.count) of \(result.orderedEmails.count) accounts: \($0)"
                } ?? "Quota refresh failed for \(failedEmails.count) of \(result.orderedEmails.count) accounts."
                throw AntigravityError.apiFailed(summary)
            }
        } catch {
            AppLogger.shared.warning("[antigravity] quota failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - Copilot

    private func refreshCopilot(context: ModelContext) async throws {
        do {
            let (quota, snapshots, plan) = try await copilotClient.fetchQuota()
            latestCopilotSnapshots = snapshots
            latestCopilotResetAt   = quota.resetAt
            latestCopilotPlan      = plan
            upsertQuota(quota, context: context)
        } catch {
            AppLogger.shared.warning("[copilot] quota failed: \(error.localizedDescription)")
            throw error     // propagate so FailureGate can count it
        }
    }

    // MARK: - WorkBuddy (local JSONL + conservative manual read-only billing quota)

    private func refreshWorkBuddy(context: ModelContext) async throws {
        // 1. Local JSONL sessions / summary (0 network)
        if sessionScanningActive {
            let since = incrementalCutoff(for: .workbuddy)
            let (sessions, summary) = try await Task.detached(priority: .utility) {
                try await self.workbuddyParser.parseSessionsAndSummary(since: since)
            }.value
            try await upsertSessions(sessions, context: context)
            try mergeDailyStats([], sessions: sessions, tool: .workbuddy, context: context)
                .forEach { upsertDailyStats($0, context: context) }
            latestWorkBuddySummary = summary
        } else {
            let summary = await Task.detached(priority: .utility) {
                await self.workbuddyParser.parseLocalSummary()
            }.value
            latestWorkBuddySummary = summary
        }

        // 2. Conservative read-only billing quota (strictly read-only auth, never refreshes tokens)
        do {
            let snapshot = try await workbuddyQuotaClient.fetchQuota()
            latestWorkBuddyQuota = snapshot
            Self.persistWorkBuddyQuotaCache(snapshot, defaults: cacheDefaults)
            upsertQuota(snapshot.toToolQuota(), context: context)
        } catch {
            AppLogger.shared.warning("[workbuddy] quota failed: \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - FSEvents (local-files-only, no API calls)

    /// Called by FSEvents when local files change. Runs only the parsers for the affected
    /// tools — never touches network APIs. Coalesces rapid bursts with debounce + cooldown.
    func handleLocalFileChange(paths: [String]) {
        guard acceptingLocalEvents else { return }
        pendingFSPaths.formUnion(paths)
        fsDebounceTask?.cancel()
        let extraDelay = remainingLocalCooldown(for: toolsAffectedByPaths(Array(pendingFSPaths)))
        fsDebounceTask = Task { [weak self] in
            if extraDelay > 0 {
                try? await Task.sleep(for: .milliseconds(Int(extraDelay * 1000)))
            } else {
                try? await Task.sleep(for: Self.localEventDebounceDuration)
            }
            guard !Task.isCancelled else { return }
            await self?.flushLocalFileChanges()
        }
    }

    private func remainingLocalCooldown(for tools: Set<Tool>) -> TimeInterval {
        let now = Date()
        var maxRemaining: TimeInterval = 0
        for tool in tools {
            if let last = lastLocalRefreshAt[tool] {
                let elapsed = now.timeIntervalSince(last)
                let remaining = Self.localEventCooldown - elapsed
                if remaining > maxRemaining {
                    maxRemaining = remaining
                }
            }
        }
        return maxRemaining
    }

    func flushLocalFileChanges() async {
        let paths = pendingFSPaths.sorted()
        pendingFSPaths.removeAll()
        guard !paths.isEmpty else { return }

        let affectedTools = toolsAffectedByPaths(paths)
        let bridgeTriggered = paths.contains(Self.claudeBridgeCachePath)
        let t3AntigravityCacheTriggered = paths.contains(where: { Self.isT3AntigravityCachePath($0) })

        if sessionScanningActive {
            // If an Antigravity file changed outside currently registered roots (e.g. a newly created
            // T3 Code provider hash), re-run shallow discovery so the new root is picked up live.
            let hasUncoveredAntigravityPath = paths.contains { path in
                Self.antigravityFilteredRoots.contains(where: { path.hasPrefix($0) })
                    && !SessionSourceRegistry.shared.toolsAffected(by: path).contains(.antigravity)
            }
            if hasUncoveredAntigravityPath {
                let sourcesChanged = await Task.detached(priority: .utility) {
                    SessionSourceRegistry.shared.rediscoverIfStale(minInterval: 5)
                }.value
                if sourcesChanged {
                    lastParsedAt[.antigravity] = nil
                    if isRunning && isLocalFileWatchEnabled {
                        restartFSEventWatching()
                    }
                }
            }
            await withTaskGroup(of: Void.self) { group in
                for tool in affectedTools {
                    // Local-files-only refresh — skip quota API
                    group.addTask { await self.refreshLocalFiles(for: tool) }
                }
            }
        }

        if bridgeTriggered {
            await refreshClaudeQuotaFromBridge()
        }

        if t3AntigravityCacheTriggered {
            await refreshAntigravityQuotaFromT3Cache()
        }

        // Quick FSEvents-driven Codex quota update (local rate-limit JSONL only)
        if paths.contains(where: { $0.contains("/.codex/") }) {
            await refreshCodexLocalQuotaFromFile()
        }
    }

    func refreshLocalFiles(
        for tool: Tool,
        cutoffOverride: Date? = nil,
        advanceParseCursor: Bool = true
    ) async {
        guard !Task.isCancelled else { return }
        guard states[tool].beginRefresh(kind: .local) else {
            if sessionScanningActive {
                pendingLocalRefreshTools.insert(tool)
            }
            return
        }
        defer { endRefreshAndScheduleLocalCatchUp(for: tool) }
        lastLocalRefreshAt[tool] = Date()
        let since = cutoffOverride ?? incrementalCutoff(for: tool)
        let context = makeWriteContext()
        do {
            switch tool {
            case .claudeCode:
                let (sessions, stats) = try await Task.detached(priority: .utility) {
                    let s = try await self.claudeParser.parseSessions(since: since)
                    let d = (try? await self.claudeParser.parseDailyStatsFromCache()) ?? []
                    let desktop = (try? await self.claudeParser.parseDailyStatsFromClaudeDesktop()) ?? []
                    return (s, d + desktop)
                }.value
                try await upsertSessions(sessions, context: context)
                try mergeDailyStats(stats, sessions: sessions, tool: .claudeCode, context: context)
                    .forEach { upsertDailyStats($0, context: context) }
            case .codex:
                let needsBackfill = cutoffOverride == nil && !codexBackfillDone && hasCodexPlaceholderModels(context: context)
                let effectiveSince: Date? = needsBackfill ? nil : since
                let (sessions, stats) = try await Task.detached(priority: .utility) {
                    let s = try await self.codexParser.parseSessions(since: effectiveSince)
                    let d = try await self.codexParser.parseDailyStats(since: since)
                    return (s, d)
                }.value
                try await upsertSessions(sessions, context: context)
                if needsBackfill && !sessions.isEmpty { codexBackfillDone = true }
                stats.forEach { upsertDailyStats($0, context: context) }
            case .antigravity:
                let sessions = try await Task.detached(priority: .utility) {
                    try await self.antigravityParser.parseSessions(since: since)
                }.value
                try await upsertSessions(sessions, context: context)
                try mergeDailyStats([], sessions: sessions, tool: .antigravity, context: context)
                    .forEach { upsertDailyStats($0, context: context) }
            case .copilot:
                break   // no local files
            case .workbuddy:
                let (sessions, summary) = try await Task.detached(priority: .utility) {
                    try await self.workbuddyParser.parseSessionsAndSummary(since: since)
                }.value
                try await upsertSessions(sessions, context: context)
                try mergeDailyStats([], sessions: sessions, tool: .workbuddy, context: context)
                    .forEach { upsertDailyStats($0, context: context) }
                latestWorkBuddySummary = summary
            }
            try Task.checkCancellation()
            try saveUsageContext(context)
            states[tool].recordSuccess()
            failureGates[tool]?.recordSuccess()
            if advanceParseCursor {
                lastParsedAt[tool] = Date()
            }
            if !isRefreshAllInFlight {
                await publishAfterSuccessfulRefresh(for: tool)
            }
        } catch {
            // Local file errors are silent — stale data is better than a flash of nothing
            AppLogger.shared.warning("[\(tool.rawValue)] local file parse error (silent): \(error.localizedDescription)")
        }
    }

    /// Re-read Codex local rate-limit JSONL and apply quota without hitting the API.
    private func refreshCodexLocalQuotaFromFile() async {
        await performQuotaOnlyRefresh(for: .codex, refreshKind: .local, onBusy: { self.pendingCodexLocalQuotaRefresh = true }) {
            guard !UserDefaults.standard.bool(forKey: "codex.smartSwitch.enabled") else { return false }
            guard let snapshot = await codexParser.parseLatestRateLimitsSnapshot() else { return false }
            try await codexAccountService.syncCurrentSelectionFromAuthFile()
            try Task.checkCancellation()
            let accountCount = try await codexAccountService.listAccounts().count
            guard shouldPreferLocalCodexLimits(snapshot, accountCount: accountCount) else { return false }
            let accounts = try await codexAccountService.applyLocalRateLimitsToCurrentAccount(snapshot.limits)
            try Task.checkCancellation()
            let context = makeWriteContext()
            removeStaleCodexQuotas(validAccountKeys: Set(accounts.map(\.accountID)), context: context)
            accounts.compactMap(\.generalQuota).forEach { upsertQuota($0, context: context) }
            try saveUsageContext(context)
            latestCodexAccounts = accounts
            AppLogger.shared.recordDiagnostic(scope: "codex.localQuota", message: "updated quota from local JSONL")
            return true
        }
    }

    /// Re-read T3 Code's local Antigravity quota caches without issuing Google API requests.
    func refreshAntigravityQuotaFromT3Cache() async {
        guard antigravityQuotaSourceMode != .apiOnly else { return }
        await performQuotaOnlyRefresh(
            for: .antigravity,
            refreshKind: .local,
            onBusy: { self.pendingT3AntigravityQuotaRefresh = true }
        ) {
            if let result = await antigravityParser.readT3CacheQuotaResult(),
               !result.accounts.isEmpty {
                let observedAt = result.observedAt ?? Date()
                let context = makeWriteContext()
                upsertQuota(antigravityAggregateQuota(from: result.accounts, observedAt: observedAt), context: context)
                try saveUsageContext(context)
                latestAntigravityAccounts = result.accounts
                latestAntigravityAccountErrors = [:]
                latestAntigravityQuotaObservedAt = observedAt
                Self.persistAntigravityAccountsCache(result.accounts, defaults: cacheDefaults)
                AppLogger.shared.recordDiagnostic(
                    scope: "antigravity.t3Cache",
                    message: "updated \(result.accounts.count) accounts from ~/.t3/caches"
                )
                return true
            }
            // All T3 accounts were removed/disabled while showing T3 cache: clear stale cache entries.
            if latestAntigravityAccounts?.allSatisfy(\.isFromT3Cache) == true {
                let context = makeWriteContext()
                let toolRaw = Tool.antigravity.rawValue
                let desc = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == toolRaw && $0.accountKey == nil })
                if let existing = try? context.fetch(desc) {
                    for record in existing { context.delete(record) }
                }
                try? saveUsageContext(context)
                latestAntigravityAccounts = nil
                latestAntigravityAccountErrors = [:]
                latestAntigravityQuotaObservedAt = nil
                cacheDefaults.removeObject(forKey: "cached.antigravityAccountsData")
                return true
            }
            return false
        }
    }

    private func endRefreshAndScheduleLocalCatchUp(for tool: Tool) {
        states[tool].endRefresh()
        scheduleLocalCatchUp(for: tool)
    }

    private func hasPendingLocalRefresh(for tool: Tool) -> Bool {
        pendingLocalRefreshTools.contains(tool)
            || (tool == .claudeCode && pendingBridgeQuotaRefresh)
            || (tool == .codex && pendingCodexLocalQuotaRefresh)
            || (tool == .antigravity && pendingT3AntigravityQuotaRefresh)
    }

    private func scheduleLocalCatchUp(for tool: Tool) {
        guard acceptingLocalEvents, !states[tool].isRefreshing, hasPendingLocalRefresh(for: tool), localCatchUpTasks[tool] == nil else { return }
        let generation = localWorkGeneration
        localCatchUpTasks[tool] = Task { [weak self] in
            guard let self else { return }
            await Task.yield()
            if !Task.isCancelled, self.localWorkGeneration == generation, !self.states[tool].isRefreshing {
                let parseLocalFiles = self.pendingLocalRefreshTools.remove(tool) != nil
                let readBridge = tool == .claudeCode && self.pendingBridgeQuotaRefresh
                let readCodexQuota = tool == .codex && self.pendingCodexLocalQuotaRefresh
                let readT3AGCache = tool == .antigravity && self.pendingT3AntigravityQuotaRefresh
                if readBridge { self.pendingBridgeQuotaRefresh = false }
                if readCodexQuota { self.pendingCodexLocalQuotaRefresh = false }
                if readT3AGCache { self.pendingT3AntigravityQuotaRefresh = false }
                if parseLocalFiles { await self.refreshLocalFiles(for: tool) }
                if readBridge { await self.refreshClaudeQuotaFromBridge() }
                if readCodexQuota { await self.refreshCodexLocalQuotaFromFile() }
                if readT3AGCache { await self.refreshAntigravityQuotaFromT3Cache() }
            }
            guard self.localWorkGeneration == generation else { return }
            self.localCatchUpTasks[tool] = nil
            if !Task.isCancelled { self.scheduleLocalCatchUp(for: tool) }
        }
    }

    private func clearPendingLocalRefreshes() {
        localWorkGeneration &+= 1
        localCatchUpTasks.values.forEach { $0.cancel() }
        localCatchUpTasks.removeAll()
        pendingFSPaths.removeAll()
        pendingLocalRefreshTools.removeAll()
        pendingBridgeQuotaRefresh = false
        pendingCodexLocalQuotaRefresh = false
        pendingT3AntigravityQuotaRefresh = false
    }

    /// Await the already scheduled, bounded local work without starting a poll.
    func awaitLocalCatchUps() async {
        let tasks = Array(localCatchUpTasks.values)
        for task in tasks { await task.value }
    }

    // MARK: - Helpers: Codex local rate limits

    private func isUsableCodexLimits(_ limits: CodexRateLimits) -> Bool {
        limits.hasUsableKnownWindow()
    }

    private func shouldPreferLocalCodexLimits(_ snapshot: CodexParser.LocalRateLimitSnapshot, accountCount: Int) -> Bool {
        guard isUsableCodexLimits(snapshot.limits) else { return false }
        return accountCount <= 1
    }

    // MARK: - Helpers: incremental cutoff

    /// Returns last-parsed date minus 1 h buffer so we don't miss sessions that started
    /// just before the previous parse completed.
    private func incrementalCutoff(for tool: Tool) -> Date? {
        lastParsedAt[tool].map { Calendar.current.date(byAdding: .hour, value: -1, to: $0)! }
    }

    // MARK: - Helpers: determine affected tools from FSEvent paths

    func toolsAffectedByPaths(_ paths: [String]) -> Set<Tool> {
        var tools = Set<Tool>()
        for path in paths {
            if path == Self.claudeDesktopRoot || path.hasPrefix(Self.claudeDesktopRoot + "/") {
                tools.insert(.claudeCode)
            }
            if Self.piAgentSessionWatchRoots.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
                tools.formUnion([.antigravity, .claudeCode, .codex])
            }
            for (root, tool) in Self.fsWatchRoots where path.hasPrefix(root) {
                tools.insert(tool)
            }
            if sessionScanningActive {
                tools.formUnion(SessionSourceRegistry.shared.toolsAffected(by: path))
            }
        }
        return tools
    }

    // MARK: - Helpers: SwiftData (all operate on a dedicated context)

    private static let upsertBatchYieldSize = 100

    private func makeWriteContext() -> ModelContext {
        let ctx = ModelContext(modelContainer)
        ctx.autosaveEnabled = false
        return ctx
    }

    func upsertSessions(_ sessions: [ToolSession], context: ModelContext) async throws {
        let hiddenIDs = SessionManagementService.hiddenSessionIDs(defaults: cacheDefaults)
        let visibleSessions = hiddenIDs.isEmpty
            ? sessions
            : sessions.filter { !hiddenIDs.contains($0.id) }
        for start in stride(from: 0, to: visibleSessions.count, by: Self.upsertBatchYieldSize) {
            let batch = Array(visibleSessions[start..<min(start + Self.upsertBatchYieldSize, visibleSessions.count)])
            let ids = batch.map(\.id)
            let desc = FetchDescriptor<SessionRecord>(predicate: #Predicate { ids.contains($0.id) })
            let records = try context.fetch(desc)
            var existingByID = records.reduce(into: [UUID: SessionRecord]()) { $0[$1.id] = $1 }
            for session in batch {
                if let existing = existingByID[session.id] {
                    if existing.inputTokens != session.inputTokens { existing.inputTokens = session.inputTokens }
                    if existing.outputTokens != session.outputTokens { existing.outputTokens = session.outputTokens }
                    if existing.cacheReadTokens != session.cacheReadTokens { existing.cacheReadTokens = session.cacheReadTokens }
                    if existing.cacheWriteTokens != session.cacheWriteTokens { existing.cacheWriteTokens = session.cacheWriteTokens }
                    if existing.endedAt != session.endedAt { existing.endedAt = session.endedAt }
                    if !session.taskDescription.isEmpty && existing.taskDescription != session.taskDescription { existing.taskDescription = session.taskDescription }
                    if !session.model.isEmpty && existing.model != session.model { existing.model = session.model }
                    if !session.cwd.isEmpty && existing.cwd != session.cwd { existing.cwd = session.cwd }
                    if existing.gitBranch != session.gitBranch { existing.gitBranch = session.gitBranch }
                } else {
                    let record = SessionRecord(
                        id: session.id, tool: session.tool,
                        startedAt: session.startedAt, endedAt: session.endedAt,
                        inputTokens: session.inputTokens, outputTokens: session.outputTokens,
                        cacheReadTokens: session.cacheReadTokens, cacheWriteTokens: session.cacheWriteTokens,
                        taskDescription: session.taskDescription, model: session.model,
                        cwd: session.cwd, gitBranch: session.gitBranch
                    )
                    context.insert(record)
                    existingByID[session.id] = record
                }
            }
            // Yield between bounded batches rather than blocking the UI for an import.
            await Task.yield()
        }
    }

    /// Merges cache-based daily stats with session-derived stats.
    /// Cache stats are preferred for historical days; sessions fill gaps (especially today).
    private func mergeDailyStats(_ cacheStats: [DailyStats], sessions: [ToolSession], tool: Tool, context: ModelContext) throws -> [DailyStats] {
        let calendar = Calendar.current
        // Incremental files are not complete daily totals. Include already imported
        // conversations for each affected range before replacing persisted day rows.
        var sourceSessions = sessions
        if let first = sessions.map(\.startedAt).min(), let last = sessions.map(\.startedAt).max() {
            let start = calendar.startOfDay(for: first)
            let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: last))!
            let toolRaw = tool.rawValue
            let desc = FetchDescriptor<SessionRecord>(predicate: #Predicate { $0.toolRaw == toolRaw && $0.startedAt >= start && $0.startedAt < end })
            sourceSessions = try context.fetch(desc).map { record in
                ToolSession(id: record.id, tool: tool, startedAt: record.startedAt, endedAt: record.endedAt,
                            inputTokens: record.inputTokens, outputTokens: record.outputTokens,
                            cacheReadTokens: record.cacheReadTokens, cacheWriteTokens: record.cacheWriteTokens,
                            taskDescription: record.taskDescription, model: record.model, cwd: record.cwd, gitBranch: record.gitBranch)
            }
        }
        // Aggregate sessions by day
        var sessionMap: [Date: (input: Int, output: Int, cacheRead: Int, count: Int)] = [:]
        for s in sourceSessions {
            let day = calendar.startOfDay(for: s.startedAt)
            var entry = sessionMap[day] ?? (0, 0, 0, 0)
            entry.input     += s.inputTokens
            entry.output    += s.outputTokens
            entry.cacheRead += s.cacheReadTokens
            entry.count     += 1
            sessionMap[day] = entry
        }
        // Start from cache stats. Multiple local sources can report the same day
        // (Claude CLI cache + Claude Desktop buddy-tokens); keep the larger total.
        var resultMap: [Date: DailyStats] = [:]
        for stat in cacheStats {
            let existingTotal = resultMap[stat.date]?.totalTokens ?? 0
            if stat.totalTokens > existingTotal {
                resultMap[stat.date] = stat
            }
        }
        // Fill in / overwrite with session data for days where sessions have more tokens
        for (day, agg) in sessionMap {
            let existing = resultMap[day]
            let existingTotal = (existing?.totalInputTokens ?? 0) + (existing?.totalOutputTokens ?? 0)
            let sessionTotal  = agg.input + agg.output
            if sessionTotal > existingTotal {
                resultMap[day] = DailyStats(
                    date: day, tool: tool,
                    totalInputTokens: agg.input,
                    totalOutputTokens: agg.output,
                    totalCacheReadTokens: agg.cacheRead,
                    sessionCount: agg.count
                )
            }
        }
        return resultMap.values.sorted { $0.date < $1.date }
    }

    private func upsertDailyStats(_ stats: DailyStats, context: ModelContext) {        let date    = stats.date
        let toolRaw = stats.tool.rawValue
        var desc = FetchDescriptor<DailyStatsRecord>(predicate: #Predicate { $0.date == date && $0.toolRaw == toolRaw })
        desc.fetchLimit = 1
        if let existing = (try? context.fetch(desc))?.first {
            if existing.totalInputTokens != stats.totalInputTokens { existing.totalInputTokens = stats.totalInputTokens }
            if existing.totalOutputTokens != stats.totalOutputTokens { existing.totalOutputTokens = stats.totalOutputTokens }
            if existing.totalCacheReadTokens != stats.totalCacheReadTokens { existing.totalCacheReadTokens = stats.totalCacheReadTokens }
            if existing.sessionCount != stats.sessionCount { existing.sessionCount = stats.sessionCount }
        } else {
            context.insert(DailyStatsRecord(
                date: stats.date, tool: stats.tool,
                totalInputTokens: stats.totalInputTokens, totalOutputTokens: stats.totalOutputTokens,
                totalCacheReadTokens: stats.totalCacheReadTokens, sessionCount: stats.sessionCount
            ))
        }
    }

    private func upsertQuota(_ quota: ToolQuota, context: ModelContext) {
        let toolRaw    = quota.tool.rawValue
        let accountKey = quota.accountKey
        var desc = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == toolRaw && $0.accountKey == accountKey })
        desc.fetchLimit = 1
        if let existing = (try? context.fetch(desc))?.first {
            existing.accountLabel = quota.accountLabel
            existing.remaining    = quota.remaining
            existing.total        = quota.total
            existing.resetAt      = quota.resetAt
            existing.updatedAt    = quota.updatedAt
        } else {
            let record = QuotaRecord(
                tool: quota.tool, accountKey: quota.accountKey,
                accountLabel: quota.accountLabel, remaining: quota.remaining,
                total: quota.total, unit: quota.unit, resetAt: quota.resetAt
            )
            record.updatedAt = quota.updatedAt
            context.insert(record)
        }
    }

    private func mergeAntigravityAccounts(
        current: [AGAccountQuota],
        refreshed: [AGAccountQuota],
        orderedEmails: [String]
    ) -> [AGAccountQuota] {
        let currentByEmail = Dictionary(uniqueKeysWithValues: current.map { ($0.email, $0) })
        let refreshedByEmail = Dictionary(uniqueKeysWithValues: refreshed.map { ($0.email, $0) })

        return orderedEmails.compactMap { email in
            switch (currentByEmail[email], refreshedByEmail[email]) {
            case let (_, refreshedAccount?):
                refreshedAccount
            case let (currentAccount?, _):
                currentAccount
            default:
                nil
            }
        }
    }

    private func antigravityOrderedEmails(current: [AGAccountQuota], refreshed: [AGAccountQuota]) -> [String] {
        var seen = Set<String>()
        var emails: [String] = []
        for email in current.map(\.email) + refreshed.map(\.email) where seen.insert(email).inserted {
            emails.append(email)
        }
        return emails
    }

    private func antigravityAggregateQuota(from accounts: [AGAccountQuota], observedAt: Date = Date()) -> ToolQuota {
        let minFraction = accounts.compactMap(\.primaryRemainingFraction).min()
        let resetAt = accounts.compactMap(\.primaryEarliestReset).min()
        let remainingPct = minFraction.map { Int(($0 * 100).rounded()) }
        return ToolQuota(
            id: Tool.antigravity.rawValue, tool: .antigravity,
            accountKey: nil, accountLabel: nil,
            remaining: remainingPct, total: remainingPct == nil ? nil : 100,
            unit: .requests, resetAt: resetAt, updatedAt: observedAt,
            raw: accounts as (any Sendable)
        )
    }

    private func removeStaleCodexQuotas(validAccountKeys: Set<String>, context: ModelContext) {
        let toolRaw = Tool.codex.rawValue
        let desc    = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == toolRaw })
        guard let records = try? context.fetch(desc) else { return }
        for r in records {
            if let key = r.accountKey, !validAccountKeys.contains(key) { context.delete(r) }
        }
    }

    private func hasStoredData(for tool: Tool) -> Bool {
        let toolRaw = tool.rawValue
        let desc = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == toolRaw })
        return ((try? readContext.fetchCount(desc)) ?? 0) > 0
    }

    private func hasCodexPlaceholderModels(context: ModelContext) -> Bool {
        let toolRaw     = Tool.codex.rawValue
        let placeholder = "openai"
        let desc = FetchDescriptor<SessionRecord>(predicate: #Predicate { $0.toolRaw == toolRaw && $0.model == placeholder })
        return ((try? context.fetchCount(desc)) ?? 0) > 0
    }

    private func purgeOrphanedQuotas() {
        let known   = Set(Tool.allCases.map(\.rawValue))
        let context = makeWriteContext()
        let desc    = FetchDescriptor<QuotaRecord>()
        guard let all = try? context.fetch(desc) else { return }
        for r in all where !known.contains(r.toolRaw) { context.delete(r) }
        try? context.save()
    }

    private func purgeLegacyRefreshPreferences() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "menubar.syncIntervalGlobal")
        for tool in Tool.allCases {
            defaults.removeObject(forKey: "syncInterval.\(tool.rawValue)")
        }
    }

    // MARK: - Claude usage cache helpers

    static func restoredClaudeUsageCache(defaults: UserDefaults = .standard) -> ClaudeUsageResponse? {
        guard let data = defaults.data(forKey: "cached.claudeUsageData") else { return nil }
        return try? JSONDecoder().decode(ClaudeUsageResponse.self, from: data)
    }

    private func persistClaudeUsageCache(_ usage: ClaudeUsageResponse, observedAt: Date) {
        if let data = try? JSONEncoder().encode(usage) {
            cacheDefaults.set(data, forKey: "cached.claudeUsageData")
            cacheDefaults.set(observedAt, forKey: "cached.claudeQuotaObservedAt")
        }
    }

    // MARK: - Antigravity accounts cache helpers

    private static func restoredAntigravityAccountsCache(defaults: UserDefaults = .standard) -> [AGAccountQuota]? {
        guard let data = defaults.data(forKey: "cached.antigravityAccountsData") else { return nil }
        return try? JSONDecoder().decode([AGAccountQuota].self, from: data)
    }

    private static func persistAntigravityAccountsCache(_ accounts: [AGAccountQuota], defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(accounts) {
            defaults.set(data, forKey: "cached.antigravityAccountsData")
        }
    }

    static func restoredWorkBuddyQuotaCache(defaults: UserDefaults = .standard) -> WorkBuddyQuotaSnapshot? {
        guard let data = defaults.data(forKey: "cached.workbuddyQuotaData") else { return nil }
        return try? JSONDecoder().decode(WorkBuddyQuotaSnapshot.self, from: data)
    }

    private static func persistWorkBuddyQuotaCache(_ snapshot: WorkBuddyQuotaSnapshot, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: "cached.workbuddyQuotaData")
        }
    }
    private func restoredCodexLimitsCache() -> CodexRateLimits? {
        guard let data = cacheDefaults.data(forKey: "cached.codexLimitsData") else { return nil }
        return try? JSONDecoder().decode(CodexRateLimits.self, from: data)
    }

    private func deskSnapshotCodexAccounts() -> [CodexAccountSnapshot] {
        if latestCodexAccounts.contains(where: { $0.isCurrent && $0.limits != nil }) {
            return latestCodexAccounts
        }

        guard let cached = restoredCodexLimitsCache() else {
            return latestCodexAccounts
        }

        let now = Date()
        return [
            CodexAccountSnapshot(
                id: "desk-cached-codex",
                label: "Codex",
                email: nil,
                accountID: "desk-cached-codex",
                planType: cached.planType,
                teamName: nil,
                addedAt: now,
                updatedAt: now,
                lastFetchedAt: now,
                limits: cached,
                usageError: nil,
                isCurrent: true
            )
        ]
    }

    private func toolQuotaFromClaudeUsage(_ usage: ClaudeUsageResponse) -> ToolQuota {
        let remaining = usage.effectiveRemainingPercent
        let resetAt = usage.isWeeklyExhausted ? (usage.sevenDay?.resetDate ?? usage.fiveHour?.resetDate) : usage.fiveHour?.resetDate
        return ToolQuota(
            id: Tool.claudeCode.rawValue, tool: .claudeCode,
            accountKey: nil, accountLabel: nil,
            remaining: remaining, total: 100, unit: .messages,
            resetAt: resetAt, updatedAt: latestClaudeQuotaObservedAt ?? .distantPast, raw: usage
        )
    }

    // MARK: - Poll timers

    private func schedulePollTimer(for tool: Tool, isInitial: Bool) {
        pollTimers[tool]?.invalidate()
        pollTimers[tool] = nil

        let interval = currentPollInterval(for: tool)
        guard let delay = Self.nextPollDelay(for: tool, baseInterval: interval, isInitial: isInitial) else {
            nextScheduledPollDates.removeValue(forKey: tool)
            return
        }

        let fireDate = Date().addingTimeInterval(delay)
        nextScheduledPollDates[tool] = fireDate
        pollTimers[tool] = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                await self.refreshTool(tool)
            }
        }
    }

    // MARK: - FSEvents

    private func restartFSEventWatching() {
        fsEventStream?.stop()
        fsEventStream = nil
        fsDebounceTask?.cancel()
        fsDebounceTask = nil
        pendingFSPaths.removeAll()
        startFSEventWatching()
    }

    private func startFSEventWatching() {
        var watchPaths: [String] = []
        var seen = Set<String>()
        func addIfExists(_ path: String) {
            if FileManager.default.fileExists(atPath: path), seen.insert(path).inserted {
                watchPaths.append(path)
            }
        }

        if sessionScanningActive {
            for path in SessionSourceRegistry.shared.enabledFSEventWatchPaths() {
                addIfExists(path)
            }
            addIfExists(String.homeDirectory + "/.t3/userdata/providers/antigravity")
            for root in Self.quotaOnlyFSWatchRoots {
                addIfExists(root.path)
            }
            addIfExists(Self.claudeDesktopRoot)
        } else {
            for root in Self.quotaOnlyFSWatchRoots {
                addIfExists(root.path)
            }
        }
        addIfExists(Self.claudeBridgeRoot)
        addIfExists(Self.t3CachesRoot)
        addIfExists(Self.t3SettingsRoot)
        guard !watchPaths.isEmpty else { return }

        AppLogger.shared.info("[fs] watching (\(sessionScanningActive ? "full" : "quota-only")): \(watchPaths)")
        fsEventStream = FSEventStream(paths: watchPaths) { [weak self] changedPaths in
            Task { @MainActor [weak self] in
                let filtered = self?.filterFSEventPaths(changedPaths) ?? []
                guard !filtered.isEmpty else { return }
                self?.handleLocalFileChange(paths: filtered)
            }
        }
        fsEventStream?.start()
    }

    /// Drop paths that are not relevant to avoid noisy re-parses.
    private func filterFSEventPaths(_ paths: [String]) -> [String] {
        paths.filter { path in
            // Bridge dir: only the specific status cache file matters
            if path.hasPrefix(Self.claudeBridgeRoot) {
                return path == Self.claudeBridgeCachePath
            }
            if path.hasPrefix(Self.t3CachesRoot) {
                return Self.isT3AntigravityCachePath(path)
            }
            if path == Self.t3SettingsPath {
                return true
            }
            if path.hasPrefix(Self.t3SettingsRoot + "/")
                && !Self.antigravityFilteredRoots.contains(where: { path.hasPrefix($0) }) {
                return false
            }
            if path.hasPrefix(Self.claudeDesktopRoot) {
                return path == Self.claudeDesktopRoot
                    || path == Self.claudeDesktopBuddyTokensPath
                    || path.hasPrefix(Self.claudeDesktopRoot + "/claude-code-sessions")
            }
            if Self.piAgentSessionWatchRoots.contains(where: { path.hasPrefix($0) }) {
                return path.hasSuffix(".jsonl")
            }
            if Self.antigravityFilteredRoots.contains(where: { path.hasPrefix($0) }) {
                return path.hasSuffix("/transcript.jsonl")
                    || path.hasSuffix("/task.md")
                    || path.hasSuffix("/task.md.resolved")
                    || path.hasSuffix(".metadata.json")
                    || path.hasSuffix("/conversation_summaries.db")
                    || path.hasSuffix("/conversation_summaries.db-wal")
                    || (path.contains("/conversations/") && (path.hasSuffix(".db") || path.hasSuffix(".db-wal")))
            }
            return true
        }
    }

    // MARK: - Dot Text push

    private func scheduleDotTextPush(force: Bool) {
        dotTextPushTask?.cancel()
        dotTextPushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.pushDotTextSnapshot(force: force)
        }
    }

    private func pushDotTextSnapshot(force: Bool) async {
        let codexRaw  = Tool.codex.rawValue
        let claudeRaw = Tool.claudeCode.rawValue
        let ctx  = readContext
        let desc = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == codexRaw || $0.toolRaw == claudeRaw })
        let fallback = (try? ctx.fetch(desc)) ?? []
        await dotTextAPIService.pushQuotaSnapshot(
            codexAccounts: latestCodexAccounts,
            claudeUsage: latestClaudeUsage,
            fallbackQuotas: fallback,
            force: force
        )
    }

    func testDotTextPush() async throws {
        let codexRaw  = Tool.codex.rawValue
        let claudeRaw = Tool.claudeCode.rawValue
        let ctx  = readContext
        let desc = FetchDescriptor<QuotaRecord>(predicate: #Predicate { $0.toolRaw == codexRaw || $0.toolRaw == claudeRaw })
        let fallback = (try? ctx.fetch(desc)) ?? []
        try await dotTextAPIService.testPushQuotaSnapshot(
            codexAccounts: latestCodexAccounts,
            claudeUsage: latestClaudeUsage,
            fallbackQuotas: fallback
        )
    }

    private func publishQuotaSnapshotIfNeeded() async {
        guard let quotaSnapshotPublisher else { return }
        let desc = FetchDescriptor<QuotaRecord>()
        let fallbackQuotas = ((try? readContext.fetch(desc)) ?? []).map { $0.toModel() }
        let snapshotCodexAccounts = deskSnapshotCodexAccounts()
        let snapshotClaudeUsage = latestClaudeUsage ?? Self.restoredClaudeUsageCache(defaults: cacheDefaults)
        let snapshotAGAccounts = latestAntigravityAccounts ?? Self.restoredAntigravityAccountsCache(defaults: cacheDefaults)
        let snapshotWorkBuddyQuota = latestWorkBuddyQuota ?? Self.restoredWorkBuddyQuotaCache(defaults: cacheDefaults)

        let defaults = UserDefaults.standard
        let input = QuotaSnapshotBuilder.Input(
            now: Date(),
            toolOrderRaw: defaults.string(forKey: "menubar.toolOrder"),
            codexAccounts: snapshotCodexAccounts,
            codexSortModeRaw: defaults.string(forKey: MenuBarAccountSortStorage.codexSortModeKey),
            codexManualOrderRaw: defaults.string(forKey: MenuBarAccountSortStorage.codexOrderKey),
            claudeUsage: snapshotClaudeUsage,
            claudeAccountInfo: latestClaudeAccountInfo,
            claudeObservedAt: latestClaudeQuotaObservedAt,
            antigravityAccounts: snapshotAGAccounts,
            antigravityHiddenEmailsRaw: defaults.string(forKey: "ag.hiddenAccountEmails"),
            antigravitySortModeRaw: defaults.string(forKey: MenuBarAccountSortStorage.antigravitySortModeKey),
            antigravityManualOrderRaw: defaults.string(forKey: MenuBarAccountSortStorage.antigravityOrderKey),
            copilotSnapshots: latestCopilotSnapshots,
            copilotResetAt: latestCopilotResetAt,
            copilotPlan: latestCopilotPlan,
            workbuddyQuota: snapshotWorkBuddyQuota,
            fallbackQuotas: fallbackQuotas
        )
        await quotaSnapshotPublisher.publishIfNeeded(input: input)
    }

    private func scheduleQuotaSnapshotPublishIfNeeded() async {
        await quotaSnapshotPublishDebouncer?.schedule()
    }

    /// Polls, local file imports, and quota-only updates share successful propagation.
    /// refreshAll coalesces its child updates and calls this once after they finish.
    private func publishAfterSuccessfulRefresh(for tool: Tool? = nil) async {
        if let postRefreshOverride {
            await postRefreshOverride(tool)
            return
        }
        await scheduleQuotaSnapshotPublishIfNeeded()
        if tool == nil || tool == .codex || tool == .claudeCode {
            scheduleDotTextPush(force: tool == nil)
        }
        checkQuotaNotifications()
    }

    // MARK: - Quota notifications

    private func checkQuotaNotifications() {
        var infos: [String: NotificationService.QuotaInfo] = [:]

        let now = Date()
        if let current = latestCodexAccounts.first(where: \.isCurrent),
           let fraction = current.quota.fraction,
           current.quota.resetAt.map({ $0 > now }) != false {
            infos[Tool.codex.rawValue] = .init(fraction: fraction, resetAt: current.quota.resetAt)
        }
        if let usage = latestClaudeUsage, let frac = usage.effectiveFraction {
            let resetAt = usage.isWeeklyExhausted ? (usage.sevenDay?.resetDate ?? usage.fiveHour?.resetDate) : usage.fiveHour?.resetDate
            if resetAt.map({ $0 > now }) != false {
                infos[Tool.claudeCode.rawValue] = .init(fraction: frac, resetAt: resetAt)
            }
        }
        let ctx  = readContext
        let desc = FetchDescriptor<QuotaRecord>()
        if let records = try? ctx.fetch(desc) {
            for r in records {
                guard infos[r.toolRaw] == nil,
                      !(r.toolRaw == Tool.codex.rawValue && r.accountKey != nil),
                      r.resetAt.map({ $0 > now }) != false,
                      let rem = r.remaining, let tot = r.total, tot > 0 else { continue }
                infos[r.toolRaw] = .init(fraction: Double(rem) / Double(tot), resetAt: r.resetAt)
            }
        }
        NotificationService.shared.checkAndNotify(quotas: infos)
    }
}

// MARK: - Convenience: home directory string

private extension String {
    static let homeDirectory = URL.homeDirectory.path
}

// MARK: - FSEventStream (unchanged wrapper)

final class FSEventStream: @unchecked Sendable {
    private var streamRef: FSEventStreamRef?
    private let callback: @Sendable ([String]) -> Void

    init(paths: [String], callback: @escaping @Sendable ([String]) -> Void) {
        self.callback = callback
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        streamRef = FSEventStreamCreate(
            nil,
            { _, info, _, eventPaths, _, _ in
                guard let info else { return }
                let obj   = Unmanaged<FSEventStream>.fromOpaque(info).takeUnretainedValue()
                let paths = (unsafeBitCast(eventPaths, to: NSArray.self) as? [String]) ?? []
                obj.callback(paths)
            },
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            4.0,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        )
    }

    func start() {
        guard let ref = streamRef else { return }
        FSEventStreamSetDispatchQueue(ref, DispatchQueue.main)
        FSEventStreamStart(ref)
    }

    func stop() {
        guard let ref = streamRef else { return }
        FSEventStreamStop(ref)
        FSEventStreamInvalidate(ref)
        FSEventStreamRelease(ref)
        streamRef = nil
    }
}
