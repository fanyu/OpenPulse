import Foundation
import Testing
@testable import OpenPulse

struct WorkBuddyParserTests {
    @Test func parsesSessionDeduplicatesMessageIdAndMergesSubagents() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "openpulse-wb-test-\(UUID().uuidString)")
        let projectsDir = root.appending(path: "projects")
        let projectDir = projectsDir.appending(path: "-Users-demo-app")
        let subagentsDir = projectDir.appending(path: "sess-1/subagents")
        try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let mainJSONL = """
        {"type":"session-meta","sessionId":"sess-1","timestamp":\(nowMs - 5000)}
        {"type":"message","role":"user","sessionId":"sess-1","timestamp":\(nowMs - 4000),"content":[{"type":"input_text","text":"Fix login bug"}]}
        {"type":"ai-title","aiTitle":"Fix OAuth login flow","timestamp":\(nowMs - 3000)}
        {"type":"reasoning","timestamp":\(nowMs - 2500),"providerData":{"messageId":"m-1","model":"glm-5.3","usage":{"inputTokens":1000,"outputTokens":100,"inputTokensDetails":[{"cached_tokens":400}]},"rawUsage":{"cache_read_input_tokens":400,"cache_creation_input_tokens":100,"credit":0.5}}}
        {"type":"message","role":"assistant","timestamp":\(nowMs - 2000),"providerData":{"messageId":"m-1","model":"glm-5.3","usage":{"inputTokens":1000,"outputTokens":250,"inputTokensDetails":[{"cached_tokens":400}]},"rawUsage":{"cache_read_input_tokens":400,"cache_creation_input_tokens":100,"credit":1.25}}}
        """
        try mainJSONL.write(to: projectDir.appending(path: "sess-1.jsonl"), atomically: true, encoding: .utf8)

        let sidecarMeta = """
        {"cwd":"/Users/demo/app"}
        """
        try sidecarMeta.write(to: projectDir.appending(path: "sess-1.meta.json"), atomically: true, encoding: .utf8)

        let subJSONL = """
        {"type":"message","role":"assistant","timestamp":\(nowMs - 1000),"providerData":{"messageId":"sub-1","requestModelId":"deepseek-v4.1-flash","usage":{"inputTokens":600,"outputTokens":150,"inputTokensDetails":[{"cached_tokens":200}]},"rawUsage":{"credit":0.25}}}
        """
        try subJSONL.write(to: subagentsDir.appending(path: "agent-a.jsonl"), atomically: true, encoding: .utf8)

        let parser = WorkBuddyParser(projectRoots: [projectsDir])
        let (sessions, summary) = try await parser.parseSessionsAndSummary(since: nil)

        #expect(sessions.count == 1)
        let session = try #require(sessions.first)
        #expect(session.tool == .workbuddy)
        #expect(session.id == WorkBuddyParser.deterministicUUID(for: "sess-1"))
        #expect(session.taskDescription == "Fix OAuth login flow")
        #expect(session.cwd == "/Users/demo/app")
        // Main turn m-1 (deduped): uncached input = 1000 - 400 - 100 = 500, output = 250, cacheRead = 400, cacheWrite = 100
        // Subagent turn sub-1: uncached input = 600 - 200 = 400, output = 150, cacheRead = 200, cacheWrite = 0
        #expect(session.inputTokens == 900)
        #expect(session.outputTokens == 400)
        #expect(session.cacheReadTokens == 600)
        #expect(session.cacheWriteTokens == 100)

        #expect(summary.sessionCount == 1)
        #expect(summary.totalTokens == 1300)
        #expect(summary.todayTokens == 1300)
        #expect(abs(summary.totalCredits - 1.5) < 0.0001)
        #expect(abs(summary.todayCredits - 1.5) < 0.0001)
    }

    @Test func deduplicatesSymlinkedProjectRoots() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "openpulse-wb-symlink-\(UUID().uuidString)")
        let realProjects = root.appending(path: "real/projects")
        let projectDir = realProjects.appending(path: "proj")
        let linkProjects = root.appending(path: "link-projects")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkProjects, withDestinationURL: realProjects)
        defer { try? FileManager.default.removeItem(at: root) }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let line = """
        {"type":"message","role":"assistant","sessionId":"dup-1","timestamp":\(nowMs),"providerData":{"messageId":"m-1","model":"glm-5.3","usage":{"inputTokens":300,"outputTokens":100},"rawUsage":{"credit":0.5}}}
        """
        try line.write(to: projectDir.appending(path: "dup-1.jsonl"), atomically: true, encoding: .utf8)

        let parser = WorkBuddyParser(projectRoots: [realProjects, linkProjects])
        let (sessions, summary) = try await parser.parseSessionsAndSummary(since: nil)

        #expect(sessions.count == 1)
        #expect(summary.totalTokens == 400)
        #expect(abs(summary.totalCredits - 0.5) < 0.0001)
    }

    @Test func sessionSourceDiscoveryClassifiesWorkBuddyProjectsSeparatelyFromClaude() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "openpulse-wb-discover-\(UUID().uuidString)")
        let projectsDir = root.appending(path: "projects")
        let projectDir = projectsDir.appending(path: "workspace")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let sample = """
        {"type":"session-meta","sessionId":"wb-discover-1","timestamp":1767000000000}
        {"type":"message","role":"assistant","providerData":{"messageId":"m-1","usage":{"inputTokens":10,"outputTokens":5}}}
        """
        try sample.write(to: projectDir.appending(path: "wb-discover-1.jsonl"), atomically: true, encoding: .utf8)

        let sniffed = SessionSourceDiscovery.sniffSources(at: projectsDir)
        #expect(sniffed.count == 1)
        #expect(sniffed.first?.format == .workbuddyProjects)
    }

    @Test @MainActor func workBuddyDefaultsToManualOnlyPollAndSupportsQuotaDisplay() {
        #expect(Tool.workbuddy.supportsQuota == true)
        #expect(Tool.workbuddy.supportsMenuBarFiveHourDisplay == true)
        #expect(DataSyncService.defaultPollInterval[.workbuddy] == 0)
        #expect(DataSyncService.pollIntervalOptions(for: .workbuddy).contains(0))
    }

    @Test func decodesSummarySnapshotAndEarliestActiveCycleEndTime() throws {
        let summaryJSON = """
        {
          "code": 0,
          "msg": "success",
          "data": {
            "TotalCredits": "2450.5",
            "SubscriptionPackageCode": "pro_monthly",
            "SubscriptionPackageName": "Pro",
            "IsPaidUser": true,
            "CreditGroups": [
              {
                "Kind": "plan_base",
                "Name": "套餐基础",
                "CycleTotalCapacity": "3000",
                "CycleRemainCapacity": "2250",
                "CycleUsedCapacity": "750",
                "CycleFrozenCapacity": "0",
                "CapacityUnit": "credits"
              },
              {
                "Kind": "plan_bonus",
                "Name": "套餐赠送",
                "CycleTotalCapacity": "500",
                "CycleRemainCapacity": "200.5",
                "CycleUsedCapacity": "299.5",
                "CycleFrozenCapacity": "0",
                "CapacityUnit": "credits"
              },
              {
                "Kind": "model_exclusive",
                "Name": "专属模型",
                "CycleTotalCapacity": "1000",
                "CycleRemainCapacity": "1000",
                "CycleUsedCapacity": "0",
                "CycleFrozenCapacity": "0",
                "CapacityUnit": "credits"
              }
            ]
          }
        }
        """
        let resourceJSON = """
        {
          "code": 0,
          "data": {
            "Response": {
              "Data": {
                "Accounts": [
                  {"Status": 3, "CycleCapacitySize": 1000, "CycleEndTime": "2026-12-31 23:59:59"},
                  {"Status": 0, "CycleCapacitySize": 3000, "CycleEndTime": "2027-01-15 00:00:00"},
                  {"Status": 0, "CycleCapacitySize": 500, "CycleEndTime": "2027-02-01 00:00:00"}
                ]
              }
            }
          }
        }
        """
        let now = try #require(WorkBuddyQuotaClient.parseBillingDate("2026-12-30 14:00:00", timeZone: TimeZone(identifier: "Asia/Shanghai")))
        let snapshot = try WorkBuddyQuotaClient.decodeSummarySnapshot(
            summaryData: Data(summaryJSON.utf8),
            resourceData: Data(resourceJSON.utf8),
            isOversea: false,
            accountLabel: "tester",
            now: now
        )

        #expect(snapshot.planDisplayName == "Pro")
        #expect(abs(snapshot.totalCredits - 2450.5) < 0.001)
        // General groups exclude model_exclusive: (2250 + 200.5) / (3000 + 500) = 2450.5 / 3500 = 70.014%
        #expect(abs(snapshot.generalTotalCredits - 3500) < 0.001)
        #expect(abs(snapshot.generalRemainingCredits - 2450.5) < 0.001)
        #expect(snapshot.remainingPercent == 70)
        // Active status==0 earliest CycleEndTime should be 2027-01-15 (skipping status==3)
        let expectedReset = try #require(WorkBuddyQuotaClient.parseBillingDate("2027-01-15 00:00:00", timeZone: TimeZone(identifier: "Asia/Shanghai")))
        #expect(snapshot.resetAt == expectedReset)
    }

    @Test func detectsEncryptedAuthFileWithoutCrashing() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "openpulse-wb-auth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let encryptedJSON = """
        {
          "account": {"uid": "u-1"},
          "auth": {"accessToken": {"$wbEncrypted": 1, "envelope": "abc"}}
        }
        """
        try encryptedJSON.write(to: dir.appending(path: "workbuddy-desktop.info"), atomically: true, encoding: .utf8)

        let client = WorkBuddyQuotaClient(authDir: dir)
        do {
            _ = try await client.readLocalCredentials()
            Issue.record("Expected encryptedAuthFile error")
        } catch let error as WorkBuddyQuotaError {
            if case .encryptedAuthFile = error {
                // expected
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        }
    }
}
