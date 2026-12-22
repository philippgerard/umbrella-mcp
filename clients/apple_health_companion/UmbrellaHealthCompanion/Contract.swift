import Foundation

enum AppleHealthContract {
    static let schemaVersion = 3
    static let supportedSchemaVersions = Set([1, 2, schemaVersion])
    static let maximumRecords = 500
    static let maximumBodyBytes = 8_000_000
    static let maximumReceiptBytes = 64 * 1_024
    static let maximumQuantitySeriesChunkPoints = 2_000
    static let maximumQuantitySeriesChunkBytes = 512_000
    static let maximumIndividualRecordBytes = 800_000
    static let maximumWorkoutActivities = 3_000
    static let maximumBaseRevision = 2_147_483_646
    static let maximumServerRevision = 2_147_483_647
    static let endpointPath = "/health/apple/batches"
    static let scanStatusSuffix = "/scan-status"
    static let scanStatusSchemaVersion = 1
    static let maximumScanStatusBytes = 16_000
}

/// Unverified scan progress for one HealthKit query lane.
///
/// This is a side channel. It carries no health values, and the server records
/// it as a labelled client claim that can never raise a completeness statement:
/// HealthKit makes a denied read indistinguishable from missing data, so no
/// client can prove it saw a complete history.
struct ScanStatusLane: Codable, Equatable, Sendable {
    let lane: String
    let scanState: String
    let baselineAvailable: Bool
    let discoveredRecordCount: Int
    let confirmedRecordCount: Int
    let openRecordCount: Int
    let resolvedWithoutConfirmationCount: Int
    let catchUpComplete: Bool

    enum CodingKeys: String, CodingKey {
        case lane
        case scanState = "scan_state"
        case baselineAvailable = "baseline_available"
        case discoveredRecordCount = "discovered_record_count"
        case confirmedRecordCount = "confirmed_record_count"
        case openRecordCount = "open_record_count"
        case resolvedWithoutConfirmationCount = "resolved_without_confirmation_count"
        case catchUpComplete = "catch_up_complete"
    }
}

struct ScanStatusReport: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let reportedAt: String
    let lanes: [ScanStatusLane]

    init(reportedAt: String, lanes: [ScanStatusLane]) {
        self.schemaVersion = AppleHealthContract.scanStatusSchemaVersion
        self.reportedAt = reportedAt
        self.lanes = lanes
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case reportedAt = "reported_at"
        case lanes
    }

    /// Stable identity of the reported content, excluding the timestamp, so an
    /// unchanged report is never resent.
    var contentFingerprint: String {
        lanes
            .sorted { $0.lane < $1.lane }
            .map { lane in
                [
                    lane.lane,
                    lane.scanState,
                    String(lane.baselineAvailable),
                    String(lane.discoveredRecordCount),
                    String(lane.confirmedRecordCount),
                    String(lane.openRecordCount),
                    String(lane.resolvedWithoutConfirmationCount),
                    String(lane.catchUpComplete)
                ].joined(separator: "|")
            }
            .joined(separator: ";")
    }
}

struct AppleHealthBatch: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let batchID: String
    var records: [AppleHealthRecord]

    init(batchID: String, records: [AppleHealthRecord]) {
        self.schemaVersion = AppleHealthContract.schemaVersion
        self.batchID = batchID
        self.records = records
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case batchID = "batch_id"
        case records
    }
}

enum AppleHealthRecord: Codable, Equatable, Sendable {
    case quantity(QuantityRecord)
    case workout(WorkoutRecord)
    case sleepSample(SleepSampleRecord)
    case sleepSession(SleepSessionRecord)
    case deleted(DeletedRecord)

    var identity: RecordIdentity {
        switch self {
        case .quantity(let record):
            RecordIdentity(kind: .quantity, uuid: record.uuid)
        case .workout(let record):
            RecordIdentity(kind: .workout, uuid: record.uuid)
        case .sleepSample(let record):
            RecordIdentity(kind: .sleepSample, uuid: record.uuid)
        case .sleepSession(let record):
            RecordIdentity(kind: .sleepSession, uuid: record.uuid)
        case .deleted(let record):
            RecordIdentity(kind: record.objectKind, uuid: record.uuid)
        }
    }

    var isComposite: Bool {
        switch self {
        case .workout, .sleepSession: true
        case .quantity, .sleepSample, .deleted: false
        }
    }

    mutating func setBaseRevision(_ revision: Int) {
        switch self {
        case .workout(var record):
            record.baseRevision = revision
            self = .workout(record)
        case .sleepSession(var record):
            record.baseRevision = revision
            self = .sleepSession(record)
        case .quantity, .sleepSample, .deleted:
            break
        }
    }

    private enum CodingKeys: String, CodingKey { case kind }
    private enum Kind: String, Codable {
        case quantity, workout, sleepSample = "sleep_sample", sleepSession = "sleep_session", deleted
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .quantity: self = .quantity(try QuantityRecord(from: decoder))
        case .workout: self = .workout(try WorkoutRecord(from: decoder))
        case .sleepSample: self = .sleepSample(try SleepSampleRecord(from: decoder))
        case .sleepSession: self = .sleepSession(try SleepSessionRecord(from: decoder))
        case .deleted: self = .deleted(try DeletedRecord(from: decoder))
        }
    }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .quantity(let record): try record.encode(to: encoder)
        case .workout(let record): try record.encode(to: encoder)
        case .sleepSample(let record): try record.encode(to: encoder)
        case .sleepSession(let record): try record.encode(to: encoder)
        case .deleted(let record): try record.encode(to: encoder)
        }
    }
}

enum RecordKind: String, Codable, CaseIterable, Sendable {
    case quantity
    case workout
    case sleepSample = "sleep_sample"
    case sleepSession = "sleep_session"
}

struct RecordIdentity: Codable, Hashable, Sendable {
    let kind: RecordKind
    let uuid: UUID

    var storageKey: String { "\(kind.rawValue)|\(uuid.uuidString.lowercased())" }
}

struct SourceRecord: Codable, Equatable, Sendable {
    let bundleID: String
    let version: String?
    let productType: String?
    let osVersion: String?

    enum CodingKeys: String, CodingKey {
        case bundleID = "bundle_id"
        case version
        case productType = "product_type"
        case osVersion = "os_version"
    }
}

struct DeviceRecord: Codable, Equatable, Sendable {
    let localIdentifier: String?
    let udiDeviceIdentifier: String?
    let manufacturer: String?
    let model: String?
    let hardwareVersion: String?
    let firmwareVersion: String?
    let softwareVersion: String?

    var serverLineage: DeviceRecord {
        DeviceRecord(
            localIdentifier: nil,
            udiDeviceIdentifier: udiDeviceIdentifier,
            manufacturer: manufacturer,
            model: model,
            hardwareVersion: hardwareVersion,
            firmwareVersion: firmwareVersion,
            softwareVersion: softwareVersion
        )
    }

    enum CodingKeys: String, CodingKey {
        case localIdentifier = "local_identifier"
        case udiDeviceIdentifier = "udi_device_identifier"
        case manufacturer, model
        case hardwareVersion = "hardware_version"
        case firmwareVersion = "firmware_version"
        case softwareVersion = "software_version"
    }
}

struct MetadataRecord: Codable, Equatable, Sendable {
    let syncIdentifier: String?
    let syncVersion: Int?
    let externalUUID: String?
    let wasUserEntered: Bool?
    let timeZone: String?
    let rawTimeZone: String?

    init(
        syncIdentifier: String?,
        syncVersion: Int?,
        externalUUID: String?,
        wasUserEntered: Bool?,
        timeZone: String?,
        rawTimeZone: String? = nil
    ) {
        self.syncIdentifier = syncIdentifier
        self.syncVersion = syncVersion
        self.externalUUID = externalUUID
        self.wasUserEntered = wasUserEntered
        self.timeZone = timeZone
        self.rawTimeZone = rawTimeZone
    }

    enum CodingKeys: String, CodingKey {
        case syncIdentifier = "sync_identifier"
        case syncVersion = "sync_version"
        case externalUUID = "external_uuid"
        case wasUserEntered = "was_user_entered"
        case timeZone = "time_zone"
        case rawTimeZone = "raw_time_zone"
    }
}

struct QuantityRecord: Codable, Equatable, Sendable {
    let kind = "quantity"
    let uuid: UUID
    let type: String
    let value: Double
    let unit: String
    let count: Int
    let startAt: String
    let endAt: String
    let source: SourceRecord
    let device: DeviceRecord?
    let metadata: MetadataRecord?
    let series: [QuantitySeriesPoint]?
    let seriesRef: QuantitySeriesReference?

    init(
        uuid: UUID,
        type: String,
        value: Double,
        unit: String,
        count: Int,
        startAt: String,
        endAt: String,
        source: SourceRecord,
        device: DeviceRecord?,
        metadata: MetadataRecord?,
        series: [QuantitySeriesPoint]?,
        seriesRef: QuantitySeriesReference? = nil
    ) {
        self.uuid = uuid
        self.type = type
        self.value = value
        self.unit = unit
        self.count = count
        self.startAt = startAt
        self.endAt = endAt
        self.source = source
        self.device = device
        self.metadata = metadata
        self.series = series
        self.seriesRef = seriesRef
    }

    enum CodingKeys: String, CodingKey {
        case kind, uuid, type, value, unit, count
        case startAt = "start_at"
        case endAt = "end_at"
        case source, device, metadata, series
        case seriesRef = "series_ref"
    }
}

struct QuantitySeriesReference: Codable, Equatable, Sendable {
    let protocolName: String

    init() {
        self.protocolName = "chunked-v1"
    }

    enum CodingKeys: String, CodingKey {
        case protocolName = "protocol"
    }
}

struct QuantitySeriesPoint: Codable, Equatable, Sendable {
    let value: Double
    let startAt: String
    let endAt: String

    enum CodingKeys: String, CodingKey {
        case value
        case startAt = "start_at"
        case endAt = "end_at"
    }
}

struct QuantityTotal: Codable, Equatable, Sendable {
    let value: Double
    let unit: String
}

struct WorkoutActivityRecord: Codable, Equatable, Sendable {
    let uuid: UUID
    let activityType: String
    let startAt: String
    let endAt: String

    enum CodingKeys: String, CodingKey {
        case uuid
        case activityType = "activity_type"
        case startAt = "start_at"
        case endAt = "end_at"
    }
}

struct WorkoutRecord: Codable, Equatable, Sendable {
    let kind = "workout"
    let uuid: UUID
    var baseRevision: Int
    let activityType: String
    let startAt: String
    let endAt: String
    let source: SourceRecord
    let device: DeviceRecord?
    let metadata: MetadataRecord?
    let statisticsSource: String
    let activities: [WorkoutActivityRecord]
    let totalEnergy: QuantityTotal?
    let totalDistance: QuantityTotal?

    enum CodingKeys: String, CodingKey {
        case kind, uuid
        case baseRevision = "base_revision"
        case activityType = "activity_type"
        case startAt = "start_at"
        case endAt = "end_at"
        case source, device, metadata
        case statisticsSource = "statistics_source"
        case activities
        case totalEnergy = "total_energy"
        case totalDistance = "total_distance"
    }
}

struct SleepSegmentRecord: Codable, Equatable, Sendable {
    let uuid: UUID
    let value: String
    let startAt: String
    let endAt: String
    let source: SourceRecord
    let device: DeviceRecord?

    enum CodingKeys: String, CodingKey {
        case uuid, value
        case startAt = "start_at"
        case endAt = "end_at"
        case source, device
    }
}

struct SleepSampleRecord: Codable, Equatable, Sendable {
    let kind = "sleep_sample"
    let uuid: UUID
    let value: String
    let startAt: String
    let endAt: String
    let source: SourceRecord
    let device: DeviceRecord?
    let metadata: MetadataRecord?

    enum CodingKeys: String, CodingKey {
        case kind, uuid, value
        case startAt = "start_at"
        case endAt = "end_at"
        case source, device, metadata
    }
}

struct SleepSessionRecord: Codable, Equatable, Sendable {
    let kind = "sleep_session"
    let uuid: UUID
    var baseRevision: Int
    let anchorValue = "HKCategoryValueSleepAnalysisInBed"
    let startAt: String
    let endAt: String
    let timezone: String
    let source: SourceRecord
    let device: DeviceRecord?
    let metadata: MetadataRecord?
    let segments: [SleepSegmentRecord]

    enum CodingKeys: String, CodingKey {
        case kind, uuid
        case baseRevision = "base_revision"
        case anchorValue = "anchor_value"
        case startAt = "start_at"
        case endAt = "end_at"
        case timezone, source, device, metadata, segments
    }
}

struct DeletedRecord: Codable, Equatable, Sendable {
    let kind = "deleted"
    let uuid: UUID
    let objectKind: RecordKind

    enum CodingKeys: String, CodingKey {
        case kind, uuid
        case objectKind = "object_kind"
    }
}

struct ObjectRevision: Codable, Equatable, Sendable {
    let ordinal: Int
    let revision: Int
    let disposition: String
}

struct IntakeReceipt: Codable, Equatable, Sendable {
    let accepted: Bool
    let receiptID: Int
    let status: String
    let operation: String
    let queueState: String
    let objectCount: Int
    let projectedCount: Int
    let unmappedCount: Int
    let objectRevisions: [ObjectRevision]

    enum CodingKeys: String, CodingKey {
        case accepted
        case receiptID = "receipt_id"
        case status, operation
        case queueState = "queue_state"
        case objectCount = "object_count"
        case projectedCount = "projected_count"
        case unmappedCount = "unmapped_count"
        case objectRevisions = "object_revisions"
    }
}

struct RevisionHint: Codable, Equatable, Sendable {
    let ordinal: Int
    let expectedBaseRevision: Int?
    let disposition: String

    enum CodingKeys: String, CodingKey {
        case ordinal
        case expectedBaseRevision = "expected_base_revision"
        case disposition
    }
}

struct IntakeErrorEnvelope: Codable, Equatable, Sendable {
    let error: String
    let revisionHints: [RevisionHint]?

    enum CodingKeys: String, CodingKey {
        case error
        case revisionHints = "revision_hints"
    }
}

enum SubmissionResult: Equatable, Sendable {
    case cancelled
    case accepted(IntakeReceipt)
    case deferred(IntakeReceipt, retryAfter: Date?)
    case stale([RevisionHint])
    case tombstoned([RevisionHint])
    case retryable(code: String, retryAfter: Date?)
    case unauthorized
    case permanent(code: String)
}
