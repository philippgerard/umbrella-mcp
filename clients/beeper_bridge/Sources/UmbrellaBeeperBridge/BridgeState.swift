import Foundation

public enum BridgeSourceCrawlFailure: String, Equatable, Sendable {
    case chatPageCapacity = "chat_page_capacity"
    case chatCursorMissing = "chat_cursor_missing"
    case chatCursorCapacity = "chat_cursor_capacity"
    case chatCursorStalled = "chat_cursor_stalled"
    case chatCountCapacity = "chat_count_capacity"
    case messagePageCapacity = "message_page_capacity"
    case messageCursorMissing = "message_cursor_missing"
    case messageCursorCapacity = "message_cursor_capacity"
    case messageCursorStalled = "message_cursor_stalled"
    case messageCountCapacity = "message_count_capacity"
    case messageIndexCapacity = "message_index_capacity"
}

public enum BridgeFailure: Error, Equatable, Sendable {
    case inactive
    case invalidConfiguration
    case unsupportedAccount
    case ambiguousPeer
    case invalidTimezone
    case invalidTimestamp
    case invalidState
    case stateCapacity
    case sourceCrawl(BridgeSourceCrawlFailure)
    case responseTooLarge
    case unexpectedResponse
    case unauthorized
    case sequenceConflict
    case idempotencyConflict
    case writerFenceRequired
    case invalidWriterFence
    case writerSuperseded
    case serverCapacity
    case permanentRequest
    case retryable(retryAfterSeconds: Int?)
    case lockUnavailable
    case keychain(Int32)
    case stateCrypto

    public var code: String {
        switch self {
        case .inactive: "inactive"
        case .invalidConfiguration: "invalid_configuration"
        case .unsupportedAccount: "unsupported_account"
        case .ambiguousPeer: "ambiguous_peer"
        case .invalidTimezone: "invalid_timezone"
        case .invalidTimestamp: "invalid_timestamp"
        case .invalidState: "invalid_state"
        case .stateCapacity: "state_capacity"
        case let .sourceCrawl(failure): failure.rawValue
        case .responseTooLarge: "response_too_large"
        case .unexpectedResponse: "unexpected_response"
        case .unauthorized: "unauthorized"
        case .sequenceConflict: "sequence_conflict"
        case .idempotencyConflict: "idempotency_conflict"
        case .writerFenceRequired: "writer_fence_required"
        case .invalidWriterFence: "invalid_writer_fence"
        case .writerSuperseded: "writer_superseded"
        case .serverCapacity: "server_capacity"
        case .permanentRequest: "permanent_request"
        case .retryable: "retryable"
        case .lockUnavailable: "lock_unavailable"
        case .keychain: "keychain_error"
        case .stateCrypto: "state_crypto_error"
        }
    }
}

public enum MessageDirection: String, Codable, Equatable, Sendable {
    case inbound
    case outbound
}

public enum ServerWriterCoordinationAcknowledgement: Sendable {
    case acceptActiveStandbyCoordination
}

public enum BridgeSecurityModel {
    public static let identifier = "metadata-only-loopback-v1"
    public static let hostBuildIdentifier = "umbrella-beeper-bridge-host-v1"
}

public struct BridgeActivationConsent: Equatable, Sendable {
    public let securityModelIdentifier: String
    public let hostBuildIdentifier: String

    public init(
        loopbackSource: BeeperLoopbackTrustAssumption,
        writerCoordination: ServerWriterCoordinationAcknowledgement
    ) {
        switch loopbackSource {
        case .acceptUnauthenticatedLoopbackSource:
            break
        }
        switch writerCoordination {
        case .acceptActiveStandbyCoordination:
            break
        }
        self.securityModelIdentifier = BridgeSecurityModel.identifier
        self.hostBuildIdentifier = BridgeSecurityModel.hostBuildIdentifier
    }

}

public struct BridgeDurableConfiguration: Codable, Equatable, Sendable {
    public var revision: Int
    public var canonicalCRMOrigin: String
    public var launchAtLoginDesired: Bool
    public var acceptedSecurityModelIdentifier: String?
    public var acceptedHostBuildIdentifier: String?
    public var loopbackSourceAccepted: Bool
    public var writerCoordinationAccepted: Bool

    public init(
        revision: Int = 1,
        canonicalCRMOrigin: String,
        launchAtLoginDesired: Bool = false,
        acceptedSecurityModelIdentifier: String? = nil,
        acceptedHostBuildIdentifier: String? = nil,
        loopbackSourceAccepted: Bool = false,
        writerCoordinationAccepted: Bool = false
    ) {
        self.revision = revision
        self.canonicalCRMOrigin = canonicalCRMOrigin
        self.launchAtLoginDesired = launchAtLoginDesired
        self.acceptedSecurityModelIdentifier = acceptedSecurityModelIdentifier
        self.acceptedHostBuildIdentifier = acceptedHostBuildIdentifier
        self.loopbackSourceAccepted = loopbackSourceAccepted
        self.writerCoordinationAccepted = writerCoordinationAccepted
    }

    private enum CodingKeys: String, CodingKey {
        case revision, canonicalCRMOrigin, launchAtLoginDesired
        case acceptedSecurityModelIdentifier, acceptedHostBuildIdentifier
        case loopbackSourceAccepted, writerCoordinationAccepted
        case legacySingleInstallationConfirmed = "singleInstallationConfirmed"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(Int.self, forKey: .revision)
        canonicalCRMOrigin = try values.decode(String.self, forKey: .canonicalCRMOrigin)
        launchAtLoginDesired = try values.decode(Bool.self, forKey: .launchAtLoginDesired)
        acceptedSecurityModelIdentifier = try values.decodeIfPresent(
            String.self,
            forKey: .acceptedSecurityModelIdentifier
        )
        acceptedHostBuildIdentifier = try values.decodeIfPresent(
            String.self,
            forKey: .acceptedHostBuildIdentifier
        )
        loopbackSourceAccepted = try values.decode(Bool.self, forKey: .loopbackSourceAccepted)
        writerCoordinationAccepted = try values.decodeIfPresent(
            Bool.self,
            forKey: .writerCoordinationAccepted
        ) ?? values.decodeIfPresent(
            Bool.self,
            forKey: .legacySingleInstallationConfirmed
        ) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(revision, forKey: .revision)
        try values.encode(canonicalCRMOrigin, forKey: .canonicalCRMOrigin)
        try values.encode(launchAtLoginDesired, forKey: .launchAtLoginDesired)
        try values.encodeIfPresent(
            acceptedSecurityModelIdentifier,
            forKey: .acceptedSecurityModelIdentifier
        )
        try values.encodeIfPresent(acceptedHostBuildIdentifier, forKey: .acceptedHostBuildIdentifier)
        try values.encode(loopbackSourceAccepted, forKey: .loopbackSourceAccepted)
        try values.encode(writerCoordinationAccepted, forKey: .writerCoordinationAccepted)
    }

    mutating func clearActivationAcceptance() {
        acceptedSecurityModelIdentifier = nil
        acceptedHostBuildIdentifier = nil
        loopbackSourceAccepted = false
        writerCoordinationAccepted = false
    }
}

public struct MessageLedgerEntry: Codable, Equatable, Sendable {
    public let dayKey: String
    public let direction: MessageDirection
    public let timestampUTC: String

    public init(dayKey: String, direction: MessageDirection, timestampUTC: String) {
        self.dayKey = dayKey
        self.direction = direction
        self.timestampUTC = timestampUTC
    }
}

public struct DailyAggregate: Codable, Equatable, Sendable {
    public let network: String
    public let peerID: String
    public var displayName: String?
    public var phoneE164: String?
    public var email: String?
    public var username: String?
    public let localDate: String
    public var firstAtUTC: String?
    public var lastAtUTC: String?
    public var inboundCount: Int
    public var outboundCount: Int
    public var revision: Int
    public var dirty: Bool
    public var exported: Bool

    public init(
        network: String,
        peerID: String,
        displayName: String?,
        phoneE164: String?,
        email: String?,
        username: String?,
        localDate: String,
        firstAtUTC: String? = nil,
        lastAtUTC: String? = nil,
        inboundCount: Int = 0,
        outboundCount: Int = 0,
        revision: Int = 0,
        dirty: Bool = true,
        exported: Bool = false
    ) {
        self.network = network
        self.peerID = peerID
        self.displayName = displayName
        self.phoneE164 = phoneE164
        self.email = email
        self.username = username
        self.localDate = localDate
        self.firstAtUTC = firstAtUTC
        self.lastAtUTC = lastAtUTC
        self.inboundCount = inboundCount
        self.outboundCount = outboundCount
        self.revision = revision
        self.dirty = dirty
        self.exported = exported
    }

    public var totalCount: Int { inboundCount + outboundCount }
}

public struct PendingBatch: Codable, Equatable, Sendable {
    public let accountLaneID: String
    public let batchID: String
    public let sequence: Int
    public let body: Data
    public let identityCount: Int
    public let activityDayCount: Int
    public let affectedDayRevisions: [String: Int]
    public let writerGrantID: String?
    public let writerEpoch: Int?
    public var retryNotBefore: Date?
    public var attemptCount: Int

    public init(
        accountLaneID: String,
        batchID: String,
        sequence: Int,
        body: Data,
        identityCount: Int,
        activityDayCount: Int,
        affectedDayRevisions: [String: Int],
        writerGrantID: String? = nil,
        writerEpoch: Int? = nil,
        retryNotBefore: Date? = nil,
        attemptCount: Int = 0
    ) {
        self.accountLaneID = accountLaneID
        self.batchID = batchID
        self.sequence = sequence
        self.body = body
        self.identityCount = identityCount
        self.activityDayCount = activityDayCount
        self.affectedDayRevisions = affectedDayRevisions
        self.writerGrantID = writerGrantID
        self.writerEpoch = writerEpoch
        self.retryNotBefore = retryNotBefore
        self.attemptCount = attemptCount
    }
}

public struct SupersededBatch: Codable, Equatable, Sendable {
    public let pending: PendingBatch
    public var remainingDayKeys: Set<String>

    public init(pending: PendingBatch, remainingDayKeys: Set<String>? = nil) {
        self.pending = pending
        self.remainingDayKeys = remainingDayKeys ?? Set(pending.affectedDayRevisions.keys)
    }
}

public struct DurableWriterGrant: Codable, Equatable, Sendable {
    public var grantID: String
    public var ownedEpoch: Int?
    public var reconciliationRequired: Bool

    public init(
        grantID: String,
        ownedEpoch: Int? = nil,
        reconciliationRequired: Bool = false
    ) {
        self.grantID = grantID
        self.ownedEpoch = ownedEpoch
        self.reconciliationRequired = reconciliationRequired
    }
}

public struct ChatSyncLocator: Codable, Equatable, Sendable {
    public let chatID: String
    public let routingAccountID: String
    public var newestCursor: String?
    public var lastScannedAtUTC: String?

    public init(
        chatID: String,
        routingAccountID: String,
        newestCursor: String? = nil,
        lastScannedAtUTC: String? = nil
    ) {
        self.chatID = chatID
        self.routingAccountID = routingAccountID
        self.newestCursor = newestCursor
        self.lastScannedAtUTC = lastScannedAtUTC
    }
}

public struct AccountSyncState: Codable, Equatable, Sendable {
    public var nextSequence: Int
    public var preflightEstablished: Bool
    public var timezoneID: String?
    public var days: [String: DailyAggregate]
    public var messageIndex: [String: MessageLedgerEntry]
    public var chats: [String: ChatSyncLocator]
    public var outbox: [PendingBatch]
    public var supersededOutbox: [SupersededBatch]
    public var sequenceRebaseRequired: Bool

    public init(
        nextSequence: Int = 1,
        preflightEstablished: Bool = false,
        timezoneID: String? = nil,
        days: [String: DailyAggregate] = [:],
        messageIndex: [String: MessageLedgerEntry] = [:],
        chats: [String: ChatSyncLocator] = [:],
        outbox: [PendingBatch] = [],
        supersededOutbox: [SupersededBatch] = [],
        sequenceRebaseRequired: Bool = false
    ) {
        self.nextSequence = nextSequence
        self.preflightEstablished = preflightEstablished
        self.timezoneID = timezoneID
        self.days = days
        self.messageIndex = messageIndex
        self.chats = chats
        self.outbox = outbox
        self.supersededOutbox = supersededOutbox
        self.sequenceRebaseRequired = sequenceRebaseRequired
    }


    private enum CodingKeys: String, CodingKey {
        case nextSequence, preflightEstablished, timezoneID, days, messageIndex, chats, outbox
        case supersededOutbox, sequenceRebaseRequired
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        nextSequence = try values.decode(Int.self, forKey: .nextSequence)
        preflightEstablished = try values.decode(Bool.self, forKey: .preflightEstablished)
        timezoneID = try values.decodeIfPresent(String.self, forKey: .timezoneID)
        days = try values.decode([String: DailyAggregate].self, forKey: .days)
        messageIndex = try values.decode([String: MessageLedgerEntry].self, forKey: .messageIndex)
        chats = try values.decode([String: ChatSyncLocator].self, forKey: .chats)
        outbox = try values.decode([PendingBatch].self, forKey: .outbox)
        supersededOutbox = try values.decodeIfPresent(
            [SupersededBatch].self,
            forKey: .supersededOutbox
        ) ?? []
        sequenceRebaseRequired = try values.decodeIfPresent(
            Bool.self,
            forKey: .sequenceRebaseRequired
        ) ?? false
    }
}

public struct BridgeState: Codable, Equatable, Sendable {
    public static let currentVersion = 2
    public static let maxAccounts = 32
    public static let maxOutboxItems = 512
    public static let maxMessageIndexItems = 250_000
    public static let maxChats = 25_000

    public var version: Int
    public var syncEnabled: Bool
    public var configuration: BridgeDurableConfiguration?
    public var sequenceRecoveryRequired: Bool
    public var destinationBinding: String?
    public var indexKeyBinding: String?
    public var writerGrant: DurableWriterGrant?
    public var accounts: [String: AccountSyncState]

    public init(
        version: Int = currentVersion,
        syncEnabled: Bool = false,
        configuration: BridgeDurableConfiguration? = nil,
        sequenceRecoveryRequired: Bool = false,
        destinationBinding: String? = nil,
        indexKeyBinding: String? = nil,
        writerGrant: DurableWriterGrant? = nil,
        accounts: [String: AccountSyncState] = [:]
    ) {
        self.version = version
        self.syncEnabled = syncEnabled
        self.configuration = configuration
        self.sequenceRecoveryRequired = sequenceRecoveryRequired
        self.destinationBinding = destinationBinding
        self.indexKeyBinding = indexKeyBinding
        self.writerGrant = writerGrant
        self.accounts = accounts
    }

    private enum CodingKeys: String, CodingKey {
        case version, syncEnabled, configuration, sequenceRecoveryRequired
        case destinationBinding, indexKeyBinding, writerGrant, accounts
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try values.decode(Int.self, forKey: .version)
        guard decodedVersion == 1 || decodedVersion == Self.currentVersion else {
            throw BridgeFailure.invalidState
        }
        version = Self.currentVersion
        syncEnabled = try values.decode(Bool.self, forKey: .syncEnabled)
        configuration = try values.decodeIfPresent(
            BridgeDurableConfiguration.self,
            forKey: .configuration
        )
        sequenceRecoveryRequired = try values.decode(
            Bool.self,
            forKey: .sequenceRecoveryRequired
        )
        destinationBinding = try values.decodeIfPresent(String.self, forKey: .destinationBinding)
        indexKeyBinding = try values.decodeIfPresent(String.self, forKey: .indexKeyBinding)
        writerGrant = try values.decodeIfPresent(DurableWriterGrant.self, forKey: .writerGrant)
        accounts = try values.decode([String: AccountSyncState].self, forKey: .accounts)
    }

    public func validate() throws {
        guard version == Self.currentVersion,
              accounts.count <= Self.maxAccounts,
              destinationBinding == nil || Self.validBinding(destinationBinding!),
              indexKeyBinding == nil || Self.validBinding(indexKeyBinding!)
        else { throw BridgeFailure.invalidState }

        if let configuration {
            guard configuration.revision > 0,
                  configuration.canonicalCRMOrigin.utf8.count <= 2_048,
                  (configuration.acceptedSecurityModelIdentifier?.utf8.count ?? 0) <= 128,
                  (configuration.acceptedHostBuildIdentifier?.utf8.count ?? 0) <= 128,
                  let url = URL(string: configuration.canonicalCRMOrigin),
                  let origin = try? CRMOrigin(url),
                  origin.url.absoluteString == configuration.canonicalCRMOrigin,
                  destinationBinding == (try? BridgeIdentity.stateBinding(for: origin.url))
            else { throw BridgeFailure.invalidState }

            let currentAcceptance =
                configuration.acceptedSecurityModelIdentifier == BridgeSecurityModel.identifier &&
                configuration.acceptedHostBuildIdentifier == BridgeSecurityModel.hostBuildIdentifier &&
                configuration.loopbackSourceAccepted &&
                configuration.writerCoordinationAccepted
            let clearedAcceptance =
                configuration.acceptedSecurityModelIdentifier == nil &&
                configuration.acceptedHostBuildIdentifier == nil &&
                !configuration.loopbackSourceAccepted &&
                !configuration.writerCoordinationAccepted
            guard syncEnabled ? currentAcceptance : clearedAcceptance else {
                throw BridgeFailure.invalidState
            }
        } else {
            guard !syncEnabled, destinationBinding == nil else { throw BridgeFailure.invalidState }
        }

        let outboxCount = accounts.values.reduce(0) { $0 + $1.outbox.count }
        let supersededCount = accounts.values.reduce(0) { $0 + $1.supersededOutbox.count }
        let messageCount = accounts.values.reduce(0) { $0 + $1.messageIndex.count }
        let chatCount = accounts.values.reduce(0) { $0 + $1.chats.count }
        guard outboxCount + supersededCount <= Self.maxOutboxItems,
              messageCount <= Self.maxMessageIndexItems,
              chatCount <= Self.maxChats,
              accounts.values.allSatisfy({ $0.nextSequence > 0 && $0.outbox.count <= 1 })
        else { throw BridgeFailure.stateCapacity }

        if let writerGrant {
            guard Self.validWriterGrantID(writerGrant.grantID),
                  writerGrant.ownedEpoch == nil || writerGrant.ownedEpoch! > 0
            else { throw BridgeFailure.invalidState }
        }
        if supersededCount > 0 {
            guard writerGrant?.reconciliationRequired == true else {
                throw BridgeFailure.invalidState
            }
        }

        for (accountLaneID, account) in accounts {
            guard account.timezoneID == nil || TimeZone(identifier: account.timezoneID!) != nil,
                  !account.preflightEstablished || account.timezoneID != nil
            else { throw BridgeFailure.invalidState }
            guard account.chats.values.allSatisfy({ locator in
                guard let cursor = locator.newestCursor else { return true }
                return BridgeValidation.cursor(cursor) != nil
            }) else { throw BridgeFailure.invalidState }
            try Self.validatePending(accountLaneID: accountLaneID, account: account)
            for superseded in account.supersededOutbox {
                try Self.validatePending(
                    accountLaneID: accountLaneID,
                    pending: superseded.pending,
                    expectedSequence: nil
                )
                guard !superseded.remainingDayKeys.isEmpty,
                      superseded.remainingDayKeys.isSubset(
                          of: Set(superseded.pending.affectedDayRevisions.keys)
                      )
                else { throw BridgeFailure.invalidState }
            }
        }
    }

    private static func validBinding(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    static func validWriterGrantID(_ value: String) -> Bool {
        (32 ... 128).contains(value.utf8.count) && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
                ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
    }

    private static func validatePending(
        accountLaneID: String,
        account: AccountSyncState
    ) throws {
        guard let pending = account.outbox.first else { return }
        try validatePending(
            accountLaneID: accountLaneID,
            pending: pending,
            expectedSequence: account.nextSequence
        )
    }

    private static func validatePending(
        accountLaneID: String,
        pending: PendingBatch,
        expectedSequence: Int?
    ) throws {
        guard pending.accountLaneID == accountLaneID,
              expectedSequence == nil || pending.sequence == expectedSequence,
              !pending.body.isEmpty,
              pending.body.count <= 512_000,
              pending.attemptCount >= 0,
              pending.attemptCount <= 100,
              pending.affectedDayRevisions.count == pending.activityDayCount,
              pending.affectedDayRevisions.values.allSatisfy({ $0 > 0 })
        else { throw BridgeFailure.invalidState }

        let hasFence = pending.writerGrantID != nil || pending.writerEpoch != nil
        if hasFence {
            guard let grantID = pending.writerGrantID,
                  validWriterGrantID(grantID),
                  let epoch = pending.writerEpoch,
                  epoch > 0
            else { throw BridgeFailure.invalidState }
        }

        let batch: CRMChatBatch
        do {
            batch = try JSONDecoder().decode(CRMChatBatch.self, from: pending.body)
        } catch {
            throw BridgeFailure.invalidState
        }
        guard batch.accountID == accountLaneID,
              batch.batchID == pending.batchID,
              batch.sequence == pending.sequence,
              batch.identities.count == pending.identityCount,
              batch.activityDays.count == pending.activityDayCount,
              !batch.identities.isEmpty,
              !batch.activityDays.isEmpty
        else { throw BridgeFailure.invalidState }

        let bodyDayKeys = Set(batch.activityDays.map {
            BridgeIdentity.dayKey(
                network: $0.network,
                peerID: $0.peerID,
                localDate: $0.localDate
            )
        })
        guard bodyDayKeys == Set(pending.affectedDayRevisions.keys) else {
            throw BridgeFailure.invalidState
        }

        let identityLanes = Set(batch.identities.map { "\($0.network)\0\($0.peerID)" })
        let activityLanes = Set(batch.activityDays.map { "\($0.network)\0\($0.peerID)" })
        guard identityLanes == activityLanes else { throw BridgeFailure.invalidState }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard (try? encoder.encode(batch)) == pending.body else {
            throw BridgeFailure.invalidState
        }
    }
}
