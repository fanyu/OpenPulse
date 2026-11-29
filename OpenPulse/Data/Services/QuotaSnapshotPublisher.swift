import CloudKit
import CryptoKit
import Foundation
import Security

struct QuotaSnapshotPublishState: Codable, Equatable {
    let lastHash: String
    let lastPublishedAt: Date
}

actor QuotaSnapshotPublishStore {
    private let userDefaults: UserDefaults
    private let key: String

    init(userDefaults: UserDefaults = .standard, key: String = "quotaSnapshot.publish.state.v3") {
        self.userDefaults = userDefaults
        self.key = key
    }

    func load() -> QuotaSnapshotPublishState? {
        guard let data = userDefaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(QuotaSnapshotPublishState.self, from: data)
    }

    func save(_ state: QuotaSnapshotPublishState) {
        userDefaults.set(try? JSONEncoder().encode(state), forKey: key)
    }
}

actor QuotaSnapshotPublisher {
    private static let sharedContainerIdentifier = QuotaSnapshotStorageConfig.cloudKitContainerIdentifier
    private static let sharedKeyValueKey = QuotaSnapshotStorageConfig.keyValueStoreKey

    private let saveRecord: (@Sendable (CKRecord) async throws -> Void)?
    private let publishStore: QuotaSnapshotPublishStore
    private let keyValueStore: NSUbiquitousKeyValueStore
    private let now: @Sendable () -> Date

    init(
        database: CKDatabase? = nil,
        saveRecord: (@Sendable (CKRecord) async throws -> Void)? = nil,
        publishStore: QuotaSnapshotPublishStore = QuotaSnapshotPublishStore(),
        keyValueStore: NSUbiquitousKeyValueStore = .default,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        if let saveRecord {
            self.saveRecord = saveRecord
        } else if let database {
            self.saveRecord = { record in
                try await Self.upsertCloudRecord(record) { records, policy in
                    let result = try await database.modifyRecords(
                        saving: records,
                        deleting: [],
                        savePolicy: policy,
                        atomically: true
                    )
                    return result.saveResults
                }
            }
        } else {
            self.saveRecord = nil
        }
        self.publishStore = publishStore
        self.keyValueStore = keyValueStore
        self.now = now
    }

    /// Upsert the single canonical CloudKit record without requiring a prior server change tag.
    static func upsertCloudRecord(
        _ record: CKRecord,
        modifyRecords: @Sendable ([CKRecord], CKModifyRecordsOperation.RecordSavePolicy) async throws -> [CKRecord.ID: Result<CKRecord, any Error>]
    ) async throws {
        let results = try await modifyRecords([record], .changedKeys)
        guard let result = results[record.recordID] else { throw CKError(.internalError) }
        _ = try result.get()
    }

    static func makeIfAvailable(
        publishStore: QuotaSnapshotPublishStore = QuotaSnapshotPublishStore(),
        now: @escaping @Sendable () -> Date = Date.init
    ) -> QuotaSnapshotPublisher? {
        guard hasSharedContainerEntitlement || hasKeyValueStoreEntitlement else { return nil }
        return QuotaSnapshotPublisher(
            database: (hasCloudKitEntitlement && hasSharedContainerEntitlement)
                ? CKContainer(identifier: sharedContainerIdentifier).privateCloudDatabase
                : nil,
            publishStore: publishStore,
            now: now
        )
    }

    func shouldPublish(hash: String) async -> Bool {
        let publishedAt = now()
        guard let state = await publishStore.load() else { return true }
        if state.lastHash != hash { return true }
        return publishedAt.timeIntervalSince(state.lastPublishedAt) >= 30
    }

    func publishIfNeeded(input: QuotaSnapshotBuilder.Input) async {
        guard let snapshot = QuotaSnapshotBuilder.build(from: input) else {
            return
        }
        await publishIfNeeded(snapshot: snapshot)
    }

    func publishIfNeeded(snapshot: QuotaSnapshot) async {
        let hash = snapshotHash(snapshot)
        guard await shouldPublish(hash: hash) else { return }

        do {
            let data = try QuotaSnapshotJSONCodec.encode(snapshot)
            keyValueStore.set(data, forKey: Self.sharedKeyValueKey)
            keyValueStore.synchronize()
            await markPublished(hash: hash)
            await AppLogger.shared.info("[quota-snapshot] published \(snapshot.availableToolCards.count) tools (\(data.count) bytes) to iCloud KVS")
        } catch {
            await AppLogger.shared.warning("[quota-snapshot] key-value publish failed: \(error.localizedDescription)")
            return
        }

        guard let saveRecord else { return }

        do {
            let record = try QuotaSnapshotRecordCodec.makeRecord(snapshot: snapshot, zoneID: nil)
            try await saveRecord(record)
        } catch {
            await AppLogger.shared.warning("[quota-snapshot] cloudkit publish failed: \(error.localizedDescription)")
        }
    }

    private func markPublished(hash: String) async {
        await publishStore.save(.init(
            lastHash: hash,
            lastPublishedAt: now()
        ))
    }

    private func snapshotHash(_ snapshot: QuotaSnapshot) -> String {
        struct HashPayload: Codable {
            let snapshotID: String
            let sourceDeviceID: String
            let schemaVersion: Int
            let toolOrder: [Tool]
            let tools: [ToolQuotaCardSnapshot]
        }

        let payload = HashPayload(
            snapshotID: snapshot.snapshotID,
            sourceDeviceID: snapshot.sourceDeviceID,
            schemaVersion: snapshot.schemaVersion,
            toolOrder: snapshot.toolOrder,
            tools: snapshot.tools
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = (try? encoder.encode(payload)) ?? Data()
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static var hasCloudKitEntitlement: Bool {
        let entitlement = "com.apple.developer.icloud-services" as CFString
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, entitlement, nil) else {
            return false
        }
        guard let services = value as? [String] else { return false }
        return services.contains("CloudKit")
    }

    private static var hasSharedContainerEntitlement: Bool {
        let entitlement = "com.apple.developer.icloud-container-identifiers" as CFString
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, entitlement, nil) else {
            return false
        }
        guard let identifiers = value as? [String] else { return false }
        return identifiers.contains(sharedContainerIdentifier)
    }

    private static var hasKeyValueStoreEntitlement: Bool {
        let entitlement = "com.apple.developer.ubiquity-kvstore-identifier" as CFString
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, entitlement, nil) else {
            return false
        }
        return value is String
    }
}

actor QuotaSnapshotPublishDebouncer {
    private let delay: Duration
    private let operation: @Sendable () async -> Void
    private var pendingTask: Task<Void, Never>?

    init(
        delay: Duration,
        operation: @escaping @Sendable () async -> Void
    ) {
        self.delay = delay
        self.operation = operation
    }

    func schedule() {
        pendingTask?.cancel()
        pendingTask = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    func cancel() {
        pendingTask?.cancel()
        pendingTask = nil
    }
}
