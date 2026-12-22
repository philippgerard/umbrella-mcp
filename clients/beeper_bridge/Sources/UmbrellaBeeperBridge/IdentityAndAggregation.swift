import CryptoKit
import Foundation

public enum SupportedNetwork: String, Codable, CaseIterable, Sendable {
    case signal
    case telegram
    case whatsapp

    public static func from(bridgeType: String) -> Self? {
        Self(rawValue: bridgeType.lowercased())
    }
}

public struct PeerProfile: Equatable, Sendable {
    public let id: String
    public let displayName: String?
    public let phoneE164: String?
    public let email: String?
    public let username: String?

    public init(participant: BeeperParticipant) throws {
        guard let id = BridgeValidation.opaqueID(participant.id, maxBytes: 256) else {
            throw BridgeFailure.ambiguousPeer
        }
        self.id = id
        self.displayName = Self.boundedText(participant.fullName, maxCharacters: 120)
        self.username = Self.boundedText(participant.username, maxCharacters: 128)
        self.phoneE164 = Self.e164(participant.phoneNumber)
        self.email = Self.email(participant.email)
    }

    private static func boundedText(_ value: String?, maxCharacters: Int) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxCharacters else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({
            !CharacterSet.controlCharacters.contains($0) &&
                !CharacterSet.illegalCharacters.contains($0) &&
                $0.properties.generalCategory != .format
        }) else { return nil }
        return trimmed
    }

    private static func e164(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "+" else { return nil }
        let digits = trimmed.dropFirst()
        guard (8 ... 15).contains(digits.count), digits.first != "0",
              digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 })
        else { return nil }
        return trimmed
    }

    private static func email(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.utf8.count <= 254,
              !trimmed.contains(where: { $0.isWhitespace }),
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) ||
                      $0.properties.generalCategory == .format
              })
        else { return nil }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, parts[1].contains(".") else { return nil }
        return trimmed
    }
}

public enum BridgeIdentity {
    private static let accountDomain = "umbrella-beeper-account:v1"
    private static let messageDomain = "umbrella-beeper-message-index:v1"
    private static let chatDomain = "umbrella-beeper-chat-index:v1"
    private static let dayDomain = "umbrella-beeper-day:v1"

    public static func stateKeyBinding(from stateKey: Data) -> String {
        let key = SymmetricKey(data: stateKey)
        let value = HMAC<SHA256>.authenticationCode(
            for: Data("umbrella-beeper-state-key-binding:v1".utf8),
            using: key
        )
        return Data(value).hex
    }

    public static func accountLaneID(bridgeType: String, selfUserID: String) throws -> String {
        guard SupportedNetwork.from(bridgeType: bridgeType) != nil,
              BridgeValidation.boundedOpaqueSourceID(selfUserID) != nil
        else { throw BridgeFailure.unsupportedAccount }
        let material = Data("\(accountDomain)\0\(bridgeType.lowercased())\0\(selfUserID)".utf8)
        return "beeper-account-v1-" + Data(SHA256.hash(data: material)).hex
    }

    public static func stateBinding(for destinationOrigin: URL) throws -> String {
        guard destinationOrigin.scheme == "https",
              destinationOrigin.host != nil,
              destinationOrigin.path.isEmpty || destinationOrigin.path == "/",
              destinationOrigin.user == nil,
              destinationOrigin.password == nil,
              destinationOrigin.query == nil,
              destinationOrigin.fragment == nil
        else { throw BridgeFailure.invalidConfiguration }
        return Data(SHA256.hash(data: Data(
            "umbrella-beeper-destination:v1\0\(destinationOrigin.absoluteString)".utf8
        ))).hex
    }

    public static func indexKey(from stateKey: Data) -> SymmetricKey {
        let key = SymmetricKey(data: stateKey)
        let digest = HMAC<SHA256>.authenticationCode(for: Data("umbrella-beeper-index-key:v1".utf8), using: key)
        return SymmetricKey(data: Data(digest))
    }

    public static func messageFingerprint(
        accountLaneID: String,
        chatID: String,
        messageID: String,
        indexKey: SymmetricKey
    ) -> String {
        let material = Data("\(messageDomain)\0\(accountLaneID)\0\(chatID)\0\(messageID)".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: material, using: indexKey)).hex
    }

    public static func chatFingerprint(
        accountLaneID: String,
        chatID: String,
        indexKey: SymmetricKey
    ) -> String {
        let material = Data("\(chatDomain)\0\(accountLaneID)\0\(chatID)".utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: material, using: indexKey)).hex
    }

    public static func dayKey(network: String, peerID: String, localDate: String) -> String {
        Data(SHA256.hash(data: Data(
            "\(dayDomain)\0\(network)\0\(peerID)\0\(localDate)".utf8
        ))).hex
    }
}

public enum BridgeValidation {
    /// Beeper cursors are opaque. Bound their encoded size without interpreting
    /// or normalizing their characters so the exact value can round-trip.
    public static let maximumCursorBytes = 4 * 1_024

    public static func opaqueID(_ value: String, maxBytes: Int) -> String? {
        guard !value.isEmpty, value.utf8.count <= maxBytes,
              value.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e })
        else { return nil }
        return value
    }

    public static func boundedOpaqueSourceID(_ value: String) -> String? {
        opaqueID(value, maxBytes: 512)
    }

    public static func cursor(_ value: String) -> String? {
        guard !value.isEmpty, value.utf8.count <= maximumCursorBytes else { return nil }
        return value
    }
}

extension Data {
    fileprivate var hex: String { map { String(format: "%02x", $0) }.joined() }
}

public struct AggregationSummary: Equatable, Sendable {
    public var counted = 0
    public var removed = 0
    public var skipped = 0
}

public enum MessageAggregator {
    private static let countedTypes: Set<String> = [
        "TEXT", "IMAGE", "VIDEO", "VOICE", "AUDIO", "FILE", "STICKER", "LOCATION",
    ]

    public static func apply(
        messages: [BeeperMessage],
        chatID: String,
        account: BeeperAccount,
        accountLaneID: String,
        network: SupportedNetwork,
        peer: PeerProfile,
        timezone: TimeZone,
        indexKey: SymmetricKey,
        now: Date = Date(),
        state: inout AccountSyncState
    ) -> AggregationSummary {
        var summary = AggregationSummary()
        var affectedDays = Set<String>()

        for message in messages {
            guard message.accountID == account.accountID,
                  message.chatID == chatID,
                  BridgeValidation.boundedOpaqueSourceID(message.id) != nil,
                  BridgeValidation.boundedOpaqueSourceID(message.chatID) != nil,
                  BridgeValidation.boundedOpaqueSourceID(message.accountID) != nil,
                  BridgeValidation.boundedOpaqueSourceID(message.senderID) != nil,
                  BridgeValidation.cursor(message.sortKey) != nil
            else {
                summary.skipped += 1
                continue
            }

            let fingerprint = BridgeIdentity.messageFingerprint(
                accountLaneID: accountLaneID,
                chatID: chatID,
                messageID: message.id,
                indexKey: indexKey
            )

            if message.isDeleted == true || message.isHidden == true {
                if let existing = state.messageIndex.removeValue(forKey: fingerprint) {
                    affectedDays.insert(existing.dayKey)
                    summary.removed += 1
                } else {
                    summary.skipped += 1
                }
                continue
            }

            guard let kind = message.type, countedTypes.contains(kind),
                  let timestamp = BridgeDates.parse(message.timestamp),
                  timestamp <= now.addingTimeInterval(300),
                  let direction = direction(message: message, account: account, peer: peer),
                  shouldCount(message: message, direction: direction)
            else {
                summary.skipped += 1
                continue
            }


            let localDate = BridgeDates.localDate(timestamp, timezone: timezone)
            let dayKey = BridgeIdentity.dayKey(
                network: network.rawValue,
                peerID: peer.id,
                localDate: localDate
            )

            var profileChanged = false
            if state.days[dayKey] == nil {
                state.days[dayKey] = DailyAggregate(
                    network: network.rawValue,
                    peerID: peer.id,
                    displayName: peer.displayName,
                    phoneE164: peer.phoneE164,
                    email: peer.email,
                    username: peer.username,
                    localDate: localDate
                )
                profileChanged = true
            } else if var existingDay = state.days[dayKey] {
                let before = existingDay
                existingDay.displayName = peer.displayName ?? existingDay.displayName
                existingDay.phoneE164 = peer.phoneE164 ?? existingDay.phoneE164
                existingDay.email = peer.email ?? existingDay.email
                existingDay.username = peer.username ?? existingDay.username
                profileChanged = existingDay != before
                state.days[dayKey] = existingDay
            }

            let replacement = MessageLedgerEntry(
                dayKey: dayKey,
                direction: direction,
                timestampUTC: BridgeDates.iso8601(timestamp)
            )
            let previous = state.messageIndex[fingerprint]
            if previous == replacement, !profileChanged {
                summary.skipped += 1
                continue
            }

            state.messageIndex[fingerprint] = replacement
            if let previous { affectedDays.insert(previous.dayKey) }
            affectedDays.insert(dayKey)
            summary.counted += 1
        }

        rebuild(dayKeys: affectedDays, state: &state)

        return summary
    }

    private static func direction(
        message: BeeperMessage,
        account: BeeperAccount,
        peer: PeerProfile
    ) -> MessageDirection? {
        if let isSender = message.isSender {
            if isSender { return message.senderID != peer.id ? .outbound : nil }
            return message.senderID == peer.id ? .inbound : nil
        }
        if message.senderID == peer.id { return .inbound }
        if message.senderID == account.user.id { return .outbound }
        return nil
    }

    private static func shouldCount(
        message: BeeperMessage,
        direction: MessageDirection
    ) -> Bool {
        guard direction == .outbound else { return true }
        guard let status = message.sendStatus?.status else { return true }
        return status == "SUCCESS"
    }

    private static func rebuild(dayKeys: Set<String>, state: inout AccountSyncState) {
        guard !dayKeys.isEmpty else { return }
        var entriesByDay: [String: [MessageLedgerEntry]] = [:]
        for entry in state.messageIndex.values where dayKeys.contains(entry.dayKey) {
            entriesByDay[entry.dayKey, default: []].append(entry)
        }

        for dayKey in dayKeys {
            guard var day = state.days[dayKey] else { continue }
            let entries = entriesByDay[dayKey] ?? []
            day.inboundCount = entries.count(where: { $0.direction == .inbound })
            day.outboundCount = entries.count(where: { $0.direction == .outbound })
            let timestamps = entries.compactMap { BridgeDates.parse($0.timestampUTC) }.sorted()
            day.firstAtUTC = timestamps.first.map(BridgeDates.iso8601)
            day.lastAtUTC = timestamps.last.map(BridgeDates.iso8601)
            day.revision += 1
            day.dirty = true
            state.days[dayKey] = day
        }
    }
}

public enum BridgeDates {
    public static func parse(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = formatter.date(from: value) { return parsed }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }

    public static func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    public static func localDate(_ date: Date, timezone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    public static func dayBounds(_ localDate: String, timezone: TimeZone) throws -> (Date, Date) {
        let parts = localDate.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { throw BridgeFailure.invalidTimestamp }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timezone
        guard let start = calendar.date(from: DateComponents(
            year: parts[0], month: parts[1], day: parts[2]
        )), let end = calendar.date(byAdding: .day, value: 1, to: start)
        else { throw BridgeFailure.invalidTimestamp }
        return (start, end)
    }
}
