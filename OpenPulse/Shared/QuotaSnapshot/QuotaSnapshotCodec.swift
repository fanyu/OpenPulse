import CloudKit
import Foundation
#if os(macOS)
import Security
#endif

// MARK: - Transport Identifiers

enum QuotaSnapshotStorageConfig {
    static let cloudKitContainerIdentifier = "iCloud.com.fanyu.openpulse"
    static let keyValueStoreKey = "quotaSnapshot.v3"
    static let appGroupIdentifier = "group.com.fanyu.openpulse"
    static let appGroupSnapshotKey = "quotaSnapshot.cached.v3"
    static let cloudRecordType = "QuotaSnapshot"
    static let cloudRecordName = "current"

    /// Verifies that the current binary is entitled for the shared CloudKit container
    /// before instantiating `CKContainer(identifier:)`, avoiding runtime crashes when
    /// running with KVS-only provisioning.
    static var hasCloudKitContainerEntitlement: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let services = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-services" as CFString,
            nil
        ) as? [String]
        let containers = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-container-identifiers" as CFString,
            nil
        ) as? [String]
        return (services?.contains("CloudKit") ?? false)
            && (containers?.contains(cloudKitContainerIdentifier) ?? false)
        #elseif os(iOS)
        guard let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: profileURL),
              let text = String(data: raw, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              let plistData = String(text[start.lowerBound..<end.upperBound]).data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let containers = entitlements["com.apple.developer.icloud-container-identifiers"] as? [String] else {
            return false
        }
        return containers.contains(cloudKitContainerIdentifier)
        #else
        return false
        #endif
    }
}

// MARK: - JSON Codec

enum QuotaSnapshotJSONCodec {
    static func encode(_ snapshot: QuotaSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return try encoder.encode(snapshot)
    }

    static func decode(_ data: Data) throws -> QuotaSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(QuotaSnapshot.self, from: data)
    }
}

// MARK: - CloudKit Record Codec

enum QuotaSnapshotRecordCodec {
    static let recordType = QuotaSnapshotStorageConfig.cloudRecordType
    static let recordName = QuotaSnapshotStorageConfig.cloudRecordName

    enum DecodeError: Error {
        case missingField(String)
    }

    static func makeRecord(snapshot: QuotaSnapshot, zoneID: CKRecordZone.ID? = nil) throws -> CKRecord {
        let recordID = CKRecord.ID(recordName: recordName, zoneID: zoneID ?? .default)
        let record = CKRecord(recordType: recordType, recordID: recordID)
        let payload = try QuotaSnapshotJSONCodec.encode(snapshot)

        record["snapshotID"] = snapshot.snapshotID as CKRecordValue
        record["sourceDeviceID"] = snapshot.sourceDeviceID as CKRecordValue
        record["schemaVersion"] = snapshot.schemaVersion as CKRecordValue
        record["updatedAt"] = snapshot.updatedAt as CKRecordValue
        record["payloadData"] = payload as CKRecordValue
        return record
    }

    static func decode(_ record: CKRecord) throws -> QuotaSnapshot {
        let _: String = try requiredValue("snapshotID", from: record)
        let _: String = try requiredValue("sourceDeviceID", from: record)
        let _: Int = try requiredValue("schemaVersion", from: record)
        let _: Date = try requiredValue("updatedAt", from: record)

        let data = recordData(record["payloadData"])
        guard !data.isEmpty else {
            throw DecodeError.missingField("payloadData")
        }
        return try QuotaSnapshotJSONCodec.decode(data)
    }

    private static func requiredValue<Value>(_ field: String, from record: CKRecord) throws -> Value {
        guard let value = record[field] as? Value else {
            throw DecodeError.missingField(field)
        }
        return value
    }

    private static func recordData(_ value: CKRecordValueProtocol?) -> Data {
        if let data = value as? Data {
            return data
        }
        if let data = value as? NSData {
            return Data(referencing: data)
        }
        return Data()
    }
}

// MARK: - App Group Cache Store (iOS App <-> WidgetKit Extension)

struct QuotaSnapshotAppGroupStore: Sendable {
    private let suiteName: String?
    private let key: String

    init(
        suiteName: String? = QuotaSnapshotStorageConfig.appGroupIdentifier,
        key: String = QuotaSnapshotStorageConfig.appGroupSnapshotKey
    ) {
        self.suiteName = suiteName
        self.key = key
    }

    private var defaults: UserDefaults {
        if let suiteName {
            if suiteName.hasPrefix("group.") {
                if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suiteName) != nil,
                   let suite = UserDefaults(suiteName: suiteName) {
                    return suite
                }
            } else if let suite = UserDefaults(suiteName: suiteName) {
                return suite
            }
        }
        return .standard
    }

    func load() -> QuotaSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? QuotaSnapshotJSONCodec.decode(data)
    }

    func save(_ snapshot: QuotaSnapshot) {
        guard let data = try? QuotaSnapshotJSONCodec.encode(snapshot) else { return }
        defaults.set(data, forKey: key)
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }
}

// MARK: - iOS / Widget Sync Client

struct QuotaSnapshotSyncClient: Sendable {
    enum FetchError: LocalizedError {
        case invalidKeyValueSnapshot
        case invalidKeyValueAndCloudKitUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidKeyValueSnapshot:
                return "iCloud 同步快照无法读取，且 CloudKit 中暂无替代数据。"
            case .invalidKeyValueAndCloudKitUnavailable:
                return "iCloud 同步快照无法读取，且当前无法连接 CloudKit。"
            }
        }
    }

    let loadCached: @Sendable () -> QuotaSnapshot?
    let fetchLatest: @Sendable (_ preferCloudKit: Bool) async throws -> QuotaSnapshot?

    init(
        loadCached: @escaping @Sendable () -> QuotaSnapshot? = { nil },
        fetchLatest: @escaping @Sendable (_ preferCloudKit: Bool) async throws -> QuotaSnapshot?
    ) {
        self.loadCached = loadCached
        self.fetchLatest = fetchLatest
    }

    init(
        cacheStore: QuotaSnapshotAppGroupStore = QuotaSnapshotAppGroupStore(),
        readKeyValueData: @escaping @Sendable () -> Data? = Self.readKeyValueData,
        fetchCloudKitSnapshot: @escaping @Sendable () async throws -> QuotaSnapshot? = Self.fetchCloudKitSnapshot
    ) {
        self.loadCached = {
            if let kvsData = readKeyValueData(),
               let kvsSnapshot = try? QuotaSnapshotJSONCodec.decode(kvsData) {
                if let cached = cacheStore.load(), cached.updatedAt > kvsSnapshot.updatedAt {
                    return cached
                }
                cacheStore.save(kvsSnapshot)
                return kvsSnapshot
            }
            return cacheStore.load()
        }

        self.fetchLatest = { preferCloudKit in
            var invalidKeyValueSnapshot = false
            var kvsSnapshot: QuotaSnapshot?

            if let data = readKeyValueData() {
                do {
                    kvsSnapshot = try QuotaSnapshotJSONCodec.decode(data)
                } catch {
                    invalidKeyValueSnapshot = true
                }
            }

            let cachedSnapshot = cacheStore.load()

            // When KVS already yielded a valid snapshot and CloudKit isn't explicitly forced,
            // return the fresher of KVS and App Group cache immediately for low latency.
            if let kvsSnapshot, !preferCloudKit {
                let best = Self.newest(kvsSnapshot, cachedSnapshot) ?? kvsSnapshot
                cacheStore.save(best)
                return best
            }

            // Try CloudKit (either because KVS had nothing/invalid, or caller requested fresh pull).
            do {
                let cloudSnapshot = try await fetchCloudKitSnapshot()
                if let best = Self.newest(kvsSnapshot, Self.newest(cloudSnapshot, cachedSnapshot)) {
                    cacheStore.save(best)
                    return best
                }
            } catch {
                if let fallback = Self.newest(kvsSnapshot, cachedSnapshot) {
                    cacheStore.save(fallback)
                    return fallback
                }
                if invalidKeyValueSnapshot {
                    throw FetchError.invalidKeyValueAndCloudKitUnavailable
                }
                throw error
            }

            if invalidKeyValueSnapshot {
                if let cachedSnapshot {
                    return cachedSnapshot
                }
                throw FetchError.invalidKeyValueSnapshot
            }
            return nil
        }
    }

    private static func newest(_ lhs: QuotaSnapshot?, _ rhs: QuotaSnapshot?) -> QuotaSnapshot? {
        switch (lhs, rhs) {
        case let (a?, b?):
            return a.updatedAt >= b.updatedAt ? a : b
        case let (a?, nil):
            return a
        case let (nil, b?):
            return b
        case (nil, nil):
            return nil
        }
    }

    static func readKeyValueData() -> Data? {
        let store = NSUbiquitousKeyValueStore.default
        store.synchronize()
        return store.data(forKey: QuotaSnapshotStorageConfig.keyValueStoreKey)
    }

    static func fetchCloudKitSnapshot() async throws -> QuotaSnapshot? {
        guard QuotaSnapshotStorageConfig.hasCloudKitContainerEntitlement else {
            return nil
        }
        let database = CKContainer(
            identifier: QuotaSnapshotStorageConfig.cloudKitContainerIdentifier
        ).privateCloudDatabase
        let recordID = CKRecord.ID(recordName: QuotaSnapshotRecordCodec.recordName)

        do {
            let record = try await database.record(for: recordID)
            return try QuotaSnapshotRecordCodec.decode(record)
        } catch let error as CKError where error.code == .unknownItem {
            return nil
        }
    }
}
