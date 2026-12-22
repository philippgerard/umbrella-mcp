import Foundation

public struct BeeperBridge: Codable, Equatable, Sendable {
    public let id: String
    public let type: String
    public let provider: String

    public init(id: String, type: String, provider: String) {
        self.id = id
        self.type = type
        self.provider = provider
    }
}

public struct BeeperUser: Codable, Equatable, Sendable {
    public let id: String
    public let username: String?
    public let phoneNumber: String?
    public let email: String?
    public let fullName: String?
    public let isSelf: Bool?

    public init(
        id: String,
        username: String? = nil,
        phoneNumber: String? = nil,
        email: String? = nil,
        fullName: String? = nil,
        isSelf: Bool? = nil
    ) {
        self.id = id
        self.username = username
        self.phoneNumber = phoneNumber
        self.email = email
        self.fullName = fullName
        self.isSelf = isSelf
    }
}

public struct BeeperAccount: Codable, Equatable, Sendable {
    public let accountID: String
    public let bridge: BeeperBridge
    public let user: BeeperUser
    public let status: String

    public init(accountID: String, bridge: BeeperBridge, user: BeeperUser, status: String) {
        self.accountID = accountID
        self.bridge = bridge
        self.user = user
        self.status = status
    }
}

public struct BeeperParticipant: Codable, Equatable, Sendable {
    public let id: String
    public let username: String?
    public let phoneNumber: String?
    public let email: String?
    public let fullName: String?
    public let isSelf: Bool?
    public let isPending: Bool?
    public let isNetworkBot: Bool?

    public init(
        id: String,
        username: String? = nil,
        phoneNumber: String? = nil,
        email: String? = nil,
        fullName: String? = nil,
        isSelf: Bool? = nil,
        isPending: Bool? = nil,
        isNetworkBot: Bool? = nil
    ) {
        self.id = id
        self.username = username
        self.phoneNumber = phoneNumber
        self.email = email
        self.fullName = fullName
        self.isSelf = isSelf
        self.isPending = isPending
        self.isNetworkBot = isNetworkBot
    }
}

public struct BeeperParticipants: Codable, Equatable, Sendable {
    public let items: [BeeperParticipant]
    public let hasMore: Bool
    public let total: Int

    public init(items: [BeeperParticipant], hasMore: Bool, total: Int) {
        self.items = items
        self.hasMore = hasMore
        self.total = total
    }
}

public struct BeeperChatMerge: Codable, Equatable, Sendable {
    public let chatIDs: [String]

    public init(chatIDs: [String]) {
        self.chatIDs = chatIDs
    }
}

/// Intentionally narrow. Chat title, description, draft, avatars, and every
/// other content-bearing field are ignored by `Decodable`.
public struct BeeperChat: Codable, Equatable, Sendable {
    public let id: String
    public let accountID: String
    public let type: String
    public let participants: BeeperParticipants
    public let lastActivity: String?
    public let merge: BeeperChatMerge?
    public let mergedIntoChatID: String?

    public init(
        id: String,
        accountID: String,
        type: String,
        participants: BeeperParticipants,
        lastActivity: String? = nil,
        merge: BeeperChatMerge? = nil,
        mergedIntoChatID: String? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.type = type
        self.participants = participants
        self.lastActivity = lastActivity
        self.merge = merge
        self.mergedIntoChatID = mergedIntoChatID
    }
}

public struct BeeperSendStatus: Codable, Equatable, Sendable {
    public let status: String

    public init(status: String) {
        self.status = status
    }
}

/// Intentionally narrow. Message bodies, sender names, attachments,
/// transcriptions, links, mentions, reactions, and diagnostics are never
/// represented by this type.
public struct BeeperMessage: Codable, Equatable, Sendable {
    public let id: String
    public let chatID: String
    public let accountID: String
    public let senderID: String
    public let timestamp: String
    public let sortKey: String
    public let type: String?
    public let isSender: Bool?
    public let isHidden: Bool?
    public let isDeleted: Bool?
    public let sendStatus: BeeperSendStatus?

    public init(
        id: String,
        chatID: String,
        accountID: String,
        senderID: String,
        timestamp: String,
        sortKey: String,
        type: String? = nil,
        isSender: Bool? = nil,
        isHidden: Bool? = nil,
        isDeleted: Bool? = nil,
        sendStatus: BeeperSendStatus? = nil
    ) {
        self.id = id
        self.chatID = chatID
        self.accountID = accountID
        self.senderID = senderID
        self.timestamp = timestamp
        self.sortKey = sortKey
        self.type = type
        self.isSender = isSender
        self.isHidden = isHidden
        self.isDeleted = isDeleted
        self.sendStatus = sendStatus
    }
}

public struct BeeperChatPage: Codable, Equatable, Sendable {
    public let items: [BeeperChat]
    public let hasMore: Bool
    public let oldestCursor: String?
    public let newestCursor: String?

    public init(
        items: [BeeperChat],
        hasMore: Bool,
        oldestCursor: String?,
        newestCursor: String?
    ) {
        self.items = items
        self.hasMore = hasMore
        self.oldestCursor = oldestCursor
        self.newestCursor = newestCursor
    }
}

public struct BeeperMessagePage: Codable, Equatable, Sendable {
    public let items: [BeeperMessage]
    public let hasMore: Bool
    public let oldestCursor: String?
    public let newestCursor: String?

    public init(
        items: [BeeperMessage],
        hasMore: Bool,
        oldestCursor: String?,
        newestCursor: String?
    ) {
        self.items = items
        self.hasMore = hasMore
        self.oldestCursor = oldestCursor
        self.newestCursor = newestCursor
    }
}
