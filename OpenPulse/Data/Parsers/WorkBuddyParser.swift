import Foundation
import CryptoKit

/// Local-only usage summary aggregated strictly from WorkBuddy / CodeBuddy JSONL session files.
/// Never reads authentication files and never issues network requests.
struct WorkBuddyLocalUsageSummary: Equatable, Sendable {
    let sessionCount: Int
    let totalTokens: Int
    let todayTokens: Int
    let totalCredits: Double
    let todayCredits: Double
    let monthCredits: Double
    let lastActivityAt: Date?

    var hasData: Bool {
        sessionCount > 0 || totalTokens > 0 || totalCredits > 0
    }
}

/// Pure local parser for WorkBuddy / WorkBuddy AI / CodeBuddy Code session logs (`projects/**/*.jsonl`).
///
/// Safety design:
/// - Zero network requests (never contacts Tencent billing or chat endpoints).
/// - Zero credential reads (never touches `CodeBuddyExtension/Data/Public/auth/*.info`).
/// - Read-only streaming JSONL scan via `JSONLReader.forEachLine`.
actor WorkBuddyParser {
    static let defaultWorkBuddyProjectsDir: URL = .homeDirectory.appending(path: ".workbuddy/projects")
    static let defaultWorkBuddyAIProjectsDir: URL = .homeDirectory.appending(path: ".workbuddy-ai/projects")
    static let defaultCodeBuddyProjectsDir: URL = .homeDirectory.appending(path: ".codebuddy/projects")

    static let defaultProjectRoots: [URL] = [
        defaultWorkBuddyProjectsDir,
        defaultWorkBuddyAIProjectsDir,
        defaultCodeBuddyProjectsDir,
    ]

    private let projectRoots: [URL]
    private let usesRegistry: Bool

    init(projectRoots: [URL]? = nil) {
        if let projectRoots {
            self.projectRoots = projectRoots
            self.usesRegistry = false
        } else {
            self.projectRoots = Self.defaultProjectRoots
            self.usesRegistry = true
        }
    }

    // MARK: - Public parsing API

    func parseSessions(since cutoff: Date? = nil) async throws -> [ToolSession] {
        parseAll(since: cutoff).sessions
    }

    func parseSessionsAndSummary(since cutoff: Date? = nil, now: Date = Date()) async throws -> (sessions: [ToolSession], summary: WorkBuddyLocalUsageSummary) {
        let parsed = parseAll(since: cutoff)
        // For the summary (totals, today, month), if an incremental cutoff was supplied,
        // compute summary across all sessions on disk only when cutoff is nil.
        let summarySource = cutoff == nil ? parsed : parseAll(since: nil)
        let summary = Self.buildSummary(from: summarySource.entries, now: now)
        return (parsed.sessions, summary)
    }

    func parseLocalSummary(now: Date = Date()) async -> WorkBuddyLocalUsageSummary {
        let parsed = parseAll(since: nil)
        return Self.buildSummary(from: parsed.entries, now: now)
    }

    // MARK: - Private scanning & merging

    private struct ParsedSessionEntry {
        let session: ToolSession
        let totalCredits: Double
        let creditsByDay: [Date: Double]
        let tokensByDay: [Date: Int]
    }

    private struct ParseResult {
        let sessions: [ToolSession]
        let entries: [ParsedSessionEntry]
    }

    private struct DiscoveredSessionFiles {
        let sessionKey: String
        var mainFile: URL?
        var subagentFiles: [URL] = []
        var latestModDate: Date?
    }

    private func resolvedProjectRoots() -> [URL] {
        let rawRoots: [URL]
        if usesRegistry {
            let allWB = SessionSourceRegistry.shared.allEntries().filter { $0.format == .workbuddyProjects }
            if allWB.isEmpty {
                // First run after upgrading an existing cached registry before rediscoverIfStale completes.
                rawRoots = Self.defaultProjectRoots
            } else {
                rawRoots = allWB.filter(\.isEnabled).map(\.url)
            }
        } else {
            rawRoots = projectRoots
        }
        let fm = FileManager.default
        var seenCanonical = Set<String>()
        var result: [URL] = []
        for root in rawRoots {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let canonical = root.resolvingSymlinksInPath().standardizedFileURL.path
            if seenCanonical.insert(canonical).inserted {
                result.append(root)
            }
        }
        return result
    }

    private func parseAll(since cutoff: Date?) -> ParseResult {
        let roots = resolvedProjectRoots()
        guard !roots.isEmpty else { return ParseResult(sessions: [], entries: []) }

        let fm = FileManager.default
        var groups: [String: DiscoveredSessionFiles] = [:]

        for root in roots {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "jsonl" else { continue }
                let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey])
                guard values?.isRegularFile == true else { continue }

                let parentDir = fileURL.deletingLastPathComponent()
                let isSubagent = parentDir.lastPathComponent == "subagents"
                let sessionKey: String
                if isSubagent {
                    sessionKey = parentDir.deletingLastPathComponent().lastPathComponent
                } else {
                    sessionKey = fileURL.deletingPathExtension().lastPathComponent
                }
                guard !sessionKey.isEmpty else { continue }

                var group = groups[sessionKey] ?? DiscoveredSessionFiles(sessionKey: sessionKey)
                if isSubagent {
                    group.subagentFiles.append(fileURL)
                } else if group.mainFile == nil {
                    group.mainFile = fileURL
                }
                if let mod = values?.contentModificationDate {
                    if let existing = group.latestModDate {
                        if mod > existing { group.latestModDate = mod }
                    } else {
                        group.latestModDate = mod
                    }
                }
                groups[sessionKey] = group
            }
        }

        var entriesByID: [UUID: ParsedSessionEntry] = [:]

        for group in groups.values {
            if let cutoff, let latestMod = group.latestModDate, latestMod < cutoff {
                continue
            }
            guard let entry = parseSessionGroup(group) else { continue }
            if let existing = entriesByID[entry.session.id] {
                if entry.session.totalTokens > existing.session.totalTokens
                    || (entry.session.totalTokens == existing.session.totalTokens
                        && (entry.session.endedAt ?? entry.session.startedAt) > (existing.session.endedAt ?? existing.session.startedAt)) {
                    entriesByID[entry.session.id] = entry
                }
            } else {
                entriesByID[entry.session.id] = entry
            }
        }

        let sortedEntries = entriesByID.values.sorted { $0.session.startedAt < $1.session.startedAt }
        return ParseResult(sessions: sortedEntries.map(\.session), entries: sortedEntries)
    }

    private struct TurnUsage {
        var input: Int
        var output: Int
        var cacheRead: Int
        var cacheWrite: Int
        var credits: Double
        var day: Date?
    }

    private func parseSessionGroup(_ group: DiscoveredSessionFiles) -> ParsedSessionEntry? {
        let decoder = JSONDecoder()
        let calendar = Calendar.current

        var firstTimestamp: Date?
        var lastTimestamp: Date?
        var rawSessionID: String?
        var cwd = ""
        var model = ""
        var customTitle = ""
        var aiTitle = ""
        var firstUserPrompt = ""
        var turnUsage: [String: TurnUsage] = [:]
        var syntheticTurnIndex = 0

        func consumeFile(_ url: URL, isMain: Bool) {
            let fileKey = url.lastPathComponent
            JSONLReader.forEachLine(of: url) { lineData, _ in
                guard !lineData.isEmpty,
                      let record = try? decoder.decode(WorkBuddyRecord.self, from: lineData) else { return }

                let lineDate = record.timestamp?.date
                if let lineDate {
                    if let first = firstTimestamp {
                        if lineDate < first { firstTimestamp = lineDate }
                    } else {
                        firstTimestamp = lineDate
                    }
                    if let last = lastTimestamp {
                        if lineDate > last { lastTimestamp = lineDate }
                    } else {
                        lastTimestamp = lineDate
                    }
                }

                if rawSessionID == nil, let sid = record.sessionId, !sid.isEmpty {
                    rawSessionID = sid
                }
                if cwd.isEmpty, let c = record.cwd, !c.isEmpty {
                    cwd = c
                }

                if isMain {
                    switch record.type {
                    case "custom-title":
                        if let t = record.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                            customTitle = Self.cleanTitle(t)
                        }
                    case "ai-title":
                        if let t = record.aiTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                            aiTitle = Self.cleanTitle(t)
                        }
                    case "message":
                        if record.role == "user", firstUserPrompt.isEmpty,
                           let prompt = record.content?.extractedText {
                            let cleaned = Self.cleanTitle(prompt)
                            if !cleaned.isEmpty {
                                firstUserPrompt = cleaned
                            }
                        }
                    default:
                        break
                    }
                }

                guard let pd = record.providerData else { return }

                if let mdl = pd.resolvedModel, !mdl.isEmpty {
                    model = mdl
                }

                let extracted = pd.extractUsage()
                guard extracted.hasAnyMetrics else { return }

                let turnKey: String
                if let msgID = pd.messageId, !msgID.isEmpty {
                    turnKey = "\(fileKey):\(msgID)"
                } else {
                    syntheticTurnIndex += 1
                    turnKey = "\(fileKey):#\(syntheticTurnIndex)"
                }

                let previous = turnUsage[turnKey]
                let day = lineDate.map { calendar.startOfDay(for: $0) } ?? previous?.day
                turnUsage[turnKey] = TurnUsage(
                    input: extracted.hasTokens ? extracted.input : (previous?.input ?? 0),
                    output: extracted.hasTokens ? extracted.output : (previous?.output ?? 0),
                    cacheRead: extracted.hasTokens ? extracted.cacheRead : (previous?.cacheRead ?? 0),
                    cacheWrite: extracted.hasTokens ? extracted.cacheWrite : (previous?.cacheWrite ?? 0),
                    credits: extracted.credits ?? (previous?.credits ?? 0),
                    day: day
                )
            }
        }

        if let mainFile = group.mainFile {
            consumeFile(mainFile, isMain: true)
            if cwd.isEmpty {
                cwd = readMetaCwd(nextTo: mainFile) ?? ""
            }
        }
        for subFile in group.subagentFiles.sorted(by: { $0.path < $1.path }) {
            consumeFile(subFile, isMain: false)
        }

        var totalInput = 0
        var totalOutput = 0
        var totalCacheRead = 0
        var totalCacheWrite = 0
        var totalCredits = 0.0
        var creditsByDay: [Date: Double] = [:]
        var tokensByDay: [Date: Int] = [:]

        let fallbackDay = (firstTimestamp ?? group.latestModDate).map { calendar.startOfDay(for: $0) }

        for usage in turnUsage.values {
            totalInput += usage.input
            totalOutput += usage.output
            totalCacheRead += usage.cacheRead
            totalCacheWrite += usage.cacheWrite
            totalCredits += usage.credits
            if let day = usage.day ?? fallbackDay {
                if usage.credits > 0 {
                    creditsByDay[day, default: 0] += usage.credits
                }
                let tokens = usage.input + usage.output
                if tokens > 0 {
                    tokensByDay[day, default: 0] += tokens
                }
            }
        }

        guard let startDate = firstTimestamp ?? group.latestModDate else { return nil }
        guard totalInput + totalOutput + totalCacheRead + totalCacheWrite > 0 || totalCredits > 0 else { return nil }

        let canonicalKey = (rawSessionID?.isEmpty == false ? rawSessionID! : group.sessionKey)
        let sessionUUID = Self.deterministicUUID(for: canonicalKey)
        let finalTitle = [customTitle, aiTitle, firstUserPrompt].first { !$0.isEmpty } ?? ""

        let session = ToolSession(
            id: sessionUUID,
            tool: .workbuddy,
            startedAt: startDate,
            endedAt: lastTimestamp,
            inputTokens: totalInput,
            outputTokens: totalOutput,
            cacheReadTokens: totalCacheRead,
            cacheWriteTokens: totalCacheWrite,
            taskDescription: finalTitle,
            model: model,
            cwd: cwd
        )
        return ParsedSessionEntry(
            session: session,
            totalCredits: totalCredits,
            creditsByDay: creditsByDay,
            tokensByDay: tokensByDay
        )
    }

    private func readMetaCwd(nextTo jsonlURL: URL) -> String? {
        let metaURL = jsonlURL.deletingPathExtension().appendingPathExtension("meta.json")
        guard let data = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(WorkBuddySidecarMeta.self, from: data),
              let cwd = meta.cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cwd.isEmpty else {
            return nil
        }
        return cwd
    }

    private static func buildSummary(from entries: [ParsedSessionEntry], now: Date) -> WorkBuddyLocalUsageSummary {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: now)
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? todayStart

        var totalTokens = 0
        var todayTokens = 0
        var totalCredits = 0.0
        var todayCredits = 0.0
        var monthCredits = 0.0
        var lastActivityAt: Date?

        for entry in entries {
            totalTokens += entry.session.totalTokens
            totalCredits += entry.totalCredits
            let activity = entry.session.endedAt ?? entry.session.startedAt
            if let existing = lastActivityAt {
                if activity > existing { lastActivityAt = activity }
            } else {
                lastActivityAt = activity
            }
            for (day, tokens) in entry.tokensByDay where day == todayStart {
                todayTokens += tokens
            }
            for (day, credits) in entry.creditsByDay {
                if day == todayStart { todayCredits += credits }
                if day >= monthStart { monthCredits += credits }
            }
        }

        return WorkBuddyLocalUsageSummary(
            sessionCount: entries.count,
            totalTokens: totalTokens,
            todayTokens: todayTokens,
            totalCredits: totalCredits,
            todayCredits: todayCredits,
            monthCredits: monthCredits,
            lastActivityAt: lastActivityAt
        )
    }

    static func deterministicUUID(for rawID: String) -> UUID {
        if let uuid = UUID(uuidString: rawID) {
            return uuid
        }
        let digest = SHA256.hash(data: Data("workbuddy:\(rawID)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func cleanTitle(_ raw: String) -> String {
        var cleaned = raw
        for tag in ["ide_opened_file", "ide_selection", "system-reminder", "command-name", "command-message", "command-args"] {
            while let s = cleaned.range(of: "<\(tag)>", options: .caseInsensitive),
                  let e = cleaned.range(of: "</\(tag)>", options: .caseInsensitive, range: s.upperBound..<cleaned.endIndex) {
                cleaned.removeSubrange(s.lowerBound..<e.upperBound)
            }
        }
        let singleLine = cleaned
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(singleLine.prefix(200))
    }
}

// MARK: - JSONL Models

private struct WorkBuddySidecarMeta: Decodable {
    let cwd: String?
}

private struct WorkBuddyRecord: Decodable {
    let type: String?
    let role: String?
    let sessionId: String?
    let cwd: String?
    let aiTitle: String?
    let customTitle: String?
    let timestamp: WorkBuddyTimestamp?
    let content: WorkBuddyContent?
    let providerData: WorkBuddyProviderData?
}

private enum WorkBuddyTimestamp: Decodable {
    case epoch(Double)
    case iso(String)

    private static let isoWithFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoPlain = Date.ISO8601FormatStyle()

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let num = try? container.decode(Double.self) {
            self = .epoch(num)
        } else if let str = try? container.decode(String.self) {
            self = .iso(str)
        } else {
            throw DecodingError.typeMismatch(
                WorkBuddyTimestamp.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected number or ISO string")
            )
        }
    }

    var date: Date? {
        switch self {
        case .epoch(let raw):
            guard raw > 0 else { return nil }
            // Epoch milliseconds (> 1e11) vs seconds
            let seconds = raw > 100_000_000_000 ? raw / 1000.0 : raw
            return Date(timeIntervalSince1970: seconds)
        case .iso(let str):
            if let d = try? Self.isoWithFraction.parse(str) { return d }
            return try? Self.isoPlain.parse(str)
        }
    }
}

private enum WorkBuddyContent: Decodable {
    case string(String)
    case parts([Part])

    struct Part: Decodable {
        let type: String?
        let text: String?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) {
            self = .string(str)
        } else if let arr = try? container.decode([Part].self) {
            self = .parts(arr)
        } else {
            self = .string("")
        }
    }

    var extractedText: String? {
        switch self {
        case .string(let s):
            return s.isEmpty ? nil : s
        case .parts(let parts):
            let joined = parts.compactMap(\.text).joined(separator: " ")
            return joined.isEmpty ? nil : joined
        }
    }
}

private struct WorkBuddyProviderData: Decodable {
    let messageId: String?
    let model: String?
    let requestModelId: String?
    let requestModelName: String?
    let credit: Double?
    let usage: WorkBuddyUsagePayload?
    let rawUsage: WorkBuddyUsagePayload?
    let billingUsage: WorkBuddyUsagePayload?

    var resolvedModel: String? {
        for candidate in [model, requestModelId, requestModelName] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    struct ExtractedMetrics {
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheWrite: Int
        let credits: Double?
        let hasTokens: Bool

        var hasAnyMetrics: Bool {
            hasTokens || (credits != nil && (credits ?? 0) >= 0)
        }
    }

    func extractUsage() -> ExtractedMetrics {
        let creditValue = billingUsage?.credit ?? rawUsage?.credit ?? usage?.credit ?? credit
        let validCredit = creditValue.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }

        let primary = usage ?? rawUsage ?? billingUsage
        guard primary != nil else {
            return ExtractedMetrics(input: 0, output: 0, cacheRead: 0, cacheWrite: 0, credits: validCredit, hasTokens: false)
        }

        let rawInput = usage?.resolvedInput ?? rawUsage?.resolvedInput ?? billingUsage?.resolvedInput ?? 0
        let output = usage?.resolvedOutput ?? rawUsage?.resolvedOutput ?? billingUsage?.resolvedOutput ?? 0
        let cacheRead = max(
            rawUsage?.resolvedCacheRead ?? 0,
            billingUsage?.resolvedCacheRead ?? 0,
            usage?.resolvedCacheRead ?? 0
        )
        let cacheWrite = max(
            rawUsage?.resolvedCacheWrite ?? 0,
            billingUsage?.resolvedCacheWrite ?? 0,
            usage?.resolvedCacheWrite ?? 0
        )
        let uncachedInput = max(0, rawInput - cacheRead - cacheWrite)
        let hasTokens = rawInput > 0 || output > 0 || cacheRead > 0 || cacheWrite > 0
        return ExtractedMetrics(
            input: uncachedInput,
            output: output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            credits: validCredit,
            hasTokens: hasTokens
        )
    }
}

private struct WorkBuddyUsagePayload: Decodable {
    let inputTokens: Int?
    let outputTokens: Int?
    let inputTokensDetails: WorkBuddyTokenDetails?
    let cacheCreationTokens: Int?

    let input_tokens: Int?
    let output_tokens: Int?
    let input_tokens_details: WorkBuddyTokenDetails?
    let cache_creation_input_tokens: Int?
    let cache_read_input_tokens: Int?
    let cached_tokens: Int?

    let prompt_tokens: Int?
    let completion_tokens: Int?
    let prompt_tokens_details: WorkBuddyTokenDetails?
    let prompt_cache_hit_tokens: Int?
    let prompt_cache_write_tokens: Int?

    let credit: Double?

    var resolvedInput: Int? {
        inputTokens ?? input_tokens ?? prompt_tokens
    }

    var resolvedOutput: Int? {
        outputTokens ?? output_tokens ?? completion_tokens
    }

    var resolvedCacheRead: Int {
        if let direct = cache_read_input_tokens ?? cached_tokens ?? prompt_cache_hit_tokens, direct > 0 {
            return direct
        }
        let detailSum = (inputTokensDetails?.cachedTokens ?? 0)
            + (input_tokens_details?.cachedTokens ?? 0)
            + (prompt_tokens_details?.cachedTokens ?? 0)
        return detailSum
    }

    var resolvedCacheWrite: Int {
        cacheCreationTokens ?? cache_creation_input_tokens ?? prompt_cache_write_tokens ?? 0
    }
}

private struct WorkBuddyTokenDetails: Decodable {
    let cachedTokens: Int

    private struct Entry: Decodable {
        let cached_tokens: Int?
        let cachedTokens: Int?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let entries = try? container.decode([Entry].self) {
            cachedTokens = entries.reduce(0) { $0 + ($1.cached_tokens ?? $1.cachedTokens ?? 0) }
        } else if let single = try? container.decode(Entry.self) {
            cachedTokens = single.cached_tokens ?? single.cachedTokens ?? 0
        } else {
            cachedTokens = 0
        }
    }
}

// MARK: - Conservative Read-Only Cloud Quota Snapshot & Client

struct WorkBuddyCreditGroup: Codable, Equatable, Identifiable, Sendable {
    let kind: String
    let name: String
    let total: Double
    let remaining: Double
    let used: Double
    let frozen: Double
    let unit: String

    var id: String { kind }

    var isExclusive: Bool {
        kind.lowercased() == "model_exclusive"
    }

    var remainingFraction: Double? {
        guard total > 0 else { return nil }
        return min(1.0, max(0.0, remaining / total))
    }

    var remainingPercent: Int? {
        remainingFraction.map { Int(($0 * 100).rounded()) }
    }

    var displayName: String {
        switch kind.lowercased() {
        case "plan_base":       return String(localized: "套餐基础")
        case "plan_bonus":      return String(localized: "套餐赠送")
        case "addon":           return String(localized: "加量包")
        case "benefit":         return String(localized: "权益积分")
        case "model_exclusive": return String(localized: "专属模型")
        default:
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? kind : trimmed
        }
    }
}

struct WorkBuddyQuotaSnapshot: Codable, Equatable, Sendable {
    let totalCredits: Double
    let subscriptionPackageCode: String?
    let subscriptionPackageName: String?
    let isPaidUser: Bool
    let creditGroups: [WorkBuddyCreditGroup]
    let resetAt: Date?
    let fetchedAt: Date
    let accountLabel: String?

    /// General credit groups (plan_base + plan_bonus + addon + benefit, excluding model_exclusive).
    var generalGroups: [WorkBuddyCreditGroup] {
        let nonExclusive = creditGroups.filter { !$0.isExclusive && $0.total > 0 }
        if !nonExclusive.isEmpty { return nonExclusive }
        return creditGroups.filter { $0.total > 0 }
    }

    var visibleGroups: [WorkBuddyCreditGroup] {
        creditGroups.filter { $0.total > 0 || $0.remaining > 0 || $0.used > 0 }
    }

    var generalTotalCredits: Double {
        let sum = generalGroups.reduce(0.0) { $0 + $1.total }
        return sum > 0 ? sum : totalCredits
    }

    var generalRemainingCredits: Double {
        let groups = generalGroups
        guard !groups.isEmpty else { return totalCredits }
        return groups.reduce(0.0) { $0 + $1.remaining }
    }

    var remainingFraction: Double? {
        let total = generalTotalCredits
        guard total > 0 else { return nil }
        return min(1.0, max(0.0, generalRemainingCredits / total))
    }

    var remainingPercent: Int? {
        remainingFraction.map { Int(($0 * 100).rounded()) }
    }

    var planDisplayName: String? {
        if let name = subscriptionPackageName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let code = subscriptionPackageCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            return code
        }
        return isPaidUser ? "Pro" : "Free"
    }

    static func formatCredits(_ value: Double) -> String {
        if value <= 0 { return "0" }
        if value >= 100 || abs(value.rounded() - value) < 0.01 {
            return String(format: "%.0f", value)
        }
        return String(format: "%.2f", value)
    }

    func toToolQuota() -> ToolQuota {
        let remainingInt = Int(generalRemainingCredits.rounded())
        let totalInt = Int(generalTotalCredits.rounded())
        return ToolQuota(
            id: Tool.workbuddy.rawValue,
            tool: .workbuddy,
            accountKey: nil,
            accountLabel: accountLabel,
            remaining: totalInt > 0 ? remainingInt : nil,
            total: totalInt > 0 ? totalInt : nil,
            unit: .credits,
            resetAt: resetAt,
            updatedAt: fetchedAt,
            raw: self
        )
    }
}

enum WorkBuddyQuotaError: Error, LocalizedError {
    case noLocalAuthFile
    case encryptedAuthFile
    case tokenExpired
    case accountRestricted
    case apiFailed(String)

    var errorDescription: String? {
        switch self {
        case .noLocalAuthFile:
            String(localized: "未在本地找到 WorkBuddy / CodeBuddy 登录态文件")
        case .encryptedAuthFile:
            String(localized: "本地 WorkBuddy 登录态已加密（5.6+），无法读取")
        case .tokenExpired:
            String(localized: "本地登录态已过期，请先在 WorkBuddy / CodeBuddy 客户端中激活以自动刷新")
        case .accountRestricted:
            String(localized: "账号触发异常风控限制，已停止请求")
        case .apiFailed(let detail):
            String(localized: "WorkBuddy 额度查询失败：\(detail)")
        }
    }
}

/// Conservative read-only WorkBuddy / CodeBuddy billing quota client.
///
/// Safety guarantees:
/// - Strictly read-only: NEVER writes to local auth files and NEVER invokes `/v2/auth/token/refresh`
///   (WorkBuddy uses rotating refresh tokens; refreshing from a third-party process invalidates
///   the official client's session).
/// - Aligns headers with WorkBuddy desktop (`WorkBuddy/5.13.2`, `X-Product: SaaS`, `X-IDE-Type: WorkBuddy`).
/// - Designed to run on explicit user manual refresh only (default poll interval = 0).
actor WorkBuddyQuotaClient {
    static let defaultAuthDir: URL = .homeDirectory
        .appending(path: "Library/Application Support/CodeBuddyExtension/Data/Public/auth")

    static let defaultClientUserAgent = "WorkBuddy/5.13.2"
    static let defaultChinaEndpoint = "https://copilot.tencent.com"
    static let defaultOverseaEndpoint = "https://www.workbuddy.ai"

    private static let candidateAuthFiles = [
        "workbuddy-desktop.info",
        "Tencent-Cloud.coding-copilot.info",
        "workbuddy-desktop-ai.info",
    ]

    private let session: URLSession
    private let authDir: URL

    init(session: URLSession = .shared, authDir: URL = WorkBuddyQuotaClient.defaultAuthDir) {
        self.session = session
        self.authDir = authDir
    }

    func fetchQuota() async throws -> WorkBuddyQuotaSnapshot {
        let creds = try readLocalCredentials()
        let summaryData = try await postBilling(path: "/billing/meter/get-user-resource-summary", creds: creds)
        let summaryEnvelope = try decodeSummaryResponse(from: summaryData)

        // Best-effort fetch of resource packages to obtain CycleEndTime (reset date).
        // If this secondary read fails, still return the summary credits cleanly.
        let resetAt: Date?
        if let resourceData = try? await postBilling(path: "/v2/billing/meter/get-user-resource", creds: creds) {
            resetAt = Self.extractEarliestActiveCycleEndTime(from: resourceData, isOversea: creds.isOversea)
        } else {
            resetAt = nil
        }

        let groups = (summaryEnvelope.creditGroups ?? []).map { g in
            WorkBuddyCreditGroup(
                kind: g.kind ?? "unknown",
                name: g.name ?? "",
                total: g.cycleTotalCapacity?.value ?? 0,
                remaining: g.cycleRemainCapacity?.value ?? 0,
                used: g.cycleUsedCapacity?.value ?? 0,
                frozen: g.cycleFrozenCapacity?.value ?? 0,
                unit: g.capacityUnit ?? "credits"
            )
        }

        return WorkBuddyQuotaSnapshot(
            totalCredits: summaryEnvelope.totalCredits?.value ?? 0,
            subscriptionPackageCode: summaryEnvelope.subscriptionPackageCode,
            subscriptionPackageName: summaryEnvelope.subscriptionPackageName,
            isPaidUser: summaryEnvelope.isPaidUser ?? false,
            creditGroups: groups,
            resetAt: resetAt,
            fetchedAt: Date(),
            accountLabel: creds.accountLabel
        )
    }

    // MARK: - Read-only local credentials (never refreshes, never modifies disk)

    struct LocalCredentials: Sendable {
        let accessToken: String
        let uid: String
        let domain: String
        let endpoint: String
        let isOversea: Bool
        let enterpriseId: String?
        let accountLabel: String?
    }

    func readLocalCredentials() throws -> LocalCredentials {
        let fm = FileManager.default
        guard fm.fileExists(atPath: authDir.path) else {
            throw WorkBuddyQuotaError.noLocalAuthFile
        }

        let candidates: [(url: URL, modDate: Date)] = Self.candidateAuthFiles.compactMap { name in
            let url = authDir.appending(path: name)
            guard fm.fileExists(atPath: url.path) else { return nil }
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            return (url, mod)
        }.sorted { $0.modDate > $1.modDate }

        guard !candidates.isEmpty else {
            throw WorkBuddyQuotaError.noLocalAuthFile
        }

        var sawEncrypted = false
        for candidate in candidates {
            guard let data = try? Data(contentsOf: candidate.url),
                  let stored = try? JSONDecoder().decode(StoredAuthFile.self, from: data) else {
                continue
            }
            if stored.auth?.accessToken?.isEncrypted == true {
                sawEncrypted = true
                continue
            }
            guard let token = stored.auth?.accessToken?.stringValue, !token.isEmpty,
                  let uid = stored.account?.uid, !uid.isEmpty else {
                continue
            }

            let rawDomain = stored.auth?.domain?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let isOversea = candidate.url.lastPathComponent.contains("-ai.")
                || rawDomain.lowercased().contains("workbuddy.ai")
                || rawDomain.lowercased().contains("codebuddy.ai")
            let domain = rawDomain.isEmpty ? (isOversea ? "www.workbuddy.ai" : "www.codebuddy.cn") : rawDomain
            let endpoint = Self.resolveEndpoint(domain: domain, isOversea: isOversea)
            let enterpriseId = stored.account?.enterpriseId?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = [stored.account?.nickname?.stringValue, stored.account?.uid]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }

            return LocalCredentials(
                accessToken: token,
                uid: uid,
                domain: domain,
                endpoint: endpoint,
                isOversea: isOversea,
                enterpriseId: (enterpriseId?.isEmpty == false ? enterpriseId : nil),
                accountLabel: label
            )
        }

        if sawEncrypted {
            throw WorkBuddyQuotaError.encryptedAuthFile
        }
        throw WorkBuddyQuotaError.noLocalAuthFile
    }

    private static func resolveEndpoint(domain: String, isOversea: Bool) -> String {
        let lower = domain.lowercased()
        if lower.hasSuffix(".sso.copilot.tencent.com") && lower != "tencent.sso.copilot.tencent.com" {
            return "https://\(domain)"
        }
        if lower.hasSuffix(".copilot.qq.com") || lower.hasSuffix(".sso.codebuddy.cn") {
            return "https://\(domain)"
        }
        return isOversea ? defaultOverseaEndpoint : defaultChinaEndpoint
    }

    // MARK: - HTTP request

    private func postBilling(path: String, creds: LocalCredentials) async throws -> Data {
        guard let url = URL(string: creds.endpoint + path) else {
            throw WorkBuddyQuotaError.apiFailed("Invalid endpoint")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(Self.defaultClientUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(creds.uid, forHTTPHeaderField: "X-User-Id")
        request.setValue(creds.uid, forHTTPHeaderField: "X-Account-Uid")
        request.setValue(creds.domain, forHTTPHeaderField: "X-Domain")
        request.setValue("SaaS", forHTTPHeaderField: "X-Product")
        request.setValue("WorkBuddy", forHTTPHeaderField: "X-IDE-Type")
        request.setValue(creds.isOversea ? "en" : "zh", forHTTPHeaderField: "Accept-Language")
        if let enterpriseId = creds.enterpriseId {
            request.setValue(enterpriseId, forHTTPHeaderField: "X-Enterprise-Id")
            request.setValue(enterpriseId, forHTTPHeaderField: "X-Tenant-Id")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw WorkBuddyQuotaError.apiFailed("Invalid HTTP response")
        }
        if http.statusCode == 401 {
            throw WorkBuddyQuotaError.tokenExpired
        }
        if Self.isRestrictedResponse(statusCode: http.statusCode, body: data) {
            throw WorkBuddyQuotaError.accountRestricted
        }
        guard (200..<300).contains(http.statusCode) else {
            throw WorkBuddyQuotaError.apiFailed("HTTP \(http.statusCode)")
        }
        return data
    }

    // MARK: - Response decoding (exposed internal for unit tests)

    static func decodeSummarySnapshot(
        summaryData: Data,
        resourceData: Data? = nil,
        isOversea: Bool = false,
        accountLabel: String? = nil,
        now: Date = Date()
    ) throws -> WorkBuddyQuotaSnapshot {
        let envelope = try JSONDecoder().decode(SummaryEnvelope.self, from: summaryData)
        if let code = envelope.code, code != 0 {
            if code == 11140 { throw WorkBuddyQuotaError.accountRestricted }
            throw WorkBuddyQuotaError.apiFailed(envelope.msg ?? "code \(code)")
        }
        guard let payload = envelope.data else {
            throw WorkBuddyQuotaError.apiFailed("Empty billing summary")
        }
        let groups = (payload.creditGroups ?? []).map { g in
            WorkBuddyCreditGroup(
                kind: g.kind ?? "unknown",
                name: g.name ?? "",
                total: g.cycleTotalCapacity?.value ?? 0,
                remaining: g.cycleRemainCapacity?.value ?? 0,
                used: g.cycleUsedCapacity?.value ?? 0,
                frozen: g.cycleFrozenCapacity?.value ?? 0,
                unit: g.capacityUnit ?? "credits"
            )
        }
        let resetAt = resourceData.flatMap {
            extractEarliestActiveCycleEndTime(from: $0, isOversea: isOversea, now: now)
        }
        return WorkBuddyQuotaSnapshot(
            totalCredits: payload.totalCredits?.value ?? 0,
            subscriptionPackageCode: payload.subscriptionPackageCode,
            subscriptionPackageName: payload.subscriptionPackageName,
            isPaidUser: payload.isPaidUser ?? false,
            creditGroups: groups,
            resetAt: resetAt,
            fetchedAt: now,
            accountLabel: accountLabel
        )
    }

    private func decodeSummaryResponse(from data: Data) throws -> SummaryPayload {
        let envelope = try JSONDecoder().decode(SummaryEnvelope.self, from: data)
        if let code = envelope.code, code != 0 {
            if code == 11140 { throw WorkBuddyQuotaError.accountRestricted }
            throw WorkBuddyQuotaError.apiFailed(envelope.msg ?? "code \(code)")
        }
        guard let payload = envelope.data else {
            throw WorkBuddyQuotaError.apiFailed("Empty billing summary")
        }
        return payload
    }

    static func extractEarliestActiveCycleEndTime(
        from data: Data,
        isOversea: Bool = false,
        now: Date = Date()
    ) -> Date? {
        guard let envelope = try? JSONDecoder().decode(ResourceEnvelope.self, from: data),
              (envelope.code ?? 0) == 0,
              let accounts = envelope.data?.response?.data?.accounts else {
            return nil
        }
        let tz = isOversea ? TimeZone(secondsFromGMT: 0) : TimeZone(identifier: "Asia/Shanghai")
        let futureDates = accounts.compactMap { acct -> Date? in
            // Status 0 = active package; skip expired/inactive packages.
            if let status = acct.status, status != 0 { return nil }
            let size = acct.cycleCapacitySize ?? acct.capacitySize ?? 0
            guard size > 0 else { return nil }
            guard let raw = acct.cycleEndTime, !raw.isEmpty,
                  let date = parseBillingDate(raw, timeZone: tz),
                  date > now else {
                return nil
            }
            return date
        }
        return futureDates.min()
    }

    static func parseBillingDate(_ raw: String, timeZone: TimeZone?) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = timeZone ?? TimeZone(identifier: "Asia/Shanghai")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        if let d = df.date(from: trimmed) { return d }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: trimmed) { return d }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: trimmed)
    }

    private static func isRestrictedResponse(statusCode: Int, body: Data) -> Bool {
        guard statusCode >= 400 else { return false }
        if let text = String(data: body, encoding: .utf8) {
            if text.contains("11140")
                || text.localizedCaseInsensitiveContains("restricted due to unusual activity")
                || text.contains("账号存在异常行为") {
                return true
            }
        }
        return false
    }

    // MARK: - Wire DTOs

    private struct StoredAuthFile: Decodable {
        let account: StoredAccount?
        let auth: StoredAuth?

        struct StoredAccount: Decodable {
            let uid: String?
            let nickname: PlainOrEncryptedString?
            let enterpriseId: String?
        }

        struct StoredAuth: Decodable {
            let accessToken: PlainOrEncryptedString?
            let domain: String?
        }
    }

    private enum PlainOrEncryptedString: Decodable {
        case plain(String)
        case encrypted

        var stringValue: String? {
            if case .plain(let s) = self { return s }
            return nil
        }

        var isEncrypted: Bool {
            if case .encrypted = self { return true }
            return false
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let s = try? container.decode(String.self) {
                self = .plain(s)
            } else {
                self = .encrypted
            }
        }
    }

    private struct FlexibleDouble: Decodable {
        let value: Double

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let d = try? container.decode(Double.self) {
                value = d.isFinite ? d : 0
            } else if let s = try? container.decode(String.self),
                      let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)),
                      d.isFinite {
                value = d
            } else {
                value = 0
            }
        }
    }

    private struct SummaryEnvelope: Decodable {
        let code: Int?
        let msg: String?
        let data: SummaryPayload?
    }

    private struct SummaryPayload: Decodable {
        let totalCredits: FlexibleDouble?
        let subscriptionPackageCode: String?
        let subscriptionPackageName: String?
        let isPaidUser: Bool?
        let creditGroups: [CreditGroupDTO]?

        enum CodingKeys: String, CodingKey {
            case totalCredits = "TotalCredits"
            case subscriptionPackageCode = "SubscriptionPackageCode"
            case subscriptionPackageName = "SubscriptionPackageName"
            case isPaidUser = "IsPaidUser"
            case creditGroups = "CreditGroups"
        }
    }

    private struct CreditGroupDTO: Decodable {
        let kind: String?
        let name: String?
        let cycleTotalCapacity: FlexibleDouble?
        let cycleRemainCapacity: FlexibleDouble?
        let cycleUsedCapacity: FlexibleDouble?
        let cycleFrozenCapacity: FlexibleDouble?
        let capacityUnit: String?

        enum CodingKeys: String, CodingKey {
            case kind = "Kind"
            case name = "Name"
            case cycleTotalCapacity = "CycleTotalCapacity"
            case cycleRemainCapacity = "CycleRemainCapacity"
            case cycleUsedCapacity = "CycleUsedCapacity"
            case cycleFrozenCapacity = "CycleFrozenCapacity"
            case capacityUnit = "CapacityUnit"
        }
    }

    private struct ResourceEnvelope: Decodable {
        let code: Int?
        let data: ResourceOuter?
    }

    private struct ResourceOuter: Decodable {
        let response: ResourceResponse?

        enum CodingKeys: String, CodingKey {
            case response = "Response"
        }
    }

    private struct ResourceResponse: Decodable {
        let data: ResourceData?

        enum CodingKeys: String, CodingKey {
            case data = "Data"
        }
    }

    private struct ResourceData: Decodable {
        let accounts: [ResourceAccount]?

        enum CodingKeys: String, CodingKey {
            case accounts = "Accounts"
        }
    }

    private struct ResourceAccount: Decodable {
        let status: Int?
        let cycleEndTime: String?
        let cycleCapacitySize: Int?
        let capacitySize: Int?

        enum CodingKeys: String, CodingKey {
            case status = "Status"
            case cycleEndTime = "CycleEndTime"
            case cycleCapacitySize = "CycleCapacitySize"
            case capacitySize = "CapacitySize"
        }
    }
}
