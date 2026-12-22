import AppKit
import CryptoKit
import Foundation
import XCTest
@testable import UmbrellaBeeperBridge

@MainActor
final class BridgeCoreTests: XCTestCase {
    private let now = BridgeDates.parse("2026-08-10T12:00:00.000Z")!
    private let stateKey = Data(repeating: 0x42, count: 32)

    func testMenuBarSystemImageExists() {
        XCTAssertNotNil(
            NSImage(
                systemSymbolName: BridgeAppPresentation.menuBarSystemImageName,
                accessibilityDescription: nil
            )
        )
    }

    func testContentBearingSourceFieldsAreNotModeledOrReencoded() throws {
        let canary = "CANARY-MESSAGE-CONTENT"
        let messageJSON = Data("""
        {
          "id":"message-1","chatID":"chat-1","accountID":"route-1",
          "senderID":"peer-1","timestamp":"2026-08-09T10:00:00Z","sortKey":"1",
          "type":"TEXT","isSender":false,"text":"\(canary)",
          "attachments":[{"fileName":"\(canary)"}],"links":[{"title":"\(canary)"}]
        }
        """.utf8)
        let message = try JSONDecoder().decode(BeeperMessage.self, from: messageJSON)
        let projectedMessage = try JSONEncoder().encode(message)
        XCTAssertFalse(projectedMessage.contains(Data(canary.utf8)))
        XCTAssertFalse(projectedMessage.contains(Data("text".utf8)))

        let chatJSON = Data("""
        {
          "id":"chat-1","accountID":"route-1","type":"single",
          "participants":{"items":[],"hasMore":false,"total":0},
          "title":"\(canary)","description":"\(canary)",
          "draft":{"text":"\(canary)"}
        }
        """.utf8)
        let chat = try JSONDecoder().decode(BeeperChat.self, from: chatJSON)
        let projectedChat = try JSONEncoder().encode(chat)
        XCTAssertFalse(projectedChat.contains(Data(canary.utf8)))
        XCTAssertFalse(projectedChat.contains(Data("draft".utf8)))
    }

    func testStableLaneUsesNetworkAndStableSelfUserID() throws {
        let first = try BridgeIdentity.accountLaneID(
            bridgeType: "telegram",
            selfUserID: "self-stable"
        )
        XCTAssertEqual(
            first,
            try BridgeIdentity.accountLaneID(
                bridgeType: "telegram",
                selfUserID: "self-stable"
            )
        )
        XCTAssertNotEqual(
            first,
            try BridgeIdentity.accountLaneID(bridgeType: "signal", selfUserID: "self-stable")
        )
        XCTAssertFalse(first.contains("self-stable"))
    }

    func testMergedChatMetadataDecodesWithoutRetainingContent() throws {
        let data = Data("""
        {
          "id":"merged-parent","accountID":"matrix","type":"single",
          "participants":{"items":[],"hasMore":false,"total":0},
          "merge":{"chatIDs":["member-one","member-two"],
                   "defaultChatID":"member-one","title":"CANARY-MERGED-CONTENT"},
          "title":"CANARY-MERGED-CONTENT","draft":{"text":"CANARY-MERGED-CONTENT"}
        }
        """.utf8)
        let chat = try JSONDecoder().decode(BeeperChat.self, from: data)
        XCTAssertEqual(chat.merge?.chatIDs, ["member-one", "member-two"])
        XCTAssertNil(chat.mergedIntoChatID)
        let encoded = try JSONEncoder().encode(chat)
        XCTAssertNil(encoded.range(of: Data("CANARY-MERGED-CONTENT".utf8)))
        XCTAssertNil(encoded.range(of: Data("defaultChatID".utf8)))

        let memberData = Data("""
        {
          "id":"member-one","accountID":"route-one","type":"single",
          "participants":{"items":[],"hasMore":false,"total":0},
          "mergedIntoChatID":"merged-parent"
        }
        """.utf8)
        let member = try JSONDecoder().decode(BeeperChat.self, from: memberData)
        XCTAssertNil(member.merge)
        XCTAssertEqual(member.mergedIntoChatID, "merged-parent")
    }

    func testDuplicateRoutingAccountsForOneStableLaneAreSkipped() {
        let one = makeAccount(accountID: "route-one")
        let two = makeAccount(accountID: "route-two")
        XCTAssertTrue(SourceSelection.accounts([one, two]).isEmpty)
        let backfilling = BeeperAccount(
            accountID: "route-backfill",
            bridge: one.bridge,
            user: one.user,
            status: "backfilling"
        )
        XCTAssertTrue(SourceSelection.accounts([backfilling]).isEmpty)
    }

    func testDirectPeerRequiresCompleteTwoParticipantProof() throws {
        let account = makeAccount()
        let lonePeer = BeeperChat(
            id: "chat-1",
            accountID: account.accountID,
            type: "single",
            participants: BeeperParticipants(
                items: [makePeer()],
                hasMore: false,
                total: 2
            )
        )
        XCTAssertThrowsError(try SourceSelection.directPeer(chat: lonePeer, account: account))

        let complete = makeChat(account: account)
        XCTAssertEqual(try SourceSelection.directPeer(chat: complete, account: account).id, "peer-1")
    }

    func testDirectPeerAcceptsOneExplicitSelfWhenAccountIDFormatDiffers() throws {
        let account = makeAccount()
        let chat = BeeperChat(
            id: "chat-1",
            accountID: account.accountID,
            type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "participant-self", isSelf: true),
                    makePeer(),
                ],
                hasMore: false,
                total: 2
            )
        )

        XCTAssertEqual(try SourceSelection.directPeer(chat: chat, account: account).id, "peer-1")
    }

    func testDirectPeerRejectsConflictingSelfAndPeerEvidence() {
        let account = makeAccount()
        let conflictingAccountID = makeChat(
            account: account,
            participants: [
                BeeperParticipant(id: "participant-self", isSelf: true),
                BeeperParticipant(id: account.user.id, isSelf: false),
            ]
        )
        XCTAssertThrowsError(
            try SourceSelection.directPeer(chat: conflictingAccountID, account: account)
        )

        let twoExplicitSelfParticipants = makeChat(
            account: account,
            participants: [
                BeeperParticipant(id: "participant-self", isSelf: true),
                BeeperParticipant(id: "another-self", isSelf: true),
            ]
        )
        XCTAssertThrowsError(
            try SourceSelection.directPeer(chat: twoExplicitSelfParticipants, account: account)
        )

        let duplicateIdentity = makeChat(
            account: account,
            participants: [
                BeeperParticipant(id: "same-participant", isSelf: true),
                BeeperParticipant(id: "same-participant", isSelf: false),
            ]
        )
        XCTAssertThrowsError(
            try SourceSelection.directPeer(chat: duplicateIdentity, account: account)
        )
    }

    func testReplayIsNoOpAndInvalidRefreshCannotDecrementPriorCount() throws {
        let account = makeAccount()
        let peer = try PeerProfile(participant: makePeer())
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: account.bridge.type,
            selfUserID: account.user.id
        )
        let key = BridgeIdentity.indexKey(from: stateKey)
        let success = makeMessage(
            senderID: account.user.id,
            isSender: true,
            status: "SUCCESS"
        )
        var state = AccountSyncState(timezoneID: "Europe/Berlin")

        var summary = MessageAggregator.apply(
            messages: [success], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )
        XCTAssertEqual(summary.counted, 1)
        let initialDay = try XCTUnwrap(state.days.values.first)
        XCTAssertEqual(initialDay.outboundCount, 1)

        summary = MessageAggregator.apply(
            messages: [success], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )
        XCTAssertEqual(summary.skipped, 1)
        XCTAssertEqual(state.days.values.first?.revision, initialDay.revision)

        let pending = makeMessage(
            senderID: account.user.id,
            isSender: true,
            status: "PENDING"
        )
        _ = MessageAggregator.apply(
            messages: [pending], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )
        XCTAssertEqual(state.days.values.first?.outboundCount, 1)
        XCTAssertEqual(state.messageIndex.count, 1)

        _ = MessageAggregator.apply(
            messages: [], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )
        XCTAssertEqual(state.days.values.first?.outboundCount, 1)
    }

    func testContradictoryDirectionAndCrossScopeDeletionAreIgnored() throws {
        let account = makeAccount()
        let peer = try PeerProfile(participant: makePeer())
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: account.bridge.type,
            selfUserID: account.user.id
        )
        let key = BridgeIdentity.indexKey(from: stateKey)
        var state = AccountSyncState(timezoneID: "Europe/Berlin")
        let inbound = makeMessage(senderID: peer.id, isSender: false)
        _ = MessageAggregator.apply(
            messages: [inbound], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )

        let contradiction = makeMessage(
            id: "message-2", senderID: peer.id, isSender: true
        )
        let contradictionSummary = MessageAggregator.apply(
            messages: [contradiction], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )
        XCTAssertEqual(contradictionSummary.skipped, 1)
        XCTAssertEqual(state.messageIndex.count, 1)

        let wrongScopeDeletion = makeMessage(
            accountID: "another-route", senderID: peer.id,
            isSender: false, deleted: true
        )
        _ = MessageAggregator.apply(
            messages: [wrongScopeDeletion], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )
        XCTAssertEqual(state.messageIndex.count, 1)
        XCTAssertEqual(state.days.values.first?.inboundCount, 1)

        let deletion = makeMessage(senderID: peer.id, isSender: false, deleted: true)
        let deletionSummary = MessageAggregator.apply(
            messages: [deletion], chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )
        XCTAssertEqual(deletionSummary.removed, 1)
        XCTAssertEqual(state.days.values.first?.totalCount, 0)
    }

    func testDirectionUsesSenderFlagAgainstProvenPeerAndExactIDFallback() throws {
        let account = makeAccount()
        let peer = try PeerProfile(participant: makePeer())
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: account.bridge.type,
            selfUserID: account.user.id
        )
        let key = BridgeIdentity.indexKey(from: stateKey)
        var state = AccountSyncState(timezoneID: "Europe/Berlin")
        let messages = [
            makeMessage(id: "flagged-outbound", senderID: "participant-self", isSender: true),
            makeMessage(id: "flagged-peer-conflict", senderID: peer.id, isSender: true),
            makeMessage(id: "flagged-inbound", senderID: peer.id, isSender: false),
            makeMessage(id: "flagged-self-conflict", senderID: "participant-self", isSender: false),
            makeMessage(id: "fallback-outbound", senderID: account.user.id, isSender: nil),
            makeMessage(id: "fallback-inbound", senderID: peer.id, isSender: nil),
            makeMessage(id: "fallback-unknown", senderID: "participant-self", isSender: nil),
        ]

        let summary = MessageAggregator.apply(
            messages: messages, chatID: "chat-1", account: account,
            accountLaneID: lane, network: .telegram, peer: peer,
            timezone: TimeZone(identifier: "Europe/Berlin")!, indexKey: key,
            now: now, state: &state
        )

        XCTAssertEqual(summary.counted, 4)
        XCTAssertEqual(summary.skipped, 3)
        XCTAssertEqual(state.messageIndex.count, 4)
        XCTAssertEqual(state.days.values.first?.outboundCount, 2)
        XCTAssertEqual(state.days.values.first?.inboundCount, 2)
    }

    func testReceiptForOlderSnapshotKeepsNewerRevisionDirty() throws {
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: "telegram", selfUserID: "self-1"
        )
        var account = AccountSyncState(
            nextSequence: 1,
            preflightEstablished: true,
            timezoneID: "Europe/Berlin",
            days: ["placeholder": makeDay(revision: 1)]
        )
        let realKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-1", localDate: "2026-08-09"
        )
        account.days = [realKey: makeDay(revision: 1)]
        let limits = standardLimits()
        let pending = try XCTUnwrap(BatchQueue.enqueueNext(
            accountLaneID: lane,
            timezone: TimeZone(identifier: "Europe/Berlin")!,
            limits: limits,
            fence: writerFence(),
            state: &account,
            now: now,
            batchID: "batch-1"
        ))
        let exactBytes = pending.body

        account.days[realKey]?.revision += 1
        account.days[realKey]?.outboundCount += 1
        account.days[realKey]?.dirty = true
        try BatchQueue.accept(
            CRMReceipt(
                accepted: true,
                receiptID: UUID().uuidString,
                operation: "accepted",
                sequence: 1,
                identityCount: pending.identityCount,
                activityDayCount: pending.activityDayCount
            ),
            state: &account
        )
        XCTAssertTrue(account.outbox.isEmpty)
        XCTAssertTrue(account.days[realKey]!.dirty)
        XCTAssertTrue(account.days[realKey]!.exported)
        XCTAssertEqual(exactBytes, pending.body)
    }

    func testSplitReplacementReceiptsShrinkSupersededCoverageWithoutMutatingBody() throws {
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: "telegram", selfUserID: "self-1"
        )
        let firstKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-1", localDate: "2026-08-08"
        )
        let secondKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-1", localDate: "2026-08-09"
        )
        var account = AccountSyncState(
            preflightEstablished: true,
            timezoneID: "Europe/Berlin",
            days: [
                firstKey: makeDay(localDate: "2026-08-08", revision: 1),
                secondKey: makeDay(localDate: "2026-08-09", revision: 1),
            ]
        )
        let old = try XCTUnwrap(BatchQueue.enqueueNext(
            accountLaneID: lane,
            timezone: TimeZone(identifier: "Europe/Berlin")!,
            limits: standardLimits(),
            fence: writerFence(),
            state: &account,
            now: now,
            batchID: "old-batch"
        ))
        let immutableBody = old.body
        account.outbox.removeAll()
        account.supersededOutbox = [SupersededBatch(pending: old)]
        account.days[firstKey]?.dirty = true
        account.days[secondKey]?.dirty = true
        let oneDay = CRMIntakeLimits(
            maxBatchBytes: 512_000,
            maxIdentities: 200,
            maxActivityDays: 1,
            maxDailyCount: 100_000,
            maxCoverageDays: 7_305
        )

        for sequence in 1 ... 2 {
            let replacement = try XCTUnwrap(BatchQueue.enqueueNext(
                accountLaneID: lane,
                timezone: TimeZone(identifier: "Europe/Berlin")!,
                limits: oneDay,
                fence: writerFence(),
                state: &account,
                now: now,
                batchID: "replacement-\(sequence)"
            ))
            try BatchQueue.accept(
                CRMReceipt(
                    accepted: true,
                    receiptID: UUID().uuidString,
                    operation: "accepted",
                    sequence: sequence,
                    identityCount: replacement.identityCount,
                    activityDayCount: replacement.activityDayCount
                ),
                state: &account
            )
            if sequence == 1 {
                XCTAssertEqual(account.supersededOutbox.count, 1)
                XCTAssertEqual(account.supersededOutbox[0].remainingDayKeys.count, 1)
                XCTAssertEqual(account.supersededOutbox[0].pending.body, immutableBody)
            }
        }
        XCTAssertTrue(account.supersededOutbox.isEmpty)
    }

    func testBatchQueueLeavesExcludedPeerDayDirtyWhilePublishingAnotherPeer() throws {
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: "telegram", selfUserID: "self-1"
        )
        let deferredKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-deferred", localDate: "2026-08-09"
        )
        let healthyKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-healthy", localDate: "2026-08-09"
        )
        var account = AccountSyncState(
            nextSequence: 1,
            preflightEstablished: true,
            timezoneID: "Europe/Berlin",
            days: [
                deferredKey: makeDay(peerID: "peer-deferred", revision: 1),
                healthyKey: makeDay(peerID: "peer-healthy", revision: 1),
            ]
        )

        let pending = try XCTUnwrap(BatchQueue.enqueueNext(
            accountLaneID: lane,
            timezone: TimeZone(identifier: "Europe/Berlin")!,
            limits: standardLimits(),
            fence: writerFence(),
            excludingDayKeys: [deferredKey],
            state: &account,
            now: now,
            batchID: "healthy-only"
        ))

        let batch = try JSONDecoder().decode(CRMChatBatch.self, from: pending.body)
        XCTAssertEqual(pending.affectedDayRevisions, [healthyKey: 1])
        XCTAssertEqual(batch.identities.map(\.peerID), ["peer-healthy"])
        XCTAssertEqual(batch.activityDays.map(\.peerID), ["peer-healthy"])
        XCTAssertTrue(account.days[deferredKey]?.dirty == true)
        XCTAssertFalse(account.days[healthyKey]?.dirty == true)
    }

    func testCoverageLimitIsInclusiveAndDSTFutureDayIsDeferred() throws {
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: "telegram", selfUserID: "self-1"
        )
        let firstKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-1", localDate: "2026-08-08"
        )
        let secondKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-1", localDate: "2026-08-09"
        )
        var account = AccountSyncState(
            timezoneID: "Europe/Berlin",
            days: [
                firstKey: makeDay(localDate: "2026-08-08", revision: 1),
                secondKey: makeDay(localDate: "2026-08-09", revision: 1),
            ]
        )
        let oneDay = CRMIntakeLimits(
            maxBatchBytes: 512_000, maxIdentities: 200,
            maxActivityDays: 500, maxDailyCount: 100_000, maxCoverageDays: 1
        )
        let pending = try XCTUnwrap(BatchQueue.enqueueNext(
            accountLaneID: lane,
            timezone: TimeZone(identifier: "Europe/Berlin")!,
            limits: oneDay,
            fence: writerFence(),
            state: &account,
            now: now
        ))
        XCTAssertEqual(pending.activityDayCount, 1)

        let dstDate = "2026-11-01"
        let dstKey = BridgeIdentity.dayKey(
            network: "telegram", peerID: "peer-1", localDate: dstDate
        )
        var dstAccount = AccountSyncState(
            timezoneID: "America/New_York",
            days: [dstKey: makeDay(
                localDate: dstDate,
                first: "2026-11-01T04:30:00.000Z",
                last: "2026-11-01T04:30:00.000Z",
                revision: 1
            )]
        )
        let localMidnight = BridgeDates.parse("2026-11-01T04:00:00.000Z")!
        XCTAssertNil(try BatchQueue.enqueueNext(
            accountLaneID: lane,
            timezone: TimeZone(identifier: "America/New_York")!,
            limits: standardLimits(),
            fence: writerFence(),
            state: &dstAccount,
            now: localMidnight
        ))
        XCTAssertTrue(dstAccount.days[dstKey]!.dirty)
    }

    func testRetryAfterAndCRMOriginValidationAreBounded() throws {
        XCTAssertEqual(RetryAfter.seconds("12"), 12)
        XCTAssertEqual(RetryAfter.seconds("999999"), 3_600)
        XCTAssertNil(RetryAfter.seconds("-1"))
        XCTAssertNil(RetryAfter.seconds("nonsense"))
        XCTAssertNoThrow(try CRMOrigin(URL(string: "https://crm.example.test")!))
        XCTAssertThrowsError(try CRMOrigin(URL(string: "http://crm.example.test")!))
        XCTAssertThrowsError(try CRMOrigin(URL(string: "https://crm.example.test/path")!))
        XCTAssertThrowsError(try CRMOrigin(URL(string: "https://user@crm.example.test")!))
    }

    private func makeAccount(accountID: String = "route-1") -> BeeperAccount {
        BeeperAccount(
            accountID: accountID,
            bridge: BeeperBridge(id: "bridge-1", type: "telegram", provider: "cloud"),
            user: BeeperUser(id: "self-1", isSelf: true),
            status: "connected"
        )
    }

    private func makePeer() -> BeeperParticipant {
        BeeperParticipant(
            id: "peer-1",
            username: "alice",
            phoneNumber: "+12025550100",
            email: "alice@example.test",
            fullName: "Alice Example",
            isSelf: false
        )
    }

    private func makeChat(
        account: BeeperAccount,
        participants: [BeeperParticipant]? = nil
    ) -> BeeperChat {
        BeeperChat(
            id: "chat-1",
            accountID: account.accountID,
            type: "single",
            participants: BeeperParticipants(
                items: participants ?? [
                    BeeperParticipant(id: account.user.id, isSelf: true),
                    makePeer(),
                ],
                hasMore: false,
                total: 2
            )
        )
    }

    private func makeMessage(
        id: String = "message-1",
        accountID: String = "route-1",
        senderID: String,
        isSender: Bool?,
        status: String? = nil,
        deleted: Bool = false
    ) -> BeeperMessage {
        BeeperMessage(
            id: id,
            chatID: "chat-1",
            accountID: accountID,
            senderID: senderID,
            timestamp: "2026-08-09T10:00:00.000Z",
            sortKey: "1",
            type: "TEXT",
            isSender: isSender,
            isDeleted: deleted,
            sendStatus: status.map(BeeperSendStatus.init(status:))
        )
    }

    private func makeDay(
        localDate: String = "2026-08-09",
        first: String = "2026-08-09T10:00:00.000Z",
        last: String = "2026-08-09T10:00:00.000Z",
        peerID: String = "peer-1",
        revision: Int
    ) -> DailyAggregate {
        DailyAggregate(
            network: "telegram", peerID: peerID,
            displayName: "Alice Example", phoneE164: "+12025550100",
            email: "alice@example.test", username: "alice",
            localDate: localDate, firstAtUTC: first, lastAtUTC: last,
            inboundCount: 1, outboundCount: 0,
            revision: revision, dirty: true, exported: false
        )
    }

    private func standardLimits() -> CRMIntakeLimits {
        CRMIntakeLimits(
            maxBatchBytes: 512_000,
            maxIdentities: 200,
            maxActivityDays: 500,
            maxDailyCount: 100_000,
            maxCoverageDays: 7_305
        )
    }

    private func writerFence() -> CRMWriterFence {
        CRMWriterFence(grantID: "test-writer-grant-00000000000000", epoch: 1)
    }
}
