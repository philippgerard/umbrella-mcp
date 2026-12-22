import Foundation
import XCTest
@testable import UmbrellaBeeperBridge

@MainActor
final class CursorDiagnosticsTests: XCTestCase {
    private let destination = try! CRMOrigin(URL(string: "https://crm.example.test")!)
    private let stateKey = Data(repeating: 0x5a, count: 32)

    func testRenderedRecordUsesOnlyPinnedClosedFields() {
        let identityCanaries = [
            "ACCOUNT-CANARY",
            "CHAT-CANARY",
            "MESSAGE-CANARY",
            "CURSOR-CANARY",
            "CONTENT-CANARY",
        ]
        let tokenCanary = "TOKEN-CANARY-bdapi-secret"
        let urlCanary = "https://private.example.test/URL-CANARY"
        let payloadCanary = #"{"PAYLOAD-CANARY":"private"}"#
        let providerCanary = "PROVIDER-CANARY"
        let messageTimestampCanary = "MESSAGE-TIMESTAMP-CANARY"
        let page = BeeperMessagePage(
            items: [
                message(
                    id: "\(identityCanaries[2])-\(urlCanary)",
                    accountID: "\(identityCanaries[0])-\(providerCanary)",
                    chatID: identityCanaries[1],
                    sortKey: "FIRST-\(identityCanaries[4])",
                    senderID: tokenCanary,
                    timestamp: messageTimestampCanary,
                    type: payloadCanary
                ),
                message(
                    id: "message-2",
                    accountID: identityCanaries[0],
                    chatID: identityCanaries[1],
                    sortKey: String(repeating: "x", count: 4_097) + identityCanaries[4]
                ),
            ],
            hasMore: true,
            oldestCursor: "",
            newestCursor: nil
        )

        let record = MessageCursorDiagnosticRecord.make(
            failure: .capacity,
            pass: .reconciliationBefore,
            site: .continuation,
            pageIndex: 7,
            requestCursor: identityCanaries[3],
            page: page
        )

        XCTAssertEqual(
            record.rendered,
            "event=message_cursor_failure failure=message_cursor_capacity " +
                "pass=reconciliation_before site=continuation page_index=7 item_count=2 " +
                "has_more=true request_cursor=present_bounded oldest_cursor=empty " +
                "newest_cursor=missing first_sort_key=present_bounded last_sort_key=over_capacity"
        )
        let hostileCanaries = identityCanaries + [
            tokenCanary,
            urlCanary,
            payloadCanary,
            providerCanary,
            messageTimestampCanary,
        ]
        for canary in hostileCanaries {
            XCTAssertFalse(record.rendered.contains(canary))
        }
        XCTAssertEqual(MessageCursorDiagnosticEmitter.subsystem, "dev.umbrella.beeper-bridge")
        XCTAssertEqual(MessageCursorDiagnosticEmitter.category, "sync-diagnostics")
        XCTAssertEqual(MessageCursorDiagnosticFailure.missing.rawValue, "message_cursor_missing")
        XCTAssertEqual(MessageCursorDiagnosticFailure.capacity.rawValue, "message_cursor_capacity")
        XCTAssertEqual(MessageCursorDiagnosticFailure.stalled.rawValue, "message_cursor_stalled")
        XCTAssertEqual(MessageCursorDiagnosticPass.initialHistory.rawValue, "initial_history")
        XCTAssertEqual(MessageCursorDiagnosticPass.incrementalAfter.rawValue, "incremental_after")
        XCTAssertEqual(
            MessageCursorDiagnosticPass.reconciliationBefore.rawValue,
            "reconciliation_before"
        )
    }

    func testCursorStateClassificationPinsExactUTF8Bounds() {
        XCTAssertEqual(MessageCursorDiagnosticValueState.classify(nil), .missing)
        XCTAssertEqual(MessageCursorDiagnosticValueState.classify(""), .empty)
        XCTAssertEqual(
            MessageCursorDiagnosticValueState.classify(String(repeating: "a", count: 4_096)),
            .presentBounded
        )
        XCTAssertEqual(
            MessageCursorDiagnosticValueState.classify(String(repeating: "a", count: 4_097)),
            .overCapacity
        )
    }

    func testEachCursorFailureEmitsExactlyOneRecord() async throws {
        let cases: [(DiagnosticBeeperMode, BridgeFailure, MessageCursorDiagnosticRecord)] = [
            (
                .checkpointMissing,
                .sourceCrawl(.messageCursorMissing),
                expectedRecord(
                    failure: .missing,
                    site: .checkpoint,
                    itemCount: 1,
                    hasMore: false,
                    firstSortKey: .empty,
                    lastSortKey: .empty
                )
            ),
            (
                .checkpointCapacity,
                .sourceCrawl(.messageCursorCapacity),
                expectedRecord(
                    failure: .capacity,
                    site: .checkpoint,
                    itemCount: 1,
                    hasMore: false,
                    firstSortKey: .overCapacity,
                    lastSortKey: .overCapacity
                )
            ),
            (
                .continuationMissing,
                .sourceCrawl(.messageCursorMissing),
                expectedRecord(
                    failure: .missing,
                    site: .continuation,
                    pageIndex: 1,
                    itemCount: 1,
                    requestCursor: .presentBounded,
                    firstSortKey: .empty,
                    lastSortKey: .empty
                )
            ),
            (
                .continuationCapacity,
                .sourceCrawl(.messageCursorCapacity),
                expectedRecord(
                    failure: .capacity,
                    site: .continuation,
                    itemCount: 1,
                    newestCursor: .presentBounded,
                    firstSortKey: .overCapacity,
                    lastSortKey: .overCapacity
                )
            ),
            (
                .stalled,
                .sourceCrawl(.messageCursorStalled),
                expectedRecord(
                    failure: .stalled,
                    site: .continuation,
                    pageIndex: 1,
                    itemCount: 1,
                    requestCursor: .presentBounded,
                    firstSortKey: .presentBounded,
                    lastSortKey: .presentBounded
                )
            ),
        ]

        for (mode, expectedFailure, expectedRecord) in cases {
            let collector = DiagnosticRecordCollector()
            let store = DiagnosticStateStore()
            let engine = try BridgeSyncEngine(
                testingBeeper: DiagnosticBeeper(mode: mode),
                crm: DiagnosticCRM(),
                store: store,
                stateKey: stateKey,
                destination: destination,
                unsafeWithoutProcessLockForTests: true,
                cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
            )
            try await engine.activate(consent: ownerConsent())

            do {
                _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_200))
                XCTFail("cursor failure was not raised for \(mode)")
            } catch {
                XCTAssertEqual(error as? BridgeFailure, expectedFailure)
            }

            XCTAssertEqual(collector.records(), [expectedRecord])
        }
    }

    func testSuccessfulCursorResolutionEmitsNoRecord() async throws {
        let collector = DiagnosticRecordCollector()
        let engine = try BridgeSyncEngine(
            testingBeeper: DiagnosticBeeper(mode: .success),
            crm: DiagnosticCRM(),
            store: DiagnosticStateStore(),
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true,
            cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
        )
        try await engine.activate(consent: ownerConsent())

        _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_200))

        XCTAssertTrue(collector.records().isEmpty)
    }

    func testPersistentBackwardPageDeferralEmitsNoFailureRecord() async throws {
        for mode in [DiagnosticBeeperMode.initialHistoryDeferred, .reconciliationDeferred] {
            let collector = DiagnosticRecordCollector()
            let beeper = DiagnosticBeeper(mode: mode)
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper,
                crm: DiagnosticCRM(),
                store: DiagnosticStateStore(),
                stateKey: stateKey,
                destination: destination,
                unsafeWithoutProcessLockForTests: true,
                cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
            )
            try await engine.activate(consent: ownerConsent())
            if mode == .reconciliationDeferred {
                _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_200))
            }

            let report = try await engine.synchronize(
                now: Date(timeIntervalSince1970: 1_786_363_260)
            )

            let messageCallCount = await beeper.messageCallCount()
            XCTAssertEqual(report.deferredChats, 1)
            XCTAssertEqual(messageCallCount, mode == .reconciliationDeferred ? 4 : 2)
            XCTAssertTrue(collector.records().isEmpty)
        }
    }

    func testPersistentInitialHistoryContinuationDeferralEmitsNoFailureRecord() async throws {
        let collector = DiagnosticRecordCollector()
        let beeper = DiagnosticBeeper(mode: .initialHistoryContinuationDeferred)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: DiagnosticCRM(),
            store: DiagnosticStateStore(),
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true,
            cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(
            now: Date(timeIntervalSince1970: 1_786_363_200)
        )

        let messageCallCount = await beeper.messageCallCount()
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(messageCallCount, 3)
        XCTAssertTrue(collector.records().isEmpty)
    }

    func testSuccessfulEmptyAfterHistoryRebaseEmitsNoRecord() async throws {
        let collector = DiagnosticRecordCollector()
        let store = DiagnosticStateStore()
        let engine = try BridgeSyncEngine(
            testingBeeper: DiagnosticBeeper(mode: .emptyAfterRecoverySuccess),
            crm: DiagnosticCRM(),
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true,
            cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_200))

        _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_260))

        let state = await store.snapshot()
        let locator = try XCTUnwrap(state.accounts.values.first?.chats.values.first)
        XCTAssertEqual(locator.newestCursor, "recovery-newest")
        XCTAssertTrue(collector.records().isEmpty)
    }

    func testEmptyAfterHistoryRebaseFailureIsAtomicAndEmitsOneRecord() async throws {
        let collector = DiagnosticRecordCollector()
        let store = DiagnosticStateStore()
        let crm = DiagnosticCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: DiagnosticBeeper(mode: .emptyAfterRecoveryMissing),
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true,
            cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_200))
        let before = await store.snapshot()
        let submittedBefore = await crm.submittedBodies()

        do {
            _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_260))
            XCTFail("history rebase cursor failure was not raised")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorMissing))
        }

        let after = await store.snapshot()
        let submittedAfter = await crm.submittedBodies()
        XCTAssertEqual(after, before)
        XCTAssertEqual(submittedAfter, submittedBefore)
        XCTAssertEqual(
            collector.records(),
            [
                expectedRecord(
                    failure: .missing,
                    site: .checkpoint,
                    itemCount: 1,
                    hasMore: false,
                    firstSortKey: .empty,
                    lastSortKey: .empty
                ),
            ]
        )
    }

    func testUnrelatedBridgeFailureEmitsNoRecord() async throws {
        let collector = DiagnosticRecordCollector()
        let engine = try BridgeSyncEngine(
            testingBeeper: DiagnosticBeeper(mode: .unrelatedFailure),
            crm: DiagnosticCRM(),
            store: DiagnosticStateStore(),
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true,
            cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
        )
        try await engine.activate(consent: ownerConsent())

        do {
            _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_200))
            XCTFail("unrelated bridge failure was not raised")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messagePageCapacity))
        }

        XCTAssertTrue(collector.records().isEmpty)
    }

    func testPassClassificationFollowsEngineScanPhase() async throws {
        let cases: [(DiagnosticBeeperMode, MessageCursorDiagnosticPass, MessageCursorDiagnosticValueState, Int)] = [
            (.incrementalAfterMissing, .incrementalAfter, .presentBounded, 0),
            (.reconciliationMissing, .reconciliationBefore, .missing, 1),
        ]

        for (mode, expectedPass, expectedRequestCursor, expectedItemCount) in cases {
            let collector = DiagnosticRecordCollector()
            let engine = try BridgeSyncEngine(
                testingBeeper: DiagnosticBeeper(mode: mode),
                crm: DiagnosticCRM(),
                store: DiagnosticStateStore(),
                stateKey: stateKey,
                destination: destination,
                unsafeWithoutProcessLockForTests: true,
                cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter { collector.append($0) }
            )
            try await engine.activate(consent: ownerConsent())
            _ = try await engine.synchronize(now: Date(timeIntervalSince1970: 1_786_363_200))
            XCTAssertTrue(collector.records().isEmpty)

            do {
                _ = try await engine.synchronize(
                    now: Date(timeIntervalSince1970: 1_786_363_260)
                )
                XCTFail("phase-specific cursor failure was not raised for \(mode)")
            } catch {
                XCTAssertEqual(
                    error as? BridgeFailure,
                    .sourceCrawl(.messageCursorMissing)
                )
            }

            let record = try XCTUnwrap(collector.records().only)
            XCTAssertEqual(record.failure, .missing)
            XCTAssertEqual(record.pass, expectedPass)
            XCTAssertEqual(record.site, .checkpoint)
            XCTAssertEqual(record.pageIndex, 0)
            XCTAssertEqual(record.itemCount, expectedItemCount)
            XCTAssertTrue(record.hasMore)
            XCTAssertEqual(record.requestCursor, expectedRequestCursor)
            XCTAssertEqual(record.firstSortKey, expectedItemCount == 0 ? .missing : .empty)
            XCTAssertEqual(record.lastSortKey, expectedItemCount == 0 ? .missing : .empty)
        }
    }

    private func expectedRecord(
        failure: MessageCursorDiagnosticFailure,
        site: MessageCursorDiagnosticSite,
        pageIndex: Int = 0,
        itemCount: Int,
        hasMore: Bool = true,
        requestCursor: MessageCursorDiagnosticValueState = .missing,
        oldestCursor: MessageCursorDiagnosticValueState = .missing,
        newestCursor: MessageCursorDiagnosticValueState = .missing,
        firstSortKey: MessageCursorDiagnosticValueState = .missing,
        lastSortKey: MessageCursorDiagnosticValueState = .missing
    ) -> MessageCursorDiagnosticRecord {
        MessageCursorDiagnosticRecord(
            failure: failure,
            pass: .initialHistory,
            site: site,
            pageIndex: pageIndex,
            itemCount: itemCount,
            hasMore: hasMore,
            requestCursor: requestCursor,
            oldestCursor: oldestCursor,
            newestCursor: newestCursor,
            firstSortKey: firstSortKey,
            lastSortKey: lastSortKey
        )
    }

    private func ownerConsent() -> BridgeActivationConsent {
        BridgeActivationConsent(
            loopbackSource: .acceptUnauthenticatedLoopbackSource,
            writerCoordination: .acceptActiveStandbyCoordination
        )
    }

    private func message(
        id: String,
        accountID: String,
        chatID: String,
        sortKey: String,
        senderID: String = "sender",
        timestamp: String = "2026-08-09T10:00:00.000Z",
        type: String? = nil
    ) -> BeeperMessage {
        BeeperMessage(
            id: id,
            chatID: chatID,
            accountID: accountID,
            senderID: senderID,
            timestamp: timestamp,
            sortKey: sortKey,
            type: type
        )
    }
}

private enum DiagnosticBeeperMode: CustomStringConvertible, Equatable, Sendable {
    case success
    case initialHistoryDeferred
    case initialHistoryContinuationDeferred
    case emptyAfterRecoverySuccess
    case emptyAfterRecoveryMissing
    case unrelatedFailure
    case incrementalAfterMissing
    case reconciliationMissing
    case reconciliationDeferred
    case checkpointMissing
    case checkpointCapacity
    case continuationMissing
    case continuationCapacity
    case stalled

    var description: String {
        switch self {
        case .success: "success"
        case .initialHistoryDeferred: "initialHistoryDeferred"
        case .initialHistoryContinuationDeferred: "initialHistoryContinuationDeferred"
        case .emptyAfterRecoverySuccess: "emptyAfterRecoverySuccess"
        case .emptyAfterRecoveryMissing: "emptyAfterRecoveryMissing"
        case .unrelatedFailure: "unrelatedFailure"
        case .incrementalAfterMissing: "incrementalAfterMissing"
        case .reconciliationMissing: "reconciliationMissing"
        case .reconciliationDeferred: "reconciliationDeferred"
        case .checkpointMissing: "checkpointMissing"
        case .checkpointCapacity: "checkpointCapacity"
        case .continuationMissing: "continuationMissing"
        case .continuationCapacity: "continuationCapacity"
        case .stalled: "stalled"
        }
    }
}

private actor DiagnosticBeeper: BeeperAPI {
    private let mode: DiagnosticBeeperMode
    private var accountRuns = 0
    private var messageCalls = 0
    private let account = BeeperAccount(
        accountID: "route-diagnostic",
        bridge: BeeperBridge(id: "bridge-diagnostic", type: "telegram", provider: "cloud"),
        user: BeeperUser(id: "self-diagnostic", isSelf: true),
        status: "connected"
    )
    private let chatValue = BeeperChat(
        id: "chat-diagnostic",
        accountID: "route-diagnostic",
        type: "single",
        participants: BeeperParticipants(
            items: [
                BeeperParticipant(id: "self-diagnostic", isSelf: true),
                BeeperParticipant(id: "peer-diagnostic", isSelf: false),
            ],
            hasMore: false,
            total: 2
        )
    )

    init(mode: DiagnosticBeeperMode) {
        self.mode = mode
    }

    func accounts() async throws -> [BeeperAccount] {
        accountRuns += 1
        return [account]
    }

    func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage {
        BeeperChatPage(
            items: [chatValue],
            hasMore: false,
            oldestCursor: nil,
            newestCursor: nil
        )
    }

    func chat(id: String) async throws -> BeeperChat { chatValue }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        messageCalls += 1
        let overCapacity = String(repeating: "x", count: 4_097)

        switch mode {
        case .success:
            return page(items: [message(id: "success", sortKey: "success")], hasMore: false)
        case .initialHistoryDeferred:
            return page(items: [], hasMore: true)
        case .initialHistoryContinuationDeferred:
            if messageCalls == 1 {
                return page(
                    items: [message(id: "continuation-first", sortKey: "continuation-first")],
                    hasMore: true,
                    oldestCursor: "continuation-cursor",
                    newestCursor: "continuation-newest"
                )
            }
            return page(items: [], hasMore: true)
        case .emptyAfterRecoverySuccess, .emptyAfterRecoveryMissing:
            if accountRuns == 1 {
                return page(
                    items: [message(id: "seed", sortKey: "seed")],
                    hasMore: false,
                    newestCursor: "seed-newest"
                )
            }
            if direction == "after" {
                return page(items: [], hasMore: true)
            }
            if mode == .emptyAfterRecoverySuccess {
                return page(
                    items: [message(id: "recovered", sortKey: "recovered")],
                    hasMore: false,
                    newestCursor: "recovery-newest"
                )
            }
            return page(
                items: [message(id: "missing-rebase-cursor", sortKey: "")],
                hasMore: false
            )
        case .unrelatedFailure:
            throw BridgeFailure.sourceCrawl(.messagePageCapacity)
        case .incrementalAfterMissing:
            if accountRuns == 1 {
                return page(items: [message(id: "seed", sortKey: "seed")], hasMore: false)
            }
            return page(items: [], hasMore: true, oldestCursor: "oldest-only")
        case .reconciliationMissing, .reconciliationDeferred:
            if accountRuns == 1 {
                return page(items: [message(id: "seed", sortKey: "seed")], hasMore: false)
            }
            if direction == "after" {
                return page(items: [], hasMore: false)
            }
            return page(
                items: mode == .reconciliationMissing
                    ? [message(id: "missing-reconciliation-cursor", sortKey: "")]
                    : [],
                hasMore: true
            )
        case .checkpointMissing:
            return page(
                items: [message(id: "missing-checkpoint-cursor", sortKey: "")],
                hasMore: false
            )
        case .checkpointCapacity:
            return page(items: [message(id: "capacity", sortKey: overCapacity)], hasMore: false)
        case .continuationMissing:
            if messageCalls == 1 {
                return page(
                    items: [message(id: "first", sortKey: "first")],
                    hasMore: true,
                    oldestCursor: "oldest-first",
                    newestCursor: "newest-first"
                )
            }
            return page(
                items: [message(id: "missing-continuation", sortKey: "")],
                hasMore: true
            )
        case .continuationCapacity:
            return page(
                items: [message(id: "capacity", sortKey: overCapacity)],
                hasMore: true,
                newestCursor: "newest"
            )
        case .stalled:
            return page(
                items: [message(id: "stalled-\(messageCalls)", sortKey: "repeat")],
                hasMore: true
            )
        }
    }

    private func page(
        items: [BeeperMessage],
        hasMore: Bool,
        oldestCursor: String? = nil,
        newestCursor: String? = nil
    ) -> BeeperMessagePage {
        BeeperMessagePage(
            items: items,
            hasMore: hasMore,
            oldestCursor: oldestCursor,
            newestCursor: newestCursor
        )
    }

    private func message(id: String, sortKey: String) -> BeeperMessage {
        BeeperMessage(
            id: id,
            chatID: chatValue.id,
            accountID: account.accountID,
            senderID: "peer-diagnostic",
            timestamp: "2026-08-09T10:00:00.000Z",
            sortKey: sortKey,
            type: "TEXT",
            isSender: false,
            sendStatus: BeeperSendStatus(status: "SUCCESS")
        )
    }

    func messageCallCount() -> Int { messageCalls }
}

private actor DiagnosticCRM: CRMAPI {
    private var expectedSequence = 1
    private var bodies: [Data] = []

    func preflight(accountID: String) async throws -> CRMPreflightResponse {
        CRMPreflightResponse(
            schemaVersion: 1,
            source: "beeper",
            timezone: "Europe/Berlin",
            expectedSequence: expectedSequence,
            limits: CRMIntakeLimits(
                maxBatchBytes: 512_000,
                maxIdentities: 200,
                maxActivityDays: 500,
                maxDailyCount: 100_000,
                maxCoverageDays: 7_305
            )
        )
    }

    func writerLease(_ request: CRMWriterLeaseRequest) async throws -> CRMWriterLeaseResponse {
        let status: CRMWriterLeaseStatus = request.operation == .release ? .released : .active
        return CRMWriterLeaseResponse(
            status: status,
            epoch: 1,
            leaseExpiresAt: "2026-08-10T12:05:00.000Z",
            serverTime: "2026-08-10T12:00:00.000Z",
            renewAfterSeconds: status == .released ? 0 : 75
        )
    }

    func submit(body: Data, fence: CRMWriterFence?) async throws -> CRMReceipt {
        guard fence?.epoch == 1 else { throw BridgeFailure.writerFenceRequired }
        let batch = try JSONDecoder().decode(CRMChatBatch.self, from: body)
        guard batch.sequence == expectedSequence else { throw BridgeFailure.sequenceConflict }
        bodies.append(body)
        expectedSequence += 1
        return CRMReceipt(
            accepted: true,
            receiptID: "00000000-0000-4000-8000-000000000001",
            operation: "accepted",
            sequence: batch.sequence,
            identityCount: batch.identities.count,
            activityDayCount: batch.activityDays.count
        )
    }

    func submittedBodies() -> [Data] { bodies }
}

private actor DiagnosticStateStore: BridgeStatePersistence {
    private var state = BridgeState()

    func load() async throws -> BridgeState { state }

    func save(_ state: BridgeState) async throws {
        try state.validate()
        self.state = state
    }

    func snapshot() -> BridgeState { state }
}

private final class DiagnosticRecordCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [MessageCursorDiagnosticRecord] = []

    func append(_ record: MessageCursorDiagnosticRecord) {
        lock.withLock { stored.append(record) }
    }

    func records() -> [MessageCursorDiagnosticRecord] {
        lock.withLock { stored }
    }
}

private extension Array {
    var only: Element? { count == 1 ? self[0] : nil }
}
