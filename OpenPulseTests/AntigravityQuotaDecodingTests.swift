import Testing
import Foundation
@testable import OpenPulse

struct AntigravityQuotaDecodingTests {
    @Test @MainActor func antigravityPollsEveryThreeMinutes() {
        #expect(DataSyncService.defaultPollInterval[.antigravity] == 180)
    }

    private let summaryJSON = """
    {"groups":[
      {"displayName":"Gemini Models","buckets":[
        {"bucketId":"gemini-weekly","window":"weekly","resetTime":"2999-07-16T02:49:09Z","remainingFraction":0.7138273,"description":"weekly prose"},
        {"bucketId":"gemini-5h","window":"5h","resetTime":"2999-07-10T06:42:14Z","remainingFraction":0.5812507,"description":"5h prose"}]},
      {"displayName":"Claude and GPT models","buckets":[
        {"bucketId":"3p-weekly","window":"weekly","resetTime":"2999-07-16T05:52:06Z","remainingFraction":0.66538054},
        {"bucketId":"3p-5h","window":"5h","resetTime":"2999-07-10T07:40:22Z","remainingFraction":1}]}]}
    """.data(using: .utf8)!

    @Test func decodesTwoGroupsWithBothWindows() throws {
        let groups = try AntigravityParser.decodeQuotaGroups(from: summaryJSON)
        #expect(groups.count == 2)
        let gemini = try #require(groups.first { $0.displayName == "Gemini Models" })
        #expect(gemini.id == "gemini")
        #expect(gemini.fiveHour?.kind == .fiveHour)
        #expect(gemini.fiveHour?.remainingFraction == 0.5812507)
        #expect(gemini.fiveHour?.description == "5h prose")
        #expect(gemini.weekly?.remainingFraction == 0.7138273)
        #expect(gemini.weekly?.validatedResetDate != nil)   // year 2999 = future
        let thirdParty = try #require(groups.first { $0.id == "3p" })
        #expect(thirdParty.fiveHour?.remainingFraction == 1)
        #expect(thirdParty.fiveHour?.description == nil)
    }

    @Test func percentTextAndClamp() throws {
        let groups = try AntigravityParser.decodeQuotaGroups(from: summaryJSON)
        let gemini = try #require(groups.first { $0.id == "gemini" })
        #expect(gemini.fiveHour?.remainingPercentText == "58%")
    }

    @Test func formatAPIErrorExtractsMessageAndValidationURL() {
        let payload = """
        {
          "error": {
            "code": 403,
            "message": "Verify your account to continue.",
            "status": "PERMISSION_DENIED",
            "details": [
              {
                "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                "reason": "VALIDATION_REQUIRED",
                "metadata": {
                  "validation_url": "https://accounts.google.com/signin/continue?sarp=1"
                }
              }
            ]
          }
        }
        """.data(using: .utf8)!
        let formatted = AntigravityParser.formatAPIError(
            statusCode: 403,
            operation: "retrieveUserQuotaSummary",
            data: payload
        )
        #expect(formatted == "HTTP 403: Verify your account to continue. (https://accounts.google.com/signin/continue?sarp=1)")
    }

    @Test func tierFreeVsPaid() {
        let free = AntigravityParser.decodeTier(from: #"{"currentTier":{"id":"free-tier","name":"Antigravity"}}"#.data(using: .utf8)!)
        #expect(free?.isPaid == false)
        #expect(free?.source == .currentTier)
        #expect(free?.badgeLabel == "Free")
        let paid = AntigravityParser.decodeTier(from: #"{"currentTier":{"id":"legacy-tier","name":"Google AI Pro"}}"#.data(using: .utf8)!)
        #expect(paid?.isPaid == true)
        #expect(paid?.source == .currentTier)
        #expect(paid?.badgeLabel == "Google AI Pro")
        let paidFromPaidTier = AntigravityParser.decodeTier(from: #"{"currentTier":{"id":"free-tier","name":"Antigravity"},"paidTier":{"id":"g1-pro-tier","name":"Google AI Pro"}}"#.data(using: .utf8)!)
        #expect(paidFromPaidTier?.isPaid == true)
        #expect(paidFromPaidTier?.source == .paidTier)
        #expect(paidFromPaidTier?.badgeLabel == "Google AI Pro")
        let starterFromPaidTier = AntigravityParser.decodeTier(from: #"{"currentTier":{"id":"free-tier","name":"Antigravity"},"paidTier":{"id":"free-tier","name":"Antigravity Starter Quota"}}"#.data(using: .utf8)!)
        #expect(starterFromPaidTier?.isPaid == false)
        #expect(starterFromPaidTier?.source == .paidTier)
        #expect(starterFromPaidTier?.badgeLabel == "Free")
    }

    @Test func authoritativeFreePaidTierRemainsFreeDespite3PFiveHourWindow() {
        let starterTier = AntigravityParser.decodeTier(
            from: #"{"currentTier":{"id":"free-tier","name":"Antigravity"},"paidTier":{"id":"free-tier","name":"Antigravity Starter Quota"}}"#.data(using: .utf8)!
        )
        let groups = [
            AGQuotaGroup(
                id: "gemini",
                displayName: "Gemini Models",
                fiveHour: nil,
                weekly: AGWindow(kind: .weekly, remainingFraction: 1.0, resetTime: nil, description: nil)
            ),
            AGQuotaGroup(
                id: "3p",
                displayName: "Claude and GPT models",
                fiveHour: AGWindow(kind: .fiveHour, remainingFraction: 1.0, resetTime: nil, description: nil),
                weekly: AGWindow(kind: .weekly, remainingFraction: 1.0, resetTime: nil, description: nil)
            )
        ]
        let account = AGAccountQuota(email: "starter@example.com", tier: starterTier, groups: groups)
        #expect(!account.isPaid)
        #expect(account.badgeLabel == "Free")
    }

    @Test func authoritativeFreePaidTierIsNotOverriddenByAnyQuotaWindows() {
        let starterTier = AGTier(id: "free-tier", name: "Antigravity Starter Quota", source: .paidTier)
        let groups = [
            AGQuotaGroup(
                id: "3p",
                displayName: "Claude and GPT models",
                fiveHour: AGWindow(kind: .fiveHour, remainingFraction: 1.0, resetTime: nil, description: nil),
                weekly: AGWindow(kind: .weekly, remainingFraction: 1.0, resetTime: nil, description: nil)
            )
        ]
        let account = AGAccountQuota(email: "starter@example.com", tier: starterTier, groups: groups)
        #expect(!account.isPaid)
        #expect(account.badgeLabel == "Free")
    }

    @Test func legacyCachedStarterAccountWithWeeklyOnlyGeminiAnd3P5hRemainsFree() throws {
        // Simulates a cached AGAccountQuota saved before AGTier.source existed.
        let cachedJSON = """
        {
          "email": "starter@example.com",
          "tier": {"id": "free-tier", "name": "Antigravity Starter Quota"},
          "groups": [
            {
              "id": "gemini",
              "displayName": "Gemini Models",
              "weekly": {"kind": "weekly", "remainingFraction": 1.0}
            },
            {
              "id": "3p",
              "displayName": "Claude and GPT models",
              "fiveHour": {"kind": "fiveHour", "remainingFraction": 1.0},
              "weekly": {"kind": "weekly", "remainingFraction": 1.0}
            }
          ]
        }
        """.data(using: .utf8)!
        let account = try JSONDecoder().decode(AGAccountQuota.self, from: cachedJSON)
        #expect(account.tier?.source == nil)
        #expect(!account.isPaid)
        #expect(account.badgeLabel == "Free")
    }

    @Test func single3PGroupWithBothWindowsIsGoogleAIPro() {
        let single3P = [
            AGQuotaGroup(
                id: "3p",
                displayName: "Claude and GPT models",
                fiveHour: AGWindow(kind: .fiveHour, remainingFraction: 1.0, resetTime: nil, description: nil),
                weekly: AGWindow(kind: .weekly, remainingFraction: 0.8, resetTime: nil, description: nil)
            )
        ]
        let account = AGAccountQuota(
            email: "pro@example.com",
            tier: AGTier(id: "free-tier", name: "Antigravity"),
            groups: single3P
        )
        #expect(account.isPaid)
        #expect(account.badgeLabel == "Google AI Pro")
    }

    @Test func single3PGroupWithWeeklyOnlyRemainsFree() {
        let weeklyOnly3P = [
            AGQuotaGroup(
                id: "3p",
                displayName: "Claude and GPT models",
                fiveHour: nil,
                weekly: AGWindow(kind: .weekly, remainingFraction: 0.8, resetTime: nil, description: nil)
            )
        ]
        let account = AGAccountQuota(
            email: "free@example.com",
            tier: AGTier(id: "free-tier", name: "Antigravity"),
            groups: weeklyOnly3P
        )
        #expect(!account.isPaid)
        #expect(account.badgeLabel == "Free")
    }

    @Test func completeConsumerQuotaWindowsAreGoogleAIPro() throws {
        let groups = try AntigravityParser.decodeQuotaGroups(from: summaryJSON)
        let account = AGAccountQuota(
            email: "pro@example.com",
            tier: AGTier(id: "free-tier", name: "Antigravity"),
            groups: groups
        )

        #expect(account.isPaid)
        #expect(account.badgeLabel == "Google AI Pro")
    }

    @Test func incompleteFreeQuotaWindowsRemainFree() throws {
        let groups = try AntigravityParser.decodeQuotaGroups(from: summaryJSON)
        let weeklyOnly = groups.map { group in
            AGQuotaGroup(
                id: group.id,
                displayName: group.displayName,
                fiveHour: nil,
                weekly: group.weekly
            )
        }
        let account = AGAccountQuota(
            email: "free@example.com",
            tier: AGTier(id: "free-tier", name: "Antigravity"),
            groups: weeklyOnly
        )

        #expect(!account.isPaid)
        #expect(account.badgeLabel == "Free")
    }

    @Test func nonFreeTierRemainsPaidWithoutQuotaWindows() {
        let account = AGAccountQuota(
            email: "standard@example.com",
            tier: AGTier(id: "standard-tier", name: "Antigravity"),
            groups: []
        )

        #expect(account.isPaid)
        #expect(account.badgeLabel == "Google AI Pro")
    }

    @Test func pastResetReturnsNilForBothWindows() {
        let past = Date().addingTimeInterval(-3600)
        let daily = AGWindow(kind: .fiveHour, remainingFraction: 0.5, resetTime: past, description: nil)
        #expect(daily.validatedResetDate == nil)

        let weekly = AGWindow(kind: .weekly, remainingFraction: 0.5, resetTime: past, description: nil)
        #expect(weekly.validatedResetDate == nil)
    }

    @Test func futureResetReturnsDateForBothWindows() {
        let future = Date().addingTimeInterval(3600)
        let daily = AGWindow(kind: .fiveHour, remainingFraction: 0.5, resetTime: future, description: nil)
        #expect(daily.validatedResetDate != nil)

        let weekly = AGWindow(kind: .weekly, remainingFraction: 0.5, resetTime: future, description: nil)
        #expect(weekly.validatedResetDate != nil)
    }

    @Test func resetCountdownFormat() {
        let future = Date().addingTimeInterval(3600)
        let daily = AGWindow(kind: .fiveHour, remainingFraction: 0.5, resetTime: future, description: nil)
        #expect(daily.resetCountdown != nil)
        // HH:mm format — no slash (date separator) in output
        #expect(daily.resetCountdown?.contains("/") == false)

        let weekly = AGWindow(kind: .weekly, remainingFraction: 0.5, resetTime: future, description: nil)
        #expect(weekly.resetCountdown != nil)
        // MM/dd HH:mm format — must contain slash
        #expect(weekly.resetCountdown?.contains("/") == true)
    }

    @Test func decodesGeminiArgonWithoutExplicitWindowField() throws {
        let payload = """
        {"groups":[
          {"displayName":"Gemini Models","buckets":[
            {"bucketId":"gemini-weekly","window":"weekly","resetTime":"2999-07-16T02:49:09Z","remainingFraction":0.7},
            {"bucketId":"gemini-5h","window":"5h","resetTime":"2999-07-10T06:42:14Z","remainingFraction":0.9}]},
          {"displayName":"Gemini 4 Argon","buckets":[
            {"bucketId":"gemini-argon-wtu-weekly","resetTime":"2999-07-16T02:49:09Z","remainingFraction":0.42}]},
          {"displayName":"Claude and GPT models","buckets":[
            {"bucketId":"3p-weekly","window":"weekly","resetTime":"2999-07-16T05:52:06Z","remainingFraction":1},
            {"bucketId":"3p-5h","window":"5h","resetTime":"2999-07-10T07:40:22Z","remainingFraction":1}]}]}
        """.data(using: .utf8)!

        let groups = try AntigravityParser.decodeQuotaGroups(from: payload)
        #expect(groups.map(\.id) == ["gemini", "gemini-argon", "3p"])
        let argon = try #require(groups.first { $0.id == "gemini-argon" })
        #expect(argon.displayName == "Gemini 4 Argon")
        #expect(argon.fiveHour == nil)
        #expect(argon.weekly?.remainingFraction == 0.42)
    }

    @Test func apiUserAgentMeetsCliMinimumVersion() {
        #expect(AntigravityParser.apiUserAgent.hasPrefix("antigravity/cli/"))
        let versionPart = AntigravityParser.apiUserAgent
            .dropFirst("antigravity/cli/".count)
            .split(separator: " ")
            .first ?? ""
        let parts = versionPart.split(separator: ".").compactMap { Int($0) }
        #expect(parts.count >= 2)
        let isAtLeast1_3 = parts[0] > 1 || (parts[0] == 1 && parts[1] >= 3)
        #expect(isAtLeast1_3)
    }

    @Test func parsesT3CacheQuotasDisambiguatesNamesAndSkipsUnauthenticated() throws {
        let cachesDir = FileManager.default.temporaryDirectory.appending(path: "OpenPulse-T3Cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cachesDir) }
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)

        let now = try #require(parseISO8601Flexible("2026-12-09T01:30:00.000Z"))

        let primary = """
        {
          "instanceId": "antigravity",
          "displayName": "Work A",
          "enabled": true,
          "auth": { "status": "authenticated", "type": "oauth-personal" },
          "checkedAt": "2026-12-09T01:25:28.076Z",
          "usageLimits": {
            "checkedAt": "2026-12-09T01:25:22.416Z",
            "windows": [
              { "id": "3p-weekly", "kind": "weekly", "label": "Claude and GPT models · Weekly", "usedPercent": 31.0, "windowDurationMins": 10080 },
              { "id": "3p-5h", "kind": "session", "label": "Claude and GPT models · 5-hour", "usedPercent": 0.0, "windowDurationMins": 300 },
              { "id": "gemini-5h", "kind": "session", "label": "Gemini Models · 5-hour", "usedPercent": 25.0, "resetsAt": "2026-12-09T06:25:22.000Z", "windowDurationMins": 300 },
              { "id": "gemini-weekly", "kind": "weekly", "label": "Gemini Models · Weekly", "usedPercent": 10.0, "resetsAt": "2026-12-16T01:25:22.000Z", "windowDurationMins": 10080 }
            ]
          }
        }
        """
        let duplicateA = """
        {
          "instanceId": "antigravity-2",
          "displayName": "Shared Name",
          "enabled": true,
          "auth": { "status": "authenticated" },
          "models": [{ "slug": "gemini-4-hydrogen" }],
          "usageLimits": {
            "checkedAt": "2026-12-09T01:26:00.000Z",
            "windows": [
              { "id": "gemini-5h", "kind": "session", "label": "Gemini Models · 5-hour", "usedPercent": 40.0, "windowDurationMins": 300 },
              { "id": "gemini-weekly", "kind": "weekly", "label": "Gemini Models · Weekly", "usedPercent": 10.0, "windowDurationMins": 10080 }
            ]
          }
        }
        """
        let duplicateB = """
        {
          "instanceId": "antigravity-3",
          "displayName": "Shared Name",
          "enabled": true,
          "auth": { "status": "authenticated" },
          "usageLimits": {
            "checkedAt": "2026-12-09T01:27:00.000Z",
            "windows": [
              { "id": "gemini-5h", "kind": "session", "label": "Gemini Models · 5-hour", "usedPercent": 50.0, "windowDurationMins": 300 }
            ]
          }
        }
        """
        let disabled = """
        {
          "instanceId": "antigravity-disabled",
          "displayName": "Disabled",
          "enabled": false,
          "auth": { "status": "authenticated" },
          "usageLimits": {
            "checkedAt": "2026-12-09T01:28:00.000Z",
            "windows": [{ "id": "gemini-5h", "kind": "session", "label": "Gemini Models · 5-hour", "usedPercent": 0.0 }]
          }
        }
        """
        let unauthenticated = """
        {
          "instanceId": "antigravity-unauth",
          "displayName": "Unauth",
          "enabled": true,
          "auth": { "status": "unauthenticated" },
          "usageLimits": {
            "checkedAt": "2026-12-09T01:28:00.000Z",
            "windows": [{ "id": "gemini-5h", "kind": "session", "label": "Gemini Models · 5-hour", "usedPercent": 0.0 }]
          }
        }
        """

        let needsUsageAccess = """
        {
          "instanceId": "antigravity-needs-access",
          "displayName": "Needs Access",
          "enabled": true,
          "auth": { "status": "authenticated" },
          "models": [{ "slug": "gemini-4-hydrogen" }],
          "usageLimits": {
            "checkedAt": "2026-12-09T01:28:00.000Z",
            "needsUsageAccess": true,
            "windows": []
          }
        }
        """

        try Data(primary.utf8).write(to: cachesDir.appending(path: "antigravity.json"))
        try Data(duplicateA.utf8).write(to: cachesDir.appending(path: "antigravity-2.json"))
        try Data(duplicateB.utf8).write(to: cachesDir.appending(path: "antigravity-3.json"))
        try Data(needsUsageAccess.utf8).write(to: cachesDir.appending(path: "antigravity-needs-access.json"))
        try Data(disabled.utf8).write(to: cachesDir.appending(path: "antigravity-disabled.json"))
        try Data(unauthenticated.utf8).write(to: cachesDir.appending(path: "antigravity-unauth.json"))
        try Data("{}".utf8).write(to: cachesDir.appending(path: "codex.json"))

        let snapshot = AntigravityParser.parseT3CacheQuotas(in: cachesDir, now: now)
        #expect(snapshot.isFresh == true)
        #expect(snapshot.accounts.count == 4)
        #expect(snapshot.accounts.map(\.email) == ["Work A", "Shared Name (antigravity-2)", "Shared Name (antigravity-3)", "Needs Access"])

        let needsAccessAccount = try #require(snapshot.accounts.last)
        #expect(needsAccessAccount.groups.isEmpty)
        #expect(needsAccessAccount.isPaid == false)
        #expect(needsAccessAccount.statusMessage != nil)

        let workA = try #require(snapshot.accounts.first)
        #expect(workA.isFromT3Cache == true)
        #expect(workA.isPaid == true)
        #expect(workA.badgeLabel == "Google AI Pro")
        #expect(workA.groups.map(\.id) == ["gemini", "3p"])
        #expect(workA.groups[0].displayName == "Gemini Models")
        #expect(workA.groups[0].fiveHour?.remainingFraction == 0.75)
        #expect(workA.groups[0].weekly?.remainingFraction == 0.9)
        #expect(workA.groups[1].displayName == "Claude and GPT models")
        #expect(workA.groups[1].fiveHour?.remainingFraction == 1.0)
        #expect(workA.groups[1].weekly?.remainingFraction == 0.69)

        let freeAccount = try #require(snapshot.accounts.dropFirst().first)
        #expect(freeAccount.isFromT3Cache == true)
        #expect(freeAccount.isPaid == false)
        #expect(freeAccount.badgeLabel == "Free")

        let staleSnapshot = AntigravityParser.parseT3CacheQuotas(in: cachesDir, now: now.addingTimeInterval(20 * 60))
        #expect(staleSnapshot.isFresh == false)
        #expect(staleSnapshot.accounts.count == 4)

        // When T3 settings.json defines providerInstances, deleted or disabled instances
        // are filtered out even if their old cache files remain in ~/.t3/caches.
        let settingsURL = cachesDir.appending(path: "settings.json")
        let settingsJSON = """
        {
          "providerInstances": {
            "antigravity": { "driver": "antigravity", "displayName": "Work A Renamed", "enabled": true },
            "antigravity-2": { "driver": "antigravity", "displayName": "Shared Name", "enabled": false }
          }
        }
        """
        try Data(settingsJSON.utf8).write(to: settingsURL)

        let filteredSnapshot = AntigravityParser.parseT3CacheQuotas(in: cachesDir, settingsURL: settingsURL, now: now)
        #expect(filteredSnapshot.accounts.map(\.email) == ["Work A Renamed"])
    }

    @Test func fetchAllAccountQuotasRespectsQuotaSourceMode() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "OpenPulse-AGMode-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cachesDir = root.appending(path: "t3-caches")
        let proxyDir = root.appending(path: "empty-proxy")
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: proxyDir, withIntermediateDirectories: true)

        let cacheJSON = """
        {
          "instanceId": "antigravity",
          "displayName": "T3 Primary",
          "enabled": true,
          "auth": { "status": "authenticated" },
          "usageLimits": {
            "checkedAt": "2026-12-09T01:25:00.000Z",
            "windows": [
              { "id": "gemini-5h", "kind": "session", "label": "Gemini Models · 5-hour", "usedPercent": 20.0, "windowDurationMins": 300 }
            ]
          }
        }
        """
        try Data(cacheJSON.utf8).write(to: cachesDir.appending(path: "antigravity.json"))

        let parser = AntigravityParser(
            brainDir: root.appending(path: "brain"),
            proxyDir: proxyDir,
            t3CachesDir: cachesDir,
            accountService: nil
        )
        let freshNow = try #require(parseISO8601Flexible("2026-12-09T01:30:00.000Z"))

        let autoResult = try await parser.fetchAllAccountQuotas(mode: .auto, now: freshNow)
        #expect(autoResult.source == .t3Cache)
        #expect(autoResult.accounts.map(\.email) == ["T3 Primary"])

        let t3OnlyResult = try await parser.fetchAllAccountQuotas(mode: .t3CacheOnly, now: freshNow)
        #expect(t3OnlyResult.source == .t3Cache)
        #expect(t3OnlyResult.accounts.count == 1)

        // Even when stale, .auto falls back to T3 cache if no API credentials exist.
        let staleAutoResult = try await parser.fetchAllAccountQuotas(mode: .auto, now: freshNow.addingTimeInterval(3600))
        #expect(staleAutoResult.source == .t3Cache)
        #expect(staleAutoResult.accounts.count == 1)

        // .apiOnly bypasses T3 cache and fails with noAuthFile when proxy/keychain are empty.
        do {
            _ = try await parser.fetchAllAccountQuotas(mode: .apiOnly, now: freshNow)
            Issue.record("Expected noAuthFile in apiOnly mode")
        } catch AntigravityError.noAuthFile {
            // Expected
        }
    }
}
