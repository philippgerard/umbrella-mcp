import Foundation

public enum CRMWriterLeaseOperation: String, Codable, Equatable, Sendable {
    case acquire
    case renew
    case release
}

public enum CRMWriterLeaseStatus: String, Codable, Equatable, Sendable {
    case active
    case standby
    case released
}

public struct CRMWriterFence: Codable, Equatable, Sendable {
    public let grantID: String
    public let epoch: Int

    public init(grantID: String, epoch: Int) {
        self.grantID = grantID
        self.epoch = epoch
    }

    enum CodingKeys: String, CodingKey {
        case grantID = "grant_id"
        case epoch
    }
}

public struct CRMWriterLeaseRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let source: String
    public let operation: CRMWriterLeaseOperation
    public let grantID: String
    public let epoch: Int?

    public init(operation: CRMWriterLeaseOperation, grantID: String, epoch: Int? = nil) {
        self.schemaVersion = 1
        self.source = "beeper"
        self.operation = operation
        self.grantID = grantID
        self.epoch = epoch
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case source
        case operation
        case grantID = "grant_id"
        case epoch
    }
}

public struct CRMWriterLeaseResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let source: String
    public let status: CRMWriterLeaseStatus
    public let epoch: Int
    public let leaseExpiresAt: String
    public let serverTime: String
    public let renewAfterSeconds: Int

    public init(
        schemaVersion: Int = 1,
        source: String = "beeper",
        status: CRMWriterLeaseStatus,
        epoch: Int,
        leaseExpiresAt: String,
        serverTime: String,
        renewAfterSeconds: Int
    ) {
        self.schemaVersion = schemaVersion
        self.source = source
        self.status = status
        self.epoch = epoch
        self.leaseExpiresAt = leaseExpiresAt
        self.serverTime = serverTime
        self.renewAfterSeconds = renewAfterSeconds
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case source
        case status
        case epoch
        case leaseExpiresAt = "lease_expires_at"
        case serverTime = "server_time"
        case renewAfterSeconds = "renew_after_seconds"
    }
}

public struct CRMPreflightRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let source: String
    public let accountID: String

    public init(accountID: String) {
        self.schemaVersion = 1
        self.source = "beeper"
        self.accountID = accountID
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case source
        case accountID = "account_id"
    }
}

public struct CRMIntakeLimits: Codable, Equatable, Sendable {
    public let maxBatchBytes: Int
    public let maxIdentities: Int
    public let maxActivityDays: Int
    public let maxDailyCount: Int
    public let maxCoverageDays: Int

    public init(
        maxBatchBytes: Int,
        maxIdentities: Int,
        maxActivityDays: Int,
        maxDailyCount: Int,
        maxCoverageDays: Int
    ) {
        self.maxBatchBytes = maxBatchBytes
        self.maxIdentities = maxIdentities
        self.maxActivityDays = maxActivityDays
        self.maxDailyCount = maxDailyCount
        self.maxCoverageDays = maxCoverageDays
    }

    enum CodingKeys: String, CodingKey {
        case maxBatchBytes = "max_batch_bytes"
        case maxIdentities = "max_identities"
        case maxActivityDays = "max_activity_days"
        case maxDailyCount = "max_daily_count"
        case maxCoverageDays = "max_coverage_days"
    }
}

public struct CRMPreflightResponse: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let source: String
    public let timezone: String
    public let expectedSequence: Int
    public let limits: CRMIntakeLimits

    public init(
        schemaVersion: Int,
        source: String,
        timezone: String,
        expectedSequence: Int,
        limits: CRMIntakeLimits
    ) {
        self.schemaVersion = schemaVersion
        self.source = source
        self.timezone = timezone
        self.expectedSequence = expectedSequence
        self.limits = limits
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case source
        case timezone
        case expectedSequence = "expected_sequence"
        case limits
    }
}

public struct CRMIdentity: Codable, Equatable, Sendable {
    public let network: String
    public let peerID: String
    public let displayName: String?
    public let phoneE164: String?
    public let email: String?
    public let username: String?

    public init(
        network: String,
        peerID: String,
        displayName: String? = nil,
        phoneE164: String? = nil,
        email: String? = nil,
        username: String? = nil
    ) {
        self.network = network
        self.peerID = peerID
        self.displayName = displayName
        self.phoneE164 = phoneE164
        self.email = email
        self.username = username
    }

    enum CodingKeys: String, CodingKey {
        case network
        case peerID = "peer_id"
        case displayName = "display_name"
        case phoneE164 = "phone_e164"
        case email
        case username
    }
}

public struct CRMActivityDay: Codable, Equatable, Sendable {
    public let network: String
    public let peerID: String
    public let chatType: String
    public let localDate: String
    public let firstAtUTC: String?
    public let lastAtUTC: String?
    public let inboundCount: Int?
    public let outboundCount: Int?
    public let deleted: Bool?

    public static func active(
        network: String,
        peerID: String,
        localDate: String,
        firstAtUTC: String,
        lastAtUTC: String,
        inboundCount: Int,
        outboundCount: Int
    ) -> Self {
        Self(
            network: network,
            peerID: peerID,
            chatType: "direct",
            localDate: localDate,
            firstAtUTC: firstAtUTC,
            lastAtUTC: lastAtUTC,
            inboundCount: inboundCount,
            outboundCount: outboundCount,
            deleted: nil
        )
    }

    public static func deleted(network: String, peerID: String, localDate: String) -> Self {
        Self(
            network: network,
            peerID: peerID,
            chatType: "direct",
            localDate: localDate,
            firstAtUTC: nil,
            lastAtUTC: nil,
            inboundCount: nil,
            outboundCount: nil,
            deleted: true
        )
    }

    enum CodingKeys: String, CodingKey {
        case network
        case peerID = "peer_id"
        case chatType = "chat_type"
        case localDate = "local_date"
        case firstAtUTC = "first_at_utc"
        case lastAtUTC = "last_at_utc"
        case inboundCount = "inbound_count"
        case outboundCount = "outbound_count"
        case deleted
    }
}

public struct CRMCoverage: Codable, Equatable, Sendable {
    public let fromUTC: String
    public let toUTC: String
    public let complete: Bool

    public init(fromUTC: String, toUTC: String, complete: Bool) {
        self.fromUTC = fromUTC
        self.toUTC = toUTC
        self.complete = complete
    }

    enum CodingKeys: String, CodingKey {
        case fromUTC = "from_utc"
        case toUTC = "to_utc"
        case complete
    }
}

public struct CRMChatBatch: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let source: String
    public let accountID: String
    public let batchID: String
    public let sequence: Int
    public let timezone: String
    public let coverage: CRMCoverage
    public let identities: [CRMIdentity]
    public let activityDays: [CRMActivityDay]

    public init(
        accountID: String,
        batchID: String,
        sequence: Int,
        timezone: String,
        coverage: CRMCoverage,
        identities: [CRMIdentity],
        activityDays: [CRMActivityDay]
    ) {
        self.schemaVersion = 1
        self.source = "beeper"
        self.accountID = accountID
        self.batchID = batchID
        self.sequence = sequence
        self.timezone = timezone
        self.coverage = coverage
        self.identities = identities
        self.activityDays = activityDays
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case source
        case accountID = "account_id"
        case batchID = "batch_id"
        case sequence
        case timezone
        case coverage
        case identities
        case activityDays = "activity_days"
    }
}

public struct CRMReceipt: Codable, Equatable, Sendable {
    public let accepted: Bool
    public let receiptID: String
    public let operation: String
    public let sequence: Int
    public let identityCount: Int
    public let activityDayCount: Int

    public init(
        accepted: Bool,
        receiptID: String,
        operation: String,
        sequence: Int,
        identityCount: Int,
        activityDayCount: Int
    ) {
        self.accepted = accepted
        self.receiptID = receiptID
        self.operation = operation
        self.sequence = sequence
        self.identityCount = identityCount
        self.activityDayCount = activityDayCount
    }

    enum CodingKeys: String, CodingKey {
        case accepted
        case receiptID = "receipt_id"
        case operation
        case sequence
        case identityCount = "identity_count"
        case activityDayCount = "activity_day_count"
    }
}

public struct CRMErrorResponse: Codable, Equatable, Sendable {
    public let error: String
    public let expectedSequence: Int?

    enum CodingKeys: String, CodingKey {
        case error
        case expectedSequence = "expected_sequence"
    }
}
