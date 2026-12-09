import Foundation
import CryptoKit
import SQLite3

/// OAuth credentials belonging to the Antigravity CLI application itself — not personal credentials.
/// Extracted from the open-source Antigravity/Quotio CLI tool source code.
/// Source: https://github.com/nguyenphutrong/quotio
enum AntigravityOAuth {
    static let clientId = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    static let clientSecret = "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"
    static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    static let scopes = "openid email profile https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/cclog https://www.googleapis.com/auth/experimentsandconfigs"
}

/// Parses Antigravity (Gemini Code Assist, Orca / agy CLI, ACP, T3 Code, and Pi/OMP) session data from
/// ~/.gemini/antigravity*/brain/, ~/.t3/userdata/providers/antigravity/*/antigravity-acp/brain/, and ~/.omp|~/.pi/agent/sessions/
/// and fetches quota via the Google Cloud Code Assist internal API.
actor AntigravityParser {
    static let defaultBrainDir: URL = .homeDirectory.appending(path: ".gemini/antigravity/brain")
    static let defaultGeminiDir: URL = .homeDirectory.appending(path: ".gemini")
    static let defaultT3ProvidersDir: URL = .homeDirectory.appending(path: ".t3/userdata/providers/antigravity")
    static let defaultT3CachesDir: URL = .homeDirectory.appending(path: ".t3/caches")
    static let defaultT3SettingsURL: URL = .homeDirectory.appending(path: ".t3/userdata/settings.json")
    static let t3CacheFreshnessWindow: TimeInterval = 15 * 60

    private let brainDir: URL
    private let geminiDir: URL?
    private let t3ProvidersDir: URL?
    private let t3CachesDir: URL?
    private let t3SettingsURL: URL?
    private let piSessionRoots: [URL]
    private let usesRegistry: Bool
    private let proxyDir: URL
    private let session: URLSession
    private let accountService: AntigravityAccountService?

    private let loadCodeAssistEndpoints = [
        "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist",
        "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
    ]
    private let retrieveUserQuotaSummaryEndpoints = [
        "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
        "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:retrieveUserQuotaSummary"
    ]
    static let apiUserAgent = "antigravity/cli/1.5.8 (aidev_client; os_type=darwin; arch=arm64)"

    init(
        brainDir: URL = AntigravityParser.defaultBrainDir,
        geminiDir: URL? = nil,
        t3ProvidersDir: URL? = nil,
        piSessionRoots: [URL]? = nil,
        proxyDir: URL = URL.homeDirectory.appending(path: ".cli-proxy-api"),
        t3CachesDir: URL? = nil,
        t3SettingsURL: URL? = nil,
        session: URLSession = .shared,
        accountService: AntigravityAccountService? = AntigravityAccountService()
    ) {
        self.brainDir = brainDir
        let isDefaultBrain = brainDir.standardizedFileURL == Self.defaultBrainDir.standardizedFileURL
        self.usesRegistry = isDefaultBrain && geminiDir == nil && t3ProvidersDir == nil && piSessionRoots == nil
        self.geminiDir = geminiDir ?? (isDefaultBrain ? Self.defaultGeminiDir : nil)
        self.t3ProvidersDir = t3ProvidersDir ?? (isDefaultBrain ? Self.defaultT3ProvidersDir : nil)
        let resolvedT3CachesDir = t3CachesDir ?? (isDefaultBrain ? Self.defaultT3CachesDir : nil)
        self.t3CachesDir = resolvedT3CachesDir
        if let t3SettingsURL {
            self.t3SettingsURL = t3SettingsURL
        } else if isDefaultBrain && t3CachesDir == nil {
            self.t3SettingsURL = Self.defaultT3SettingsURL
        } else if let resolvedT3CachesDir {
            self.t3SettingsURL = resolvedT3CachesDir
                .deletingLastPathComponent()
                .appending(path: "userdata/settings.json")
        } else {
            self.t3SettingsURL = nil
        }
        self.piSessionRoots = piSessionRoots ?? (isDefaultBrain ? PiAgentSessionScanner.defaultSessionRoots : [])
        self.proxyDir = proxyDir
        self.session = session
        self.accountService = accountService
    }

    private func resolvedBrainRoots() -> [URL] {
        if usesRegistry {
            return SessionSourceRegistry.shared.enabledURLs(for: .antigravityBrain)
        }
        return Self.discoveredBrainRoots(primaryBrainDir: brainDir, geminiDir: geminiDir, t3ProvidersDir: t3ProvidersDir)
    }

    private func resolvedPiSessionRoots() -> [URL] {
        if usesRegistry {
            return SessionSourceRegistry.shared.enabledURLs(for: .piAgentSessions)
        }
        return piSessionRoots
    }

    static func discoveredBrainRoots(
        primaryBrainDir: URL = defaultBrainDir,
        geminiDir: URL? = defaultGeminiDir,
        t3ProvidersDir: URL? = defaultT3ProvidersDir
    ) -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        var seenPaths = Set<String>()

        func appendIfDirectory(_ url: URL) {
            let stdPath = url.standardizedFileURL.path
            guard seenPaths.insert(stdPath).inserted else { return }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: stdPath, isDirectory: &isDir), isDir.boolValue {
                roots.append(url)
            }
        }

        appendIfDirectory(primaryBrainDir)

        // Scan ~/.gemini/antigravity*/brain (or root when conversations/ exists before brain/).
        if let geminiDir,
           let entries = try? fm.contentsOfDirectory(
            at: geminiDir,
            includingPropertiesForKeys: [.isDirectoryKey]
           ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard entry.lastPathComponent.lowercased().hasPrefix("antigravity"),
                      (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let brainCandidate = entry.appending(path: "brain")
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: brainCandidate.path, isDirectory: &isDir), isDir.boolValue {
                    appendIfDirectory(brainCandidate)
                } else if fm.fileExists(atPath: entry.appending(path: "conversations").path, isDirectory: &isDir), isDir.boolValue {
                    appendIfDirectory(entry)
                }
            }
        }

        if let t3ProvidersDir,
           let providerHashes = try? fm.contentsOfDirectory(
            at: t3ProvidersDir,
            includingPropertiesForKeys: [.isDirectoryKey]
           ) {
            for hashDir in providerHashes {
                guard (try? hashDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let acpDir = hashDir.appending(path: "antigravity-acp")
                let acpBrain = acpDir.appending(path: "brain")
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: acpBrain.path, isDirectory: &isDir), isDir.boolValue {
                    appendIfDirectory(acpBrain)
                } else if fm.fileExists(atPath: acpDir.appending(path: "conversations").path, isDirectory: &isDir), isDir.boolValue {
                    appendIfDirectory(acpDir)
                }
                appendIfDirectory(hashDir.appending(path: "brain"))
            }
        }

        return roots
    }

    // MARK: - Credential sources

    static func mergeCredentials(cliProxy: [AGCredential], openPulse: [AGCredential]) -> [AGCredential] {
        var byEmail: [String: AGCredential] = [:]
        for c in cliProxy { byEmail[c.email.lowercased()] = c }
        for c in openPulse { byEmail[c.email.lowercased()] = c }   // openPulse overwrites
        return Array(byEmail.values).sorted { $0.email.localizedCaseInsensitiveCompare($1.email) == .orderedAscending }
    }

    // MARK: - Public API

    func parseTodayTasks() async throws -> [TaskItem] {
        let roots = resolvedBrainRoots()
        guard !roots.isEmpty else { return [] }

        let today = Calendar.current.startOfDay(for: Date())
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: today)!

        var items: [TaskItem] = []
        for root in roots {
            let brainDir = Self.resolveAntigravityDirectories(for: root).brainDir
            let subdirs = (try? FileManager.default.contentsOfDirectory(
                at: brainDir,
                includingPropertiesForKeys: [.isDirectoryKey]
            ).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) ?? []

            for dir in subdirs {
                let metaURL = dir.appending(path: "task.md.metadata.json")
                let taskURL = dir.appending(path: "task.md.resolved")

                guard FileManager.default.fileExists(atPath: metaURL.path),
                      FileManager.default.fileExists(atPath: taskURL.path),
                      let meta = try? parseMetadata(at: metaURL),
                      let updatedAt = meta.updatedAt,
                      updatedAt >= today && updatedAt < tomorrow else { continue }

                let tasks = (try? parseTaskMarkdown(at: taskURL)) ?? []
                items.append(contentsOf: tasks)
            }
        }

        return items
    }

    func parseSessions(since date: Date? = nil) async throws -> [ToolSession] {
        let roots = resolvedBrainRoots()
        var sessionsByID: [UUID: ToolSession] = [:]

        func merge(_ parsed: ToolSession) {
            if let existing = sessionsByID[parsed.id] {
                sessionsByID[parsed.id] = Self.mergeSession(existing, with: parsed)
            } else {
                sessionsByID[parsed.id] = parsed
            }
        }

        let fm = FileManager.default
        for root in roots {
            let dirs = Self.resolveAntigravityDirectories(for: root)
            let summaries = loadConversationSummaries(forRoot: dirs.agRoot)

            if fm.fileExists(atPath: dirs.brainDir.path) {
                let subdirs = (try? fm.contentsOfDirectory(
                    at: dirs.brainDir,
                    includingPropertiesForKeys: [.isDirectoryKey]
                ).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }) ?? []

                for dir in subdirs {
                    let summary = summaries[dir.lastPathComponent.lowercased()]
                    guard let parsed = parseBrainConversation(at: dir, cutoff: date, summary: summary) else { continue }
                    merge(parsed)
                }
            }

            let conversationsDir = dirs.agRoot.appending(path: "conversations")
            var isConvDir: ObjCBool = false
            if fm.fileExists(atPath: conversationsDir.path, isDirectory: &isConvDir), isConvDir.boolValue {
                let dbFiles = (try? fm.contentsOfDirectory(
                    at: conversationsDir,
                    includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey, .isRegularFileKey]
                ).filter { $0.pathExtension.lowercased() == "db" }) ?? []

                for dbURL in dbFiles {
                    let convKey = dbURL.deletingPathExtension().lastPathComponent.lowercased()
                    let summary = summaries[convKey]
                    guard let parsed = parseConversationDatabase(at: dbURL, cutoff: date, summary: summary) else { continue }
                    merge(parsed)
                }
            }
        }

        let effectivePiRoots = resolvedPiSessionRoots()
        if !effectivePiRoots.isEmpty {
            let piSessions = PiAgentSessionScanner.parseSessions(for: .antigravity, since: date, roots: effectivePiRoots)
            for session in piSessions {
                merge(session)
            }
        }

        return sessionsByID.values.sorted { $0.startedAt < $1.startedAt }
    }

    static func resolveAntigravityDirectories(for registeredRoot: URL) -> (agRoot: URL, brainDir: URL) {
        let fm = FileManager.default
        if registeredRoot.lastPathComponent.lowercased() == "brain" {
            return (registeredRoot.deletingLastPathComponent(), registeredRoot)
        }
        if fm.fileExists(atPath: registeredRoot.appending(path: "conversations").path)
            || fm.fileExists(atPath: registeredRoot.appending(path: "conversation_summaries.db").path) {
            return (registeredRoot, registeredRoot.appending(path: "brain"))
        }
        return (registeredRoot.deletingLastPathComponent(), registeredRoot)
    }

    private static func mergeSession(_ existing: ToolSession, with incoming: ToolSession) -> ToolSession {
        let existingVolume = existing.inputTokens + existing.outputTokens + existing.cacheReadTokens
        let incomingVolume = incoming.inputTokens + incoming.outputTokens + incoming.cacheReadTokens
        let existingEnd = existing.endedAt ?? existing.startedAt
        let incomingEnd = incoming.endedAt ?? incoming.startedAt
        let preferIncoming = incomingVolume > existingVolume
            || (incomingVolume == existingVolume && incomingEnd > existingEnd)

        let tokenSource = preferIncoming ? incoming : existing

        // Prefer the more specific model variant (e.g. "gemini-4-neon-high" over "gemini-4-neon").
        let model: String = {
            if existing.model.isEmpty { return incoming.model }
            if incoming.model.isEmpty { return existing.model }
            if incoming.model.hasPrefix(existing.model), incoming.model.count > existing.model.count {
                return incoming.model
            }
            if existing.model.hasPrefix(incoming.model), existing.model.count > incoming.model.count {
                return existing.model
            }
            return preferIncoming ? incoming.model : existing.model
        }()

        let title: String = {
            let existingClean = isBoilerplateTitle(existing.taskDescription) ? "" : existing.taskDescription
            let incomingClean = isBoilerplateTitle(incoming.taskDescription) ? "" : incoming.taskDescription
            if existingClean.isEmpty && incomingClean.isEmpty {
                return !incoming.taskDescription.isEmpty ? incoming.taskDescription : existing.taskDescription
            }
            if existingClean.isEmpty { return incomingClean }
            if incomingClean.isEmpty { return existingClean }
            return preferIncoming ? incomingClean : existingClean
        }()

        let cwd: String = {
            if existing.cwd.isEmpty { return incoming.cwd }
            if incoming.cwd.isEmpty { return existing.cwd }
            if isInternalOrTempWorkspacePath(existing.cwd) && !isInternalOrTempWorkspacePath(incoming.cwd) {
                return incoming.cwd
            }
            return existing.cwd
        }()

        let startedAt = min(existing.startedAt, incoming.startedAt)
        let endedAt = max(existingEnd, incomingEnd)
        let taskItems = !existing.taskItems.isEmpty ? existing.taskItems : incoming.taskItems

        return ToolSession(
            id: existing.id,
            tool: .antigravity,
            startedAt: startedAt,
            endedAt: endedAt,
            inputTokens: tokenSource.inputTokens,
            outputTokens: tokenSource.outputTokens,
            cacheReadTokens: tokenSource.cacheReadTokens,
            cacheWriteTokens: max(existing.cacheWriteTokens, incoming.cacheWriteTokens),
            taskDescription: title,
            model: model,
            cwd: cwd,
            gitBranch: existing.gitBranch ?? incoming.gitBranch,
            taskItems: taskItems
        )
    }

    private static func isBoilerplateTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return trimmed.caseInsensitiveCompare("T3 Code Interaction Mode") == .orderedSame
            || trimmed.lowercased().hasPrefix("<t3_code_instructions>")
    }

    private struct ConversationSummaryInfo {
        let title: String
        let preview: String
        let workspacePath: String
        let agentName: String
    }

    private enum SQLiteReadError: Error {
        case openFailed(Int32)
        case prepareFailed(Int32)
    }

    /// Opens a SQLite database read-only. Uses `mode=ro` first when `-wal`/`-shm` sidecars exist
    /// (so active WAL databases include uncommitted WAL frames), and goes straight to `immutable=1`
    /// when no WAL sidecars are present (cleanly closed WAL databases fail `mode=ro` with `SQLITE_CANTOPEN`
    /// and log noisy `os_unix` warnings).
    private static func withReadOnlySQLite<T>(at url: URL, _ body: (OpaquePointer) throws -> T) -> T? {
        let fm = FileManager.default
        let hasActiveWALSidecar = fm.fileExists(atPath: url.path + "-shm")
            || fm.fileExists(atPath: url.path + "-wal")
        if hasActiveWALSidecar {
            if let result = try? openAndExecuteReadOnlySQLite(at: url, immutable: false, body) {
                return result
            }
            return try? openAndExecuteReadOnlySQLite(at: url, immutable: true, body)
        } else {
            if let result = try? openAndExecuteReadOnlySQLite(at: url, immutable: true, body) {
                return result
            }
            return try? openAndExecuteReadOnlySQLite(at: url, immutable: false, body)
        }
    }

    private static func openAndExecuteReadOnlySQLite<T>(
        at url: URL,
        immutable: Bool,
        _ body: (OpaquePointer) throws -> T
    ) throws -> T {
        let uri = sqliteFileURI(for: url, immutable: immutable)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        let openRC = sqlite3_open_v2(uri, &handle, flags, nil)
        guard openRC == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw SQLiteReadError.openFailed(openRC)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        return try body(db)
    }

    private static func sqliteFileURI(for url: URL, immutable: Bool) -> String {
        let path = url.standardizedFileURL.path
        let escaped = path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
        return immutable ? "file:\(escaped)?mode=ro&immutable=1" : "file:\(escaped)?mode=ro"
    }

    private static func sqliteColumnText(_ stmt: OpaquePointer, index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }

    private static func sqliteColumnBlob(_ stmt: OpaquePointer, index: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: ptr, count: count)
    }

    private func loadConversationSummaries(forRoot agRoot: URL) -> [String: ConversationSummaryInfo] {
        let dbURL = agRoot.appending(path: "conversation_summaries.db")
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return [:] }

        return Self.withReadOnlySQLite(at: dbURL) { db in
            // Inspect available columns so minimal schemas (e.g. tests or older versions) stay compatible.
            var columns = Set<String>()
            var pragmaStmt: OpaquePointer?
            let pragmaRC = sqlite3_prepare_v2(db, "PRAGMA table_info(conversation_summaries)", -1, &pragmaStmt, nil)
            guard pragmaRC == SQLITE_OK, let pragmaStmt else {
                throw SQLiteReadError.prepareFailed(pragmaRC)
            }
            defer { sqlite3_finalize(pragmaStmt) }
            while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                columns.insert(Self.sqliteColumnText(pragmaStmt, index: 1).lowercased())
            }
            guard columns.contains("conversation_id") else { return [:] }

            let previewExpr = columns.contains("preview") ? "preview" : "''"
            let agentExpr = columns.contains("agent_name") ? "agent_name" : "''"
            let titleExpr = columns.contains("title") ? "title" : "''"
            let wsExpr = columns.contains("workspace_uris") ? "workspace_uris" : "''"
            let sql = "SELECT conversation_id, \(titleExpr), \(wsExpr), \(previewExpr), \(agentExpr) FROM conversation_summaries"

            var stmt: OpaquePointer?
            let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
            guard rc == SQLITE_OK, let stmt else {
                throw SQLiteReadError.prepareFailed(rc)
            }
            defer { sqlite3_finalize(stmt) }

            var map: [String: ConversationSummaryInfo] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = Self.sqliteColumnText(stmt, index: 0)
                guard !id.isEmpty else { continue }
                let title = Self.sqliteColumnText(stmt, index: 1).trimmingCharacters(in: .whitespacesAndNewlines)
                let workspaceRaw = Self.sqliteColumnText(stmt, index: 2)
                let preview = Self.sqliteColumnText(stmt, index: 3).trimmingCharacters(in: .whitespacesAndNewlines)
                let agentName = Self.sqliteColumnText(stmt, index: 4).trimmingCharacters(in: .whitespacesAndNewlines)
                let workspacePath = Self.extractPrimaryWorkspacePath(from: workspaceRaw) ?? ""
                map[id.lowercased()] = ConversationSummaryInfo(
                    title: title,
                    preview: preview,
                    workspacePath: workspacePath,
                    agentName: agentName
                )
            }
            return map
        } ?? [:]
    }

    private func parseConversationDatabase(
        at dbURL: URL,
        cutoff: Date?,
        summary: ConversationSummaryInfo?
    ) -> ToolSession? {
        let fm = FileManager.default
        let dbVals = try? dbURL.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        var latestModDate = dbVals?.contentModificationDate
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        if fm.fileExists(atPath: walURL.path),
           let walMod = (try? walURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate {
            if let current = latestModDate {
                latestModDate = max(current, walMod)
            } else {
                latestModDate = walMod
            }
        }
        if let cutoff, let latestModDate, latestModDate < cutoff {
            return nil
        }

        let summaryTitleClean: String? = {
            guard let t = summary?.title, !t.isEmpty, !Self.isBoilerplateTitle(t) else { return nil }
            return t
        }()

        struct DBParseResult {
            var inputTokens = 0
            var outputTokens = 0
            var cacheReadTokens = 0
            var model = ""
            var stepTimestamps: [Date] = []
            var hasSteps = false
            var extractedPrompt = ""
        }

        let parsed: DBParseResult? = Self.withReadOnlySQLite(at: dbURL) { db in
            var result = DBParseResult()

            // 1. Read token usage and model from gen_metadata protobuf blobs.
            var genStmt: OpaquePointer?
            let genRC = sqlite3_prepare_v2(db, "SELECT data FROM gen_metadata", -1, &genStmt, nil)
            if genRC == SQLITE_OK, let genStmt {
                defer { sqlite3_finalize(genStmt) }
                while sqlite3_step(genStmt) == SQLITE_ROW {
                    guard let blob = Self.sqliteColumnBlob(genStmt, index: 0) else { continue }
                    let usage = Self.decodeGenMetadataBlob(blob)
                    result.inputTokens += usage.inputTokens
                    result.outputTokens += usage.outputTokens
                    result.cacheReadTokens += usage.cacheReadTokens
                    if !usage.model.isEmpty {
                        result.model = usage.model
                    }
                }
            } else if genRC == SQLITE_CANTOPEN || genRC == SQLITE_IOERR || genRC == SQLITE_READONLY {
                throw SQLiteReadError.prepareFailed(genRC)
            }

            // 2. Read earliest & latest step timestamps from steps.metadata.
            var stepStmt: OpaquePointer?
            let stepSQL = "SELECT metadata FROM steps WHERE idx = (SELECT MIN(idx) FROM steps) OR idx = (SELECT MAX(idx) FROM steps)"
            let stepRC = sqlite3_prepare_v2(db, stepSQL, -1, &stepStmt, nil)
            if stepRC == SQLITE_OK, let stepStmt {
                defer { sqlite3_finalize(stepStmt) }
                while sqlite3_step(stepStmt) == SQLITE_ROW {
                    result.hasSteps = true
                    if let blob = Self.sqliteColumnBlob(stepStmt, index: 0),
                       let ts = Self.decodeStepMetadataTimestamp(blob) {
                        result.stepTimestamps.append(ts)
                    }
                }
            } else if stepRC == SQLITE_CANTOPEN || stepRC == SQLITE_IOERR || stepRC == SQLITE_READONLY {
                throw SQLiteReadError.prepareFailed(stepRC)
            }

            // 3. Only extract prompt text from step_payload when summary title is missing/boilerplate.
            if summaryTitleClean == nil && result.hasSteps {
                var userStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT step_payload FROM steps WHERE step_type = 14 ORDER BY idx LIMIT 1", -1, &userStmt, nil) == SQLITE_OK,
                   let userStmt {
                    defer { sqlite3_finalize(userStmt) }
                    if sqlite3_step(userStmt) == SQLITE_ROW,
                       let blob = Self.sqliteColumnBlob(userStmt, index: 0),
                       let rawPrompt = Self.decodeUserInputStepPayload(blob) {
                        result.extractedPrompt = Self.extractUserPromptTitle(from: rawPrompt)
                    }
                }

                if result.extractedPrompt.isEmpty {
                    var msgStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, "SELECT step_payload FROM steps WHERE step_type = 101 ORDER BY idx LIMIT 1", -1, &msgStmt, nil) == SQLITE_OK,
                       let msgStmt {
                        defer { sqlite3_finalize(msgStmt) }
                        if sqlite3_step(msgStmt) == SQLITE_ROW,
                           let blob = Self.sqliteColumnBlob(msgStmt, index: 0),
                           let rawMsg = Self.decodeSubagentMessageStepPayload(blob) {
                            result.extractedPrompt = Self.extractUserPromptTitle(from: rawMsg)
                        }
                    }
                }
            }

            return result
        }

        guard let parsed else { return nil }

        let totalAllTokens = parsed.inputTokens + parsed.outputTokens + parsed.cacheReadTokens
        if totalAllTokens == 0 && !parsed.hasSteps {
            return nil
        }

        let startDate = parsed.stepTimestamps.min() ?? dbVals?.creationDate ?? latestModDate
        guard let startDate else { return nil }
        let endDate = parsed.stepTimestamps.max() ?? latestModDate ?? startDate
        if let cutoff, endDate < cutoff, (latestModDate ?? endDate) < cutoff {
            return nil
        }

        let summaryPreviewClean: String? = {
            guard let p = summary?.preview, !p.isEmpty else { return nil }
            let cleaned = Self.extractUserPromptTitle(from: p)
            return cleaned.isEmpty ? nil : cleaned
        }()

        let agentFallback: String? = {
            guard let name = summary?.agentName, !name.isEmpty else { return nil }
            return "Subagent (\(name))"
        }()

        let resolvedTitle = summaryTitleClean
            ?? (!parsed.extractedPrompt.isEmpty ? parsed.extractedPrompt : nil)
            ?? summaryPreviewClean
            ?? agentFallback
            ?? (summary?.title.isEmpty == false ? summary?.title : nil)
            ?? ""

        if totalAllTokens == 0 && resolvedTitle.isEmpty {
            return nil
        }

        let stem = dbURL.deletingPathExtension().lastPathComponent
        let sessionID = UUID(uuidString: stem) ?? Self.sessionID(for: dbURL)

        return ToolSession(
            id: sessionID,
            tool: .antigravity,
            startedAt: startDate,
            endedAt: endDate,
            inputTokens: parsed.inputTokens,
            outputTokens: parsed.outputTokens,
            cacheReadTokens: parsed.cacheReadTokens,
            taskDescription: resolvedTitle,
            model: parsed.model,
            cwd: summary?.workspacePath ?? ""
        )
    }

    // MARK: - Lightweight Protobuf Wire Decoding for conversations/*.db

    private struct ProtobufField {
        let number: Int
        let wireType: Int
        let varint: UInt64
        let bytes: Data
    }

    private static func parseProtobufFields(_ data: Data) -> [ProtobufField] {
        var fields: [ProtobufField] = []
        data.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            var idx = 0
            let count = buf.count

            func readVarint() -> UInt64? {
                var value: UInt64 = 0
                var shift: UInt64 = 0
                while idx < count {
                    let byte = buf[idx]
                    idx += 1
                    value |= UInt64(byte & 0x7F) << shift
                    if (byte & 0x80) == 0 { return value }
                    shift += 7
                    if shift >= 64 { return nil }
                }
                return nil
            }

            while idx < count {
                guard let key = readVarint() else { break }
                let fieldNumber = Int(key >> 3)
                let wireType = Int(key & 0x07)
                switch wireType {
                case 0:
                    guard let val = readVarint() else { return }
                    fields.append(ProtobufField(number: fieldNumber, wireType: 0, varint: val, bytes: Data()))
                case 1:
                    guard idx + 8 <= count else { return }
                    idx += 8
                case 2:
                    guard let len64 = readVarint(), len64 <= UInt64(count - idx) else { return }
                    let len = Int(len64)
                    let slice = Data(bytes: buf.baseAddress!.advanced(by: idx), count: len)
                    idx += len
                    fields.append(ProtobufField(number: fieldNumber, wireType: 2, varint: 0, bytes: slice))
                case 5:
                    guard idx + 4 <= count else { return }
                    idx += 4
                default:
                    return
                }
            }
        }
        return fields
    }

    static func decodeGenMetadataBlob(_ data: Data) -> (inputTokens: Int, outputTokens: Int, cacheReadTokens: Int, model: String) {
        var inputTokens = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var model = ""
        for outer in parseProtobufFields(data) where outer.number == 1 && outer.wireType == 2 {
            for inner in parseProtobufFields(outer.bytes) {
                if inner.number == 4 && inner.wireType == 2 {
                    for usage in parseProtobufFields(inner.bytes) where usage.wireType == 0 {
                        switch usage.number {
                        case 2: inputTokens += Int(min(usage.varint, UInt64(Int.max)))
                        case 3: outputTokens += Int(min(usage.varint, UInt64(Int.max)))
                        case 5: cacheReadTokens += Int(min(usage.varint, UInt64(Int.max)))
                        default: break
                        }
                    }
                } else if inner.number == 19 && inner.wireType == 2,
                          let decoded = String(data: inner.bytes, encoding: .utf8),
                          !decoded.isEmpty {
                    model = decoded
                }
            }
        }
        return (inputTokens, outputTokens, cacheReadTokens, model)
    }

    static func decodeStepMetadataTimestamp(_ data: Data) -> Date? {
        for field in parseProtobufFields(data) where field.number == 1 && field.wireType == 2 {
            var seconds: UInt64 = 0
            var nanos: UInt64 = 0
            for tsField in parseProtobufFields(field.bytes) where tsField.wireType == 0 {
                if tsField.number == 1 { seconds = tsField.varint }
                else if tsField.number == 2 { nanos = tsField.varint }
            }
            // Guard against zero/sentinel timestamps (e.g. 0001-01-01) or corrupt varints.
            if seconds > 1_000_000_000 && seconds < 4_102_444_800 {
                let fractional = nanos < 1_000_000_000 ? Double(nanos) / 1_000_000_000.0 : 0
                return Date(timeIntervalSince1970: TimeInterval(seconds) + fractional)
            }
        }
        return nil
    }

    static func decodeUserInputStepPayload(_ data: Data) -> String? {
        for field in parseProtobufFields(data) where field.number == 19 && field.wireType == 2 {
            for inner in parseProtobufFields(field.bytes) where inner.number == 2 && inner.wireType == 2 {
                if let str = String(data: inner.bytes, encoding: .utf8), !str.isEmpty {
                    return str
                }
            }
        }
        return nil
    }

    static func decodeSubagentMessageStepPayload(_ data: Data) -> String? {
        for field in parseProtobufFields(data) where field.number == 114 && field.wireType == 2 {
            for inner in parseProtobufFields(field.bytes) where inner.number == 1 && inner.wireType == 2 {
                if let str = String(data: inner.bytes, encoding: .utf8), !str.isEmpty {
                    return str
                }
            }
        }
        return nil
    }

    static func extractPrimaryWorkspacePath(from workspaceURIsJSON: String) -> String? {
        guard !workspaceURIsJSON.isEmpty,
              let data = workspaceURIsJSON.data(using: .utf8),
              let uris = try? JSONDecoder().decode([String].self, from: data) else {
            return nil
        }
        let paths = uris.compactMap { uri -> String? in
            if let url = URL(string: uri), url.isFileURL {
                return url.path
            }
            return uri.hasPrefix("/") ? uri : nil
        }
        guard !paths.isEmpty else { return nil }
        // Prefer real user workspace paths over temporary, scratch, or internal host attachment paths.
        if let preferred = paths.first(where: { !isInternalOrTempWorkspacePath($0) }) {
            return preferred
        }
        return paths.first
    }

    static func isInternalOrTempWorkspacePath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.hasPrefix("/tmp/")
            || lower == "/tmp"
            || lower.hasPrefix("/private/tmp/")
            || lower.hasPrefix("/var/")
            || lower.hasPrefix("/private/var/")
            || lower.contains("/.t3/userdata/")
            || lower.hasPrefix("/users/shared/agy-probe")
    }

    private func parseBrainConversation(at dir: URL, cutoff: Date?, summary: ConversationSummaryInfo?) -> ToolSession? {
        let fm = FileManager.default
        let transcriptURL = dir.appending(path: ".system_generated/logs/transcript.jsonl")
        if fm.fileExists(atPath: transcriptURL.path),
           let transcriptSession = parseTranscriptConversation(at: dir, transcriptURL: transcriptURL, cutoff: cutoff, summary: summary) {
            return transcriptSession
        }

        let primaryMetaURL = dir.appending(path: "task.md.metadata.json")
        let primaryResolvedTaskURL = dir.appending(path: "task.md.resolved")
        let primaryTaskURL = dir.appending(path: "task.md")

        let preferredMetaFiles = [
            primaryMetaURL,
            dir.appending(path: "implementation_plan.md.metadata.json"),
            dir.appending(path: "walkthrough.md.metadata.json"),
        ]

        var matchedMeta: BrainMetadata?
        var matchedArtifactURL: URL?

        for metaURL in preferredMetaFiles where fm.fileExists(atPath: metaURL.path) {
            if let meta = try? parseMetadata(at: metaURL), meta.updatedAt != nil {
                matchedMeta = meta
                let stem = metaURL.lastPathComponent.replacingOccurrences(of: ".metadata.json", with: "")
                let resolvedCandidate = dir.appending(path: "\(stem).resolved")
                let plainCandidate = dir.appending(path: stem)
                if fm.fileExists(atPath: resolvedCandidate.path) {
                    matchedArtifactURL = resolvedCandidate
                } else if fm.fileExists(atPath: plainCandidate.path) {
                    matchedArtifactURL = plainCandidate
                }
                break
            }
        }

        // Scan any other *.md.metadata.json if none of the standard artifacts matched.
        if matchedMeta == nil,
           let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let otherMetas = entries.filter { $0.lastPathComponent.hasSuffix(".metadata.json") }
            for metaURL in otherMetas {
                if let meta = try? parseMetadata(at: metaURL), meta.updatedAt != nil {
                    matchedMeta = meta
                    let stem = metaURL.lastPathComponent.replacingOccurrences(of: ".metadata.json", with: "")
                    let plainCandidate = dir.appending(path: stem)
                    if fm.fileExists(atPath: plainCandidate.path) {
                        matchedArtifactURL = plainCandidate
                    }
                    break
                }
            }
        }

        let updatedAt: Date
        if let metaDate = matchedMeta?.updatedAt {
            updatedAt = metaDate
        } else {
            let fallbackMarkdown: URL? = [primaryResolvedTaskURL, primaryTaskURL].first { fm.fileExists(atPath: $0.path) }
            guard let fallbackMarkdown,
                  let modDate = (try? fallbackMarkdown.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
                return nil
            }
            updatedAt = modDate
            matchedArtifactURL = fallbackMarkdown
        }

        if let cutoff, updatedAt < cutoff { return nil }

        let taskFile = fm.fileExists(atPath: primaryResolvedTaskURL.path)
            ? primaryResolvedTaskURL
            : (fm.fileExists(atPath: primaryTaskURL.path) ? primaryTaskURL : matchedArtifactURL)
        let taskItems = taskFile.flatMap { try? parseTaskMarkdown(at: $0) } ?? []
        let contentURL = matchedArtifactURL ?? taskFile
        let content = contentURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let heading = content.components(separatedBy: "\n")
            .first(where: { $0.hasPrefix("# ") })
            .map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines) }
        let title = (heading?.isEmpty == false ? heading : nil)
            ?? matchedMeta?.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (summary?.title.isEmpty == false ? summary?.title : nil)
            ?? ""

        return ToolSession(
            id: Self.sessionID(for: dir),
            tool: .antigravity,
            startedAt: updatedAt,
            endedAt: updatedAt,
            taskDescription: title,
            cwd: summary?.workspacePath ?? "",
            taskItems: taskItems
        )
    }

    private func parseTranscriptConversation(
        at dir: URL,
        transcriptURL: URL,
        cutoff: Date?,
        summary: ConversationSummaryInfo?
    ) -> ToolSession? {
        if let cutoff,
           let modDate = (try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           modDate < cutoff {
            return nil
        }

        let decoder = JSONDecoder()
        var firstTimestampRaw: String?
        var lastTimestampRaw: String?
        var totalInput = 0
        var totalOutput = 0
        var totalCacheRead = 0
        var model = ""
        var firstUserPrompt = ""

        JSONLReader.forEachLine(of: transcriptURL) { lineData, _ in
            guard !lineData.isEmpty,
                  let entry = try? decoder.decode(AGTranscriptEntry.self, from: lineData) else { return }

            if let ts = entry.createdAt, !ts.isEmpty {
                if firstTimestampRaw == nil { firstTimestampRaw = ts }
                lastTimestampRaw = ts
            }

            switch entry.type {
            case "USER_INPUT":
                if firstUserPrompt.isEmpty, let content = entry.content {
                    firstUserPrompt = Self.extractUserPromptTitle(from: content)
                }
            case "PLANNER_RESPONSE":
                totalInput += entry.inputTokens ?? 0
                totalOutput += entry.outputTokens ?? 0
                totalCacheRead += entry.cacheReadTokens ?? 0
                if let m = entry.model, !m.isEmpty {
                    model = m
                }
            default:
                break
            }
        }

        let startDate = firstTimestampRaw.flatMap(parseISO8601Flexible)
            ?? (try? transcriptURL.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            ?? (try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let startDate else { return nil }
        let endDate = lastTimestampRaw.flatMap(parseISO8601Flexible) ?? startDate

        let summaryTitle: String? = {
            guard let t = summary?.title, !t.isEmpty else { return nil }
            // Avoid generic T3 Code boilerplate title when we have an actual user prompt.
            if t.caseInsensitiveCompare("T3 Code Interaction Mode") == .orderedSame && !firstUserPrompt.isEmpty {
                return nil
            }
            return t
        }()
        let resolvedTitle = summaryTitle
            ?? (!firstUserPrompt.isEmpty ? firstUserPrompt : nil)
            ?? ""

        // Skip completely empty stub conversations that have neither tokens nor a user prompt.
        if totalInput + totalOutput + totalCacheRead == 0 && resolvedTitle.isEmpty {
            return nil
        }

        return ToolSession(
            id: Self.sessionID(for: dir),
            tool: .antigravity,
            startedAt: startDate,
            endedAt: endDate,
            inputTokens: totalInput,
            outputTokens: totalOutput,
            cacheReadTokens: totalCacheRead,
            taskDescription: resolvedTitle,
            model: model,
            cwd: summary?.workspacePath ?? ""
        )
    }

    static func extractUserPromptTitle(from rawContent: String) -> String {
        var candidate = rawContent

        // Strip wrapper blocks (case-insensitive) before unwrapping nested <user_request> tags.
        for tag in ["t3_code_instructions", "runtime_info", "additional_metadata", "user_settings_change"] {
            while let s = candidate.range(of: "<\(tag)>", options: .caseInsensitive),
                  let e = candidate.range(of: "</\(tag)>", options: .caseInsensitive, range: s.upperBound..<candidate.endIndex) {
                candidate.removeSubrange(s.lowerBound..<e.upperBound)
            }
        }

        // Iteratively unwrap the innermost <user_request>...</user_request> pair (handles nested <USER_REQUEST> + <user_request>).
        while let endRange = candidate.range(of: "</user_request>", options: .caseInsensitive),
              let startRange = candidate.range(of: "<user_request>", options: [.caseInsensitive, .backwards], range: candidate.startIndex..<endRange.lowerBound) {
            let inner = String(candidate[startRange.upperBound..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty {
                candidate = inner
            } else {
                candidate.removeSubrange(startRange.lowerBound..<endRange.upperBound)
            }
        }

        // Handle truncated opening wrapper tags (e.g. truncated transcript.jsonl lines or legacy DB rows).
        candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        while let leading = candidate.range(of: "<user_request>", options: [.caseInsensitive, .anchored]) {
            candidate.removeSubrange(leading)
            candidate = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if candidate.range(of: "<t3_code_instructions>", options: [.caseInsensitive, .anchored]) != nil {
            return ""
        }

        // Unwrap subagent `[Message] timestamp=... sender=... priority=... content=...` envelope.
        if candidate.hasPrefix("[Message] "),
           let contentRange = candidate.range(of: " content=") {
            let tail = String(candidate[contentRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                candidate = tail
            }
        }

        // If a T3 Code context handoff wrapper is present, jump to the actual "User message:" body.
        if candidate.hasPrefix("Context handoff"),
           let marker = candidate.range(of: "\nUser message:\n", options: .backwards) {
            let tail = String(candidate[marker.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                candidate = tail
            }
        }

        return compactPromptLine(candidate.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func compactPromptLine(_ text: String) -> String {
        let singleLine = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(singleLine.prefix(240))
    }

    /// Brain directories identify conversations; refreshes must update the same row.
    static func sessionID(for directory: URL) -> UUID {
        if let sourceID = UUID(uuidString: directory.lastPathComponent) { return sourceID }
        let namespace = "com.fanyu.OpenPulse.AntigravitySession\0"
        let source = Data((namespace + directory.standardizedFileURL.path).utf8)
        var bytes = Array(SHA256.hash(data: source).prefix(16))
        // UUID version 8 and RFC variant bits for the deterministic custom hash.
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    // MARK: - Quota via T3 Code Local Cache & Google Cloud Code Assist API

    func readT3CacheQuotaResult(now: Date = Date()) -> AGQuotaFetchResult? {
        guard let t3CachesDir else { return nil }
        let snapshot = Self.parseT3CacheQuotas(in: t3CachesDir, settingsURL: t3SettingsURL, now: now)
        guard !snapshot.accounts.isEmpty else { return nil }
        return AGQuotaFetchResult(
            accounts: snapshot.accounts,
            orderedEmails: snapshot.accounts.map(\.email),
            accountErrors: [:],
            source: .t3Cache,
            observedAt: snapshot.latestCheckedAt
        )
    }

    func fetchAllAccountQuotas(
        mode: AntigravityQuotaSourceMode = .auto,
        now: Date = Date()
    ) async throws -> AGQuotaFetchResult {
        if mode != .apiOnly, let t3CachesDir {
            let t3Snapshot = Self.parseT3CacheQuotas(in: t3CachesDir, settingsURL: t3SettingsURL, now: now)
            switch mode {
            case .t3CacheOnly:
                guard !t3Snapshot.accounts.isEmpty else {
                    throw AntigravityError.noT3Cache
                }
                return AGQuotaFetchResult(
                    accounts: t3Snapshot.accounts,
                    orderedEmails: t3Snapshot.accounts.map(\.email),
                    accountErrors: [:],
                    source: .t3Cache,
                    observedAt: t3Snapshot.latestCheckedAt
                )
            case .auto:
                if !t3Snapshot.accounts.isEmpty {
                    if t3Snapshot.isFresh {
                        return AGQuotaFetchResult(
                            accounts: t3Snapshot.accounts,
                            orderedEmails: t3Snapshot.accounts.map(\.email),
                            accountErrors: [:],
                            source: .t3Cache,
                            observedAt: t3Snapshot.latestCheckedAt
                        )
                    }
                    // Stale T3 cache: fall back to API only if API credentials exist;
                    // otherwise keep returning the T3 snapshot with its true checkedAt.
                    let apiCreds = (try? await credentials()) ?? []
                    if apiCreds.isEmpty {
                        return AGQuotaFetchResult(
                            accounts: t3Snapshot.accounts,
                            orderedEmails: t3Snapshot.accounts.map(\.email),
                            accountErrors: [:],
                            source: .t3Cache,
                            observedAt: t3Snapshot.latestCheckedAt
                        )
                    }
                }
            case .apiOnly:
                break
            }
        } else if mode == .t3CacheOnly {
            throw AntigravityError.noT3Cache
        }

        let creds = try await credentials()
        guard !creds.isEmpty else { throw AntigravityError.noAuthFile }

        let indexedResults = await withTaskGroup(
            of: (Int, Swift.Result<AGAccountQuota, Error>).self,
            returning: [(Int, Swift.Result<AGAccountQuota, Error>)].self
        ) { group in
            for (index, cred) in creds.enumerated() {
                group.addTask {
                    do {
                        return (index, .success(try await self.fetchAccountQuota(for: cred)))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }
            var collected: [(Int, Swift.Result<AGAccountQuota, Error>)] = []
            collected.reserveCapacity(creds.count)
            for await result in group {
                collected.append(result)
            }
            return collected.sorted { $0.0 < $1.0 }
        }

        var accounts: [AGAccountQuota] = []
        var accountErrors: [String: String] = [:]

        for (index, result) in indexedResults {
            switch result {
            case .success(let account):
                accounts.append(account)
            case .failure(let error):
                let message = error.localizedDescription
                accountErrors[creds[index].email] = message
                await AppLogger.shared.warning("[antigravity] account quota failed: \(message)")
                await AppLogger.shared.recordDiagnostic(level: .warning, scope: "antigravity.quota", message: message)
            }
        }

        return AGQuotaFetchResult(
            accounts: accounts,
            orderedEmails: creds.map(\.email),
            accountErrors: accountErrors,
            source: .api,
            observedAt: nil
        )
    }

    /// Fetches quota for ALL Antigravity accounts (T3 cache or Google Cloud Code Assist API).
    /// Returns a ToolQuota whose `raw` value is `[AGAccountQuota]` (one per account).
    /// The summary `remaining` is the minimum remaining fraction across all accounts/models.
    func fetchQuota(mode: AntigravityQuotaSourceMode = .auto) async throws -> ToolQuota {
        let result = try await fetchAllAccountQuotas(mode: mode)
        if result.accounts.isEmpty,
           let firstError = result.orderedEmails.compactMap({ result.accountErrors[$0] }).first {
            throw AntigravityError.apiFailed(firstError)
        }
        return toolQuota(from: result.accounts)
    }

    func fetchQuota(
        forAccountEmail email: String,
        mode: AntigravityQuotaSourceMode = .auto,
        now: Date = Date()
    ) async throws -> AGAccountQuota {
        if mode != .apiOnly, let t3CachesDir {
            let t3Snapshot = Self.parseT3CacheQuotas(in: t3CachesDir, settingsURL: t3SettingsURL, now: now)
            if let match = t3Snapshot.accounts.first(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame }),
               mode == .t3CacheOnly || t3Snapshot.isFresh {
                return match
            }
            if mode == .t3CacheOnly {
                throw AntigravityError.noT3Cache
            }
        } else if mode == .t3CacheOnly {
            throw AntigravityError.noT3Cache
        }

        guard let cred = try await credentials().first(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame }) else {
            throw AntigravityError.noAuthFile
        }
        return try await fetchAccountQuota(for: cred)
    }

    static func parseT3CacheQuotas(
        in cachesDir: URL,
        settingsURL: URL? = nil,
        now: Date = Date()
    ) -> AGT3CacheSnapshot {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cachesDir, includingPropertiesForKeys: nil) else {
            return AGT3CacheSnapshot(accounts: [], latestCheckedAt: nil, isFresh: false)
        }
        let matching = files
            .filter { $0.lastPathComponent.hasPrefix("antigravity") && $0.pathExtension == "json" }
            .sorted {
                $0.deletingPathExtension().lastPathComponent
                    .localizedStandardCompare($1.deletingPathExtension().lastPathComponent) == .orderedAscending
            }

        let activeInstances = activeT3AntigravityInstances(from: settingsURL)

        let decoder = JSONDecoder()
        var decoded: [(file: URL, instanceId: String, displayNameOverride: String?, payload: T3AntigravityCacheFile, groups: [AGQuotaGroup], checkedAt: Date?, statusMessage: String?)] = []

        for file in matching {
            guard let data = try? Data(contentsOf: file),
                  let payload = try? decoder.decode(T3AntigravityCacheFile.self, from: data) else {
                continue
            }
            let instanceId = payload.instanceId?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty ?? file.deletingPathExtension().lastPathComponent
            if let activeInstances {
                guard let config = activeInstances[instanceId], config.enabled != false else {
                    continue
                }
            }
            if payload.enabled == false { continue }
            guard payload.auth?.status?.caseInsensitiveCompare("authenticated") == .orderedSame else { continue }
            let windows = payload.usageLimits?.windows ?? []
            let groups = decodeT3CacheQuotaGroups(from: windows)
            let checkedAt = payload.usageLimits?.checkedAt.flatMap(parseISO8601Flexible)
                ?? payload.checkedAt.flatMap(parseISO8601Flexible)
            let statusMessage: String? = {
                if groups.isEmpty, payload.usageLimits?.needsUsageAccess == true {
                    return String(localized: "T3 Code 尚未获取该账号的额度访问权限，请在 T3 Code 中完成额度授权。")
                }
                return nil
            }()
            let displayNameOverride = activeInstances?[instanceId]?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            decoded.append((
                file: file,
                instanceId: instanceId,
                displayNameOverride: displayNameOverride,
                payload: payload,
                groups: groups,
                checkedAt: checkedAt,
                statusMessage: statusMessage
            ))
        }

        guard !decoded.isEmpty else {
            return AGT3CacheSnapshot(accounts: [], latestCheckedAt: nil, isFresh: false)
        }

        let baseNames = decoded.map { item -> String in
            if let override = item.displayNameOverride {
                return override.replacingOccurrences(of: ",", with: " ")
            }
            let raw = item.payload.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let raw, !raw.isEmpty {
                return raw.replacingOccurrences(of: ",", with: " ")
            }
            return item.instanceId.replacingOccurrences(of: ",", with: " ")
        }
        var nameCounts: [String: Int] = [:]
        for name in baseNames {
            nameCounts[name.lowercased(), default: 0] += 1
        }

        var accounts: [AGAccountQuota] = []
        accounts.reserveCapacity(decoded.count)
        for (index, item) in decoded.enumerated() {
            let base = baseNames[index]
            let label: String
            if (nameCounts[base.lowercased()] ?? 0) > 1 {
                label = "\(base) (\(item.instanceId))"
            } else {
                label = base
            }
            let inferredTier = inferT3CacheTier(groups: item.groups, models: item.payload.models)
            accounts.append(
                AGAccountQuota(
                    email: label,
                    tier: inferredTier,
                    groups: item.groups,
                    sourceKind: .t3Cache,
                    checkedAt: item.checkedAt,
                    statusMessage: item.statusMessage
                )
            )
        }

        let latestCheckedAt = decoded.compactMap(\.checkedAt).max()
        let isFresh = latestCheckedAt.map { now.timeIntervalSince($0) <= t3CacheFreshnessWindow } ?? false
        return AGT3CacheSnapshot(accounts: accounts, latestCheckedAt: latestCheckedAt, isFresh: isFresh)
    }

    private static func activeT3AntigravityInstances(from settingsURL: URL?) -> [String: T3SettingsFile.ProviderInstance]? {
        guard let settingsURL,
              let data = try? Data(contentsOf: settingsURL),
              let settings = try? JSONDecoder().decode(T3SettingsFile.self, from: data),
              let instances = settings.providerInstances else {
            return nil
        }
        var active: [String: T3SettingsFile.ProviderInstance] = [:]
        for (id, instance) in instances {
            let isAntigravity = instance.driver?.caseInsensitiveCompare("antigravity") == .orderedSame
                || id.lowercased().hasPrefix("antigravity")
            if isAntigravity {
                active[id] = instance
            }
        }
        return active
    }

    private static func decodeT3CacheQuotaGroups(from windows: [T3AntigravityCacheFile.Window]) -> [AGQuotaGroup] {
        struct Builder {
            var displayName: String
            var fiveHour: AGWindow?
            var weekly: AGWindow?
        }

        var builders: [String: Builder] = [:]

        for raw in windows {
            let groupID = t3QuotaGroupID(from: raw.id)
            let isWeekly = raw.kind?.caseInsensitiveCompare("weekly") == .orderedSame
                || raw.id.hasSuffix("-weekly")
                || (raw.windowDurationMins ?? 0) >= 1_440
            let kind: AGWindow.Kind = isWeekly ? .weekly : .fiveHour
            let remainingFraction: Double? = raw.usedPercent.flatMap { used in
                guard used.isFinite else { return nil }
                return min(1.0, max(0.0, (100.0 - used) / 100.0))
            }
            let resetTime = raw.resetsAt.flatMap(parseISO8601Flexible)
            let window = AGWindow(
                kind: kind,
                remainingFraction: remainingFraction,
                resetTime: resetTime,
                description: raw.label
            )

            let defaultDisplayName: String = {
                if let label = raw.label {
                    if let sep = label.range(of: " · ") {
                        let prefix = String(label[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !prefix.isEmpty { return prefix }
                    }
                    let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
                if groupID == "gemini" { return "Gemini Models" }
                if groupID == "3p" { return "Claude and GPT models" }
                return groupID
            }()

            var builder = builders[groupID] ?? Builder(displayName: defaultDisplayName, fiveHour: nil, weekly: nil)
            switch kind {
            case .fiveHour:
                if builder.fiveHour == nil { builder.fiveHour = window }
            case .weekly:
                if builder.weekly == nil { builder.weekly = window }
            }
            builders[groupID] = builder
        }

        func rank(_ id: String) -> Int {
            if id == "gemini" { return 0 }
            if id.hasPrefix("gemini-") { return 1 }
            if id == "3p" { return 2 }
            return 3
        }

        return builders.keys.sorted { a, b in
            let ra = rank(a), rb = rank(b)
            if ra != rb { return ra < rb }
            return a < b
        }.compactMap { id in
            guard let builder = builders[id] else { return nil }
            return AGQuotaGroup(
                id: id,
                displayName: builder.displayName,
                fiveHour: builder.fiveHour,
                weekly: builder.weekly
            )
        }
    }

    private static func inferT3CacheTier(
        groups: [AGQuotaGroup],
        models: [T3AntigravityCacheFile.Model]?
    ) -> AGTier {
        let hasThirdPartyGroup = groups.contains { $0.id.caseInsensitiveCompare("3p") == .orderedSame }
        let hasPaidModel = (models ?? []).contains { model in
            let slug = (model.slug ?? "").lowercased()
            return slug.contains("claude") || slug.contains("gpt") || slug.contains("pro")
        }
        if hasThirdPartyGroup || hasPaidModel {
            return AGTier(id: "g1-pro-tier", name: "Google AI Pro", source: .paidTier)
        }
        return AGTier(id: "free-tier", name: "Free", source: .paidTier)
    }

    private static func t3QuotaGroupID(from windowID: String) -> String {
        for suffix in ["-wtu-weekly", "-wtu-5h", "-weekly", "-5h"] where windowID.hasSuffix(suffix) {
            let prefix = String(windowID.dropLast(suffix.count))
            if !prefix.isEmpty { return prefix }
        }
        return windowID.components(separatedBy: "-").first ?? windowID
    }

    /// Fetches quota for a single credential (cli-proxy auth file or OpenPulse-owned OAuth account).
    private func fetchAccountQuota(for cred: AGCredential) async throws -> AGAccountQuota {
        let token: String
        let email: String

        switch cred.source {
        case .cliProxy(let file):
            let rawData = try Data(contentsOf: file)
            var auth = try JSONDecoder().decode(AntigravityAuthFile.self, from: rawData)
            guard !auth.accessToken.isEmpty else { throw AntigravityError.tokenParseFailure }

            if auth.isExpired, let refreshToken = auth.refreshToken, !refreshToken.isEmpty {
                let (newToken, expiresIn) = try await refreshAccessToken(refreshToken: refreshToken)
                auth.accessToken = newToken
                Self.persistRefreshedToken(at: file, originalData: rawData, newToken: newToken, expiresIn: expiresIn)
            }

            token = auth.accessToken
            email = auth.email ?? Self.emailFromFilename(file.deletingPathExtension().lastPathComponent)

        case .openPulse:
            guard let rt = await accountService?.refreshToken(for: cred.email), !rt.isEmpty else {
                throw AntigravityError.noAuthFile
            }
            (token, _) = try await refreshAccessToken(refreshToken: rt)
            email = cred.email
        }

        let (projectId, tier) = try await fetchProjectAndTier(token: token)
        let groups = try await fetchQuotaSummary(token: token, projectId: projectId)
        return AGAccountQuota(email: email, tier: tier, groups: groups, sourceKind: .api, checkedAt: Date())
    }

    // MARK: - Auth

    private func refreshAccessToken(refreshToken: String) async throws -> (String, Int) {
        var request = URLRequest(url: URL(string: AntigravityOAuth.tokenEndpoint)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.refreshRequestBody(refreshToken: refreshToken)
        request.timeoutInterval = 15

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AntigravityError.apiFailed("Token refresh HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let tokenResp = try JSONDecoder().decode(AGTokenRefreshResponse.self, from: data)
        return (tokenResp.accessToken, tokenResp.expiresIn)
    }

    static func refreshRequestBody(refreshToken: String) -> Data {
        let params = [
            "client_id": AntigravityOAuth.clientId,
            "client_secret": AntigravityOAuth.clientSecret,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ]
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let body = params.sorted { $0.key < $1.key }.map { key, value in
            "\(key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    /// Re-read after the network request so unrelated CLI edits are preserved.
    /// A replaced credential belongs to another refresh and must be left alone.
    @discardableResult
    static func persistRefreshedToken(at url: URL, originalData: Data, newToken: String, expiresIn: Int, now: Date = Date()) -> Bool {
        let decoder = JSONDecoder()
        guard let originalAuth = try? decoder.decode(AntigravityAuthFile.self, from: originalData),
              let currentData = try? Data(contentsOf: url),
              let currentAuth = try? decoder.decode(AntigravityAuthFile.self, from: currentData),
              currentAuth.accessToken == originalAuth.accessToken,
              currentAuth.refreshToken == originalAuth.refreshToken,
              currentAuth.email == originalAuth.email,
              currentAuth.type == originalAuth.type,
              var json = try? JSONSerialization.jsonObject(with: currentData) as? [String: Any] else { return false }
        json["access_token"] = newToken
        let expiry = now.addingTimeInterval(TimeInterval(expiresIn))
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        json["expired"] = fmt.string(from: expiry)
        json["expires_in"] = expiresIn
        json["timestamp"] = Int64(now.timeIntervalSince1970 * 1000)
        do {
            let updated = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            try updated.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - API calls

    private func fetchProjectAndTier(token: String) async throws -> (projectId: String?, tier: AGTier?) {
        var lastError: Error?
        for endpoint in loadCodeAssistEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["metadata": ["ideType": "ANTIGRAVITY"]])
            request.timeoutInterval = 10

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                guard (200..<300).contains(http.statusCode) else {
                    lastError = AntigravityError.apiFailed(
                        Self.formatAPIError(statusCode: http.statusCode, operation: "loadCodeAssist", data: data)
                    )
                    continue
                }
                let info = try? JSONDecoder().decode(AGLoadCodeAssistResponse.self, from: data)
                let tier = Self.decodeTier(from: data)
                if info?.cloudaicompanionProject != nil || tier != nil {
                    return (info?.cloudaicompanionProject, tier)
                }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return (nil, nil)
    }

    private func fetchQuotaSummary(token: String, projectId: String?) async throws -> [AGQuotaGroup] {
        var payload: [String: Any] = [:]
        if let projectId { payload["project"] = projectId }
        let httpBody = try? JSONSerialization.data(withJSONObject: payload)
        var lastError: Error?

        for endpoint in retrieveUserQuotaSummaryEndpoints {
            guard let url = URL(string: endpoint) else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.apiUserAgent, forHTTPHeaderField: "User-Agent")
            request.httpBody = httpBody
            request.timeoutInterval = 10

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                guard (200..<300).contains(http.statusCode) else {
                    lastError = AntigravityError.apiFailed(
                        Self.formatAPIError(statusCode: http.statusCode, operation: "retrieveUserQuotaSummary", data: data)
                    )
                    continue
                }
                return try Self.decodeQuotaGroups(from: data)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? AntigravityError.apiFailed("No successful response from retrieveUserQuotaSummary endpoints")
    }

    // MARK: - Helpers

    /// Converts a filename stem like "antigravity-user_gmail_com" to "user@gmail.com"
    static func emailFromFilename(_ stem: String) -> String {
        // Strip the "antigravity-" prefix
        let stripped = stem.hasPrefix("antigravity-") ? String(stem.dropFirst("antigravity-".count)) : stem
        // The format is "user_domain_tld" where the last two "_" become "." and the preceding one becomes "@"
        // Strategy: split on "_", rejoin with "." except replace the last separator before domain with "@"
        // Example: "user_gmail_com" → parts = ["user", "gmail", "com"]
        // We assume last two parts form the domain, everything before is local part (joined by ".")
        let parts = stripped.components(separatedBy: "_")
        guard parts.count >= 3 else {
            // Fallback: just replace last underscore with "@" and others with "."
            return stripped.replacing("_", with: ".")
        }
        let domain = parts.suffix(2).joined(separator: ".")
        let local = parts.dropLast(2).joined(separator: ".")
        return "\(local)@\(domain)"
    }

    /// Discovers cli-proxy Antigravity auth files in `proxyDir` along with each file's resolved email.
    static func localProxyAuthFiles(in proxyDir: URL) -> [(email: String, url: URL)] {
        ((try? FileManager.default.contentsOfDirectory(at: proxyDir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("antigravity-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { file in
                // Match fetchAccountQuota's .cliProxy branch: prefer the auth file's JSON `email`,
                // falling back to the filename, so credential identity matches the fetched quota's email.
                let email = (try? Data(contentsOf: file))
                    .flatMap { try? JSONDecoder().decode(AntigravityAuthFile.self, from: $0).email }
                    ?? emailFromFilename(file.deletingPathExtension().lastPathComponent)
                return (email: email, url: file)
            }
    }

    private func parseISO8601(_ string: String) -> Date? {
        parseISO8601Flexible(string)
    }

    /// Merged view of Antigravity credentials from both sources: cli-proxy auth files on disk
    /// (`~/.cli-proxy-api/antigravity-*.json`) and OpenPulse-owned OAuth accounts (Keychain-backed,
    /// via `AntigravityAccountService`). OpenPulse wins on email collisions (see `mergeCredentials`).
    private func credentials() async throws -> [AGCredential] {
        let ownedAccounts: [AGStoredAccount]
        if let accountService {
            ownedAccounts = try await accountService.listAccounts()
        } else {
            ownedAccounts = []
        }
        let cli = Self.localProxyAuthFiles(in: proxyDir).map {
            AGCredential(email: $0.email, source: .cliProxy($0.url))
        }
        let op = ownedAccounts.map { AGCredential(email: $0.email, source: .openPulse) }
        return Self.mergeCredentials(cliProxy: cli, openPulse: op)
    }

    private func toolQuota(from accounts: [AGAccountQuota]) -> ToolQuota {
        let minFraction = accounts.compactMap(\.geminiRemainingFraction).min()
        let resetAt = accounts.compactMap(\.geminiEarliestReset).min()
        let remainingPct = minFraction.map { Int(($0 * 100).rounded()) }

        return ToolQuota(
            id: Tool.antigravity.rawValue,
            tool: .antigravity,
            accountKey: nil,
            accountLabel: nil,
            remaining: remainingPct,
            total: remainingPct == nil ? nil : 100,
            unit: .requests,
            resetAt: resetAt,
            updatedAt: Date(),
            raw: accounts as (any Sendable)
        )
    }

    // MARK: - Private parsing helpers

    private func parseMetadata(at url: URL) throws -> BrainMetadata {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BrainMetadata.self, from: data)
    }

    private func parseTaskMarkdown(at url: URL) throws -> [TaskItem] {
        let content = try String(contentsOf: url, encoding: .utf8)
        return content.components(separatedBy: "\n")
            .compactMap { line -> TaskItem? in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("- [x] ") || trimmed.hasPrefix("- [X] ") {
                    return TaskItem(title: String(trimmed.dropFirst(6)), isCompleted: true, source: .antigravity)
                } else if trimmed.hasPrefix("- [ ] ") {
                    return TaskItem(title: String(trimmed.dropFirst(6)), isCompleted: false, source: .antigravity)
                }
                return nil
            }
    }
}

// MARK: - Per-account quota (returned in ToolQuota.raw and exposed via DataSyncService)

struct AGWindow: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case fiveHour, weekly }
    let kind: Kind
    let remainingFraction: Double?
    let resetTime: Date?
    let description: String?

    var remainingPercentText: String {
        guard let f = remainingFraction else { return "—" }
        return "\(Int((min(1, max(0, f)) * 100).rounded()))%"
    }
    /// Future-only; Antigravity sometimes returns reference-date placeholders.
    var validatedResetDate: Date? {
        guard let resetTime, resetTime > Date() else { return nil }
        return resetTime
    }
    var resetCountdown: String? {
        guard let date = validatedResetDate else { return nil }
        switch kind {
        case .fiveHour:
            return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        case .weekly:
            return date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        }
    }
}

struct AGQuotaGroup: Codable, Sendable, Identifiable {
    let id: String            // bucket prefix, e.g. "gemini" / "3p"
    let displayName: String
    let fiveHour: AGWindow?
    let weekly: AGWindow?

    /// True if the weekly window is 0% (exhausted), making 5h capacity unusable.
    var isFiveHourUnusable: Bool {
        guard let w = weekly, let frac = w.remainingFraction else { return false }
        return frac <= 0.001
    }
}

struct AGTier: Codable, Sendable {
    enum Source: String, Codable, Sendable {
        case paidTier
        case currentTier
    }

    let id: String
    let name: String
    let source: Source?

    init(id: String, name: String, source: Source? = nil) {
        self.id = id
        self.name = name
        self.source = source
    }

    var isPaid: Bool { id != "free-tier" }
    var badgeLabel: String {
        guard isPaid else { return "Free" }
        if name.localizedCaseInsensitiveContains("Ultra") {
            return "Google AI Ultra"
        }
        return "Google AI Pro"
    }
}

enum AntigravityQuotaSourceMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case t3CacheOnly = "t3Cache"
    case apiOnly = "api"

    static let storageKey = "ag.quotaSourceMode"

    var id: String { rawValue }

    static func current(defaults: UserDefaults = .standard) -> Self {
        guard let raw = defaults.string(forKey: storageKey),
              let mode = Self(rawValue: raw) else {
            return .auto
        }
        return mode
    }
}

enum AGAccountSourceKind: String, Codable, Sendable {
    case api
    case t3Cache
}

struct AGT3CacheSnapshot: Sendable {
    let accounts: [AGAccountQuota]
    let latestCheckedAt: Date?
    let isFresh: Bool
}

/// Quota data for one Antigravity account, grouped by provider (Gemini / third-party) and time window.
struct AGAccountQuota: Codable, Sendable, Identifiable {
    /// Account identifier / display label (email for API accounts, displayName for T3 cache accounts)
    let email: String
    let tier: AGTier?
    let groups: [AGQuotaGroup]
    let sourceKind: AGAccountSourceKind?
    let checkedAt: Date?
    let statusMessage: String?
    var id: String { email }

    var isFromT3Cache: Bool { sourceKind == .t3Cache }

    init(
        email: String,
        tier: AGTier?,
        groups: [AGQuotaGroup],
        sourceKind: AGAccountSourceKind? = nil,
        checkedAt: Date? = nil,
        statusMessage: String? = nil
    ) {
        self.email = email
        self.tier = tier
        self.groups = groups
        self.sourceKind = sourceKind
        self.checkedAt = checkedAt
        self.statusMessage = statusMessage
    }

    private var hasConsumerProQuotaWindows: Bool {
        if let gemini = groups.first(where: { $0.id.caseInsensitiveCompare("gemini") == .orderedSame }) {
            return gemini.fiveHour != nil && gemini.weekly != nil
        }
        return groups.contains { group in
            group.fiveHour != nil && group.weekly != nil
        }
    }

    var isPaid: Bool {
        if let tier {
            if tier.isPaid { return true }
            if tier.source == .paidTier { return false }
        }
        return hasConsumerProQuotaWindows
    }

    var badgeLabel: String {
        guard isPaid else { return "Free" }
        if let tier, tier.isPaid {
            return tier.badgeLabel
        }
        return "Google AI Pro"
    }

    /// Gemini group's worst remaining fraction (drives menu-bar aggregate).
    var geminiRemainingFraction: Double? {
        guard let g = groups.first(where: { $0.id == "gemini" }) else { return nil }
        return [g.fiveHour?.remainingFraction, g.weekly?.remainingFraction].compactMap { $0 }.min()
    }
    var geminiEarliestReset: Date? {
        guard let g = groups.first(where: { $0.id == "gemini" }) else { return nil }
        return [g.fiveHour?.validatedResetDate, g.weekly?.validatedResetDate].compactMap { $0 }.min()
    }

    /// Primary group's worst remaining fraction: falls back to 3p/first group if gemini is not present.
    var primaryRemainingFraction: Double? {
        if let geminiRemainingFraction { return geminiRemainingFraction }
        guard let g = groups.first else { return nil }
        return [g.fiveHour?.remainingFraction, g.weekly?.remainingFraction].compactMap { $0 }.min()
    }
    var primaryEarliestReset: Date? {
        if let geminiEarliestReset { return geminiEarliestReset }
        guard let g = groups.first else { return nil }
        return [g.fiveHour?.validatedResetDate, g.weekly?.validatedResetDate].compactMap { $0 }.min()
    }

    /// Calculates the average 5-hour Gemini remaining fraction across all accounts.
    static func averageFiveHourGeminiFraction(across accounts: [AGAccountQuota]) -> Double? {
        let fractions = accounts.compactMap { account in
            account.groups.first(where: { $0.id.caseInsensitiveCompare("gemini") == .orderedSame })?.fiveHour?.remainingFraction
        }
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0.0, +) / Double(fractions.count)
    }

    /// Calculates the average 5-hour Gemini remaining percent (0-100) across all accounts.
    static func averageFiveHourGeminiPercent(across accounts: [AGAccountQuota]) -> Int? {
        guard let avg = averageFiveHourGeminiFraction(across: accounts) else { return nil }
        return max(0, min(100, Int((avg * 100.0).rounded())))
    }

    /// Calculates the average weekly Gemini remaining fraction across all accounts.
    static func averageWeeklyGeminiFraction(across accounts: [AGAccountQuota]) -> Double? {
        let fractions = accounts.compactMap { account in
            account.groups.first(where: { $0.id.caseInsensitiveCompare("gemini") == .orderedSame })?.weekly?.remainingFraction
        }
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0.0, +) / Double(fractions.count)
    }

    /// Calculates the average weekly Gemini remaining percent (0-100) across all accounts.
    static func averageWeeklyGeminiPercent(across accounts: [AGAccountQuota]) -> Int? {
        guard let avg = averageWeeklyGeminiFraction(across: accounts) else { return nil }
        return max(0, min(100, Int((avg * 100.0).rounded())))
    }

    /// Calculates the average 5-hour 3P remaining fraction across all accounts.
    static func averageFiveHour3PFraction(across accounts: [AGAccountQuota]) -> Double? {
        let fractions = accounts.compactMap { account in
            account.groups.first(where: { $0.id.caseInsensitiveCompare("3p") == .orderedSame })?.fiveHour?.remainingFraction
        }
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0.0, +) / Double(fractions.count)
    }

    /// Calculates the average 5-hour 3P remaining percent (0-100) across all accounts.
    static func averageFiveHour3PPercent(across accounts: [AGAccountQuota]) -> Int? {
        guard let avg = averageFiveHour3PFraction(across: accounts) else { return nil }
        return max(0, min(100, Int((avg * 100.0).rounded())))
    }

    /// Calculates the average weekly 3P remaining fraction across all accounts.
    static func averageWeekly3PFraction(across accounts: [AGAccountQuota]) -> Double? {
        let fractions = accounts.compactMap { account in
            account.groups.first(where: { $0.id.caseInsensitiveCompare("3p") == .orderedSame })?.weekly?.remainingFraction
        }
        guard !fractions.isEmpty else { return nil }
        return fractions.reduce(0.0, +) / Double(fractions.count)
    }

    /// Calculates the average weekly 3P remaining percent (0-100) across all accounts.
    static func averageWeekly3PPercent(across accounts: [AGAccountQuota]) -> Int? {
        guard let avg = averageWeekly3PFraction(across: accounts) else { return nil }
        return max(0, min(100, Int((avg * 100.0).rounded())))
    }

    /// Effective 5-hour percentage to display in the menu bar:
    /// prioritizes Gemini 5h window, then falls back to 3P 5h window, then Gemini weekly, then 3P weekly.
    static func effectiveMenuBarFiveHourPercent(across accounts: [AGAccountQuota]) -> Int? {
        let proAccounts = accounts.filter(\.isPaid)
        let target = proAccounts.isEmpty ? accounts : proAccounts
        return averageFiveHourGeminiPercent(across: target)
            ?? averageFiveHour3PPercent(across: target)
            ?? averageWeeklyGeminiPercent(across: target)
            ?? averageWeekly3PPercent(across: target)
    }
}
struct AGProAggregateSummary: Sendable {
    let proAccountCount: Int
    let groups: [AGQuotaGroup]
}

enum AntigravityProAggregator {
    static func aggregate(accounts: [AGAccountQuota]) -> AGProAggregateSummary {
        let proAccounts = accounts.filter(\.isPaid)
        let targetAccounts = proAccounts.isEmpty ? accounts : proAccounts
        
        var groupIds: [String] = []
        for acc in targetAccounts {
            for g in acc.groups {
                if !groupIds.contains(g.id) {
                    groupIds.append(g.id)
                }
            }
        }
        groupIds.sort { a, b in
            func rank(_ id: String) -> Int {
                if id == "gemini" { return 0 }
                if id.hasPrefix("gemini-") { return 1 }
                if id == "3p" { return 2 }
                return 3
            }
            let ra = rank(a), rb = rank(b)
            if ra != rb { return ra < rb }
            return a < b
        }
        var aggregatedGroups: [AGQuotaGroup] = []
        
        for groupId in groupIds {
            let matchingGroups = targetAccounts.compactMap { acc in
                acc.groups.first(where: { $0.id == groupId })
            }
            guard !matchingGroups.isEmpty else { continue }
            
            let displayName = matchingGroups.first?.displayName ?? (groupId == "gemini" ? "Gemini Models" : (groupId == "gemini-argon" ? "Gemini 4 Argon" : "3P Models"))
            
            // 5-hour window
            let fiveHourWindows = matchingGroups.compactMap(\.fiveHour)
            let fiveHourFractions = fiveHourWindows.compactMap(\.remainingFraction)
            let fiveHourAvg = fiveHourFractions.isEmpty ? nil : (fiveHourFractions.reduce(0.0, +) / Double(fiveHourFractions.count))
            let fiveHourEarliestReset = fiveHourWindows.compactMap(\.validatedResetDate).min()
            
            let fiveHourWindow: AGWindow? = fiveHourAvg.map { frac in
                AGWindow(
                    kind: .fiveHour,
                    remainingFraction: frac,
                    resetTime: fiveHourEarliestReset,
                    description: nil
                )
            }
            
            // Weekly window
            let weeklyWindows = matchingGroups.compactMap(\.weekly)
            let weeklyFractions = weeklyWindows.compactMap(\.remainingFraction)
            let weeklyAvg = weeklyFractions.isEmpty ? nil : (weeklyFractions.reduce(0.0, +) / Double(weeklyFractions.count))
            let weeklyEarliestReset = weeklyWindows.compactMap(\.validatedResetDate).min()
            
            let weeklyWindow: AGWindow? = weeklyAvg.map { frac in
                AGWindow(
                    kind: .weekly,
                    remainingFraction: frac,
                    resetTime: weeklyEarliestReset,
                    description: nil
                )
            }
            
            aggregatedGroups.append(AGQuotaGroup(
                id: groupId,
                displayName: displayName,
                fiveHour: fiveHourWindow,
                weekly: weeklyWindow
            ))
        }
        
        return AGProAggregateSummary(proAccountCount: targetAccounts.count, groups: aggregatedGroups)
    }
}

extension AntigravityParser {
    /// `retrieveUserQuotaSummary` returns explicit `5h` / `weekly` buckets per model group
    /// (and newer buckets like `gemini-argon-wtu-weekly` may encode the window in `bucketId`).
    static func decodeQuotaGroups(from data: Data) throws -> [AGQuotaGroup] {
        let resp = try JSONDecoder().decode(AGQuotaSummaryResponse.self, from: data)
        return resp.groups.map { group in
            let byWindow = Dictionary(grouping: group.buckets, by: \.resolvedWindowKey)
            func window(_ key: String, _ kind: AGWindow.Kind) -> AGWindow? {
                guard let b = byWindow[key]?.first else { return nil }
                return AGWindow(
                    kind: kind,
                    remainingFraction: b.remainingFraction.map { min(1, max(0, $0)) },
                    resetTime: b.resetTime.flatMap(parseISO8601Flexible),
                    description: b.description
                )
            }
            return AGQuotaGroup(
                id: quotaGroupID(for: group),
                displayName: group.displayName,
                fiveHour: window("5h", .fiveHour),
                weekly: window("weekly", .weekly)
            )
        }
    }

    private static func quotaGroupID(for group: AGQuotaSummaryResponse.Group) -> String {
        guard let bucketId = group.buckets.first?.bucketId, !bucketId.isEmpty else {
            return group.displayName
        }
        for suffix in ["-wtu-weekly", "-wtu-5h", "-weekly", "-5h"] where bucketId.hasSuffix(suffix) {
            let prefix = String(bucketId.dropLast(suffix.count))
            if !prefix.isEmpty { return prefix }
        }
        return bucketId.components(separatedBy: "-").first ?? group.displayName
    }

    static func decodeTier(from data: Data) -> AGTier? {
        guard let info = try? JSONDecoder().decode(AGLoadCodeAssistResponse.self, from: data) else { return nil }
        if let paidTier = info.paidTier {
            return AGTier(id: paidTier.id, name: paidTier.name, source: .paidTier)
        }
        if let currentTier = info.currentTier {
            return AGTier(id: currentTier.id, name: currentTier.name, source: .currentTier)
        }
        return nil
    }

    static func formatAPIError(statusCode: Int, operation: String, data: Data) -> String {
        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = root["error"] as? [String: Any] {
            let message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let details = error["details"] as? [[String: Any]] ?? []
            var validationURL: String?
            for detail in details {
                if let metadata = detail["metadata"] as? [String: Any],
                   let url = metadata["validation_url"] as? String,
                   url.hasPrefix("https://") {
                    validationURL = url
                    break
                }
                if let links = detail["links"] as? [[String: Any]],
                   let url = links.compactMap({ $0["url"] as? String }).first(where: { $0.hasPrefix("https://") }) {
                    validationURL = url
                    break
                }
            }
            if let message, !message.isEmpty {
                if let validationURL {
                    return "HTTP \(statusCode): \(message) (\(validationURL))"
                }
                return "HTTP \(statusCode): \(message)"
            }
        }
        let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if statusCode == 403 {
            return raw.isEmpty ? "403 Forbidden – check Google auth" : "403 Forbidden – \(raw.prefix(200))"
        }
        return "\(operation) HTTP \(statusCode): \(raw.prefix(200))"
    }
}

private struct AGQuotaSummaryResponse: Decodable {
    struct Group: Decodable { let displayName: String; let buckets: [Bucket] }
    struct Bucket: Decodable {
        let bucketId: String
        let window: String?
        let resetTime: String?
        let remainingFraction: Double?
        let description: String?

        var resolvedWindowKey: String {
            if let window, !window.isEmpty { return window }
            if bucketId.hasSuffix("-5h") { return "5h" }
            if bucketId.hasSuffix("-weekly") { return "weekly" }
            return ""
        }
    }
    let groups: [Group]
}

private struct AGLoadCodeAssistResponse: Decodable {
    struct Tier: Decodable {
        let id: String
        let name: String
        let description: String?
    }
    let currentTier: Tier?
    let paidTier: Tier?
    let cloudaicompanionProject: String?
}

struct AGQuotaFetchResult: Sendable {
    let accounts: [AGAccountQuota]
    let orderedEmails: [String]
    let accountErrors: [String: String]
    let source: AGAccountSourceKind
    let observedAt: Date?

    init(
        accounts: [AGAccountQuota],
        orderedEmails: [String],
        accountErrors: [String: String] = [:],
        source: AGAccountSourceKind = .api,
        observedAt: Date? = nil
    ) {
        self.accounts = accounts
        self.orderedEmails = orderedEmails
        self.accountErrors = accountErrors
        self.source = source
        self.observedAt = observedAt
    }
}

/// Where an Antigravity credential's tokens live.
enum AGCredentialSource: Sendable {
    /// A cli-proxy-api auth file at `~/.cli-proxy-api/antigravity-*.json`.
    case cliProxy(URL)
    /// An OpenPulse-owned OAuth account, refresh token stored in Keychain via `AntigravityAccountService`.
    case openPulse
}

/// A discovered Antigravity account, merged from cli-proxy scan and OpenPulse in-app login.
struct AGCredential: Sendable {
    let email: String
    let source: AGCredentialSource
}

// MARK: - Decodable models (file-private)

private struct BrainMetadata: Decodable {
    let artifactType: String?
    let summary: String?
    let updatedAt: Date?
    let version: String?
}

private struct AGTranscriptEntry: Decodable {
    let type: String?
    let content: String?
    let createdAt: String?
    let model: String?
    let inputTokens: Int?
    let outputTokens: Int?
    let cacheReadTokens: Int?

    private enum CodingKeys: String, CodingKey {
        case type
        case content
        case createdAt = "created_at"
        case model
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case cacheReadTokens = "cache_read_tokens"
    }
}

private struct AntigravityAuthFile: Decodable {
    var accessToken: String
    let email: String?
    let refreshToken: String?
    let expired: String?
    let expiresIn: Int?
    let timestamp: Int?
    let type: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case email
        case refreshToken = "refresh_token"
        case expired
        case expiresIn = "expires_in"
        case timestamp
        case type
    }

    var isExpired: Bool {
        guard let expired,
              let date = parseISO8601Flexible(expired) else { return false }
        return Date() > date
    }
}

private struct AGTokenRefreshResponse: Decodable {
    let accessToken: String
    let expiresIn: Int
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
    }
}

private struct T3SettingsFile: Decodable {
    struct ProviderInstance: Decodable {
        let driver: String?
        let displayName: String?
        let enabled: Bool?
    }
    let providerInstances: [String: ProviderInstance]?
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private struct T3AntigravityCacheFile: Decodable {
    struct Auth: Decodable {
        let status: String?
        let type: String?
        let label: String?
    }
    struct Model: Decodable {
        let slug: String?
    }
    struct UsageLimits: Decodable {
        let checkedAt: String?
        let needsUsageAccess: Bool?
        let windows: [Window]?
    }
    struct Window: Decodable {
        let id: String
        let kind: String?
        let label: String?
        let usedPercent: Double?
        let resetsAt: String?
        let windowDurationMins: Int?
    }

    let instanceId: String?
    let displayName: String?
    let enabled: Bool?
    let status: String?
    let checkedAt: String?
    let auth: Auth?
    let models: [Model]?
    let usageLimits: UsageLimits?
}

// MARK: - Errors

enum AntigravityError: Error, LocalizedError {
    case noAuthFile
    case noT3Cache
    case tokenParseFailure
    case apiFailed(String)

    var errorDescription: String? {
        switch self {
        case .noAuthFile: "Antigravity auth file not found in ~/.cli-proxy-api/"
        case .noT3Cache: String(localized: "未在 ~/.t3/caches 中找到有效的 T3 Code Antigravity 额度缓存。")
        case .tokenParseFailure: "Could not parse access_token from Antigravity auth file."
        case .apiFailed(let msg): "Antigravity API error: \(msg)"
        }
    }
}
