import Foundation
import XCTest
@testable import UmbrellaBeeperBridge

private let composedCursor = "\u{00e9}"
private let decomposedCursor = "e\u{0301}"
private let legacyNewestSortKey = "cursor+/=?&\nGrüße-🧭\u{0001}"
private let legacyOldestSortKey = "legacy-oldest-sort-key"

@MainActor
final class SyncEngineTests: XCTestCase {
    private let now = BridgeDates.parse("2026-08-10T12:00:00.000Z")!
    private let destination = try! CRMOrigin(URL(string: "https://crm.example.test")!)
    private let stateKey = Data(repeating: 0x37, count: 32)

    func testPristineStatusIsInactiveAndDoesNotCreateStateOrCallEitherEndpoint() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-pristine-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let stateURL = temporary
            .appendingPathComponent(BridgePaths.applicationSupportComponent, isDirectory: true)
            .appendingPathComponent("state-v1.aesgcm")
        let provider = EngineStateKeyProvider(generated: stateKey)
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        let beeper = FixtureBeeper()
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        let status = try await engine.status()

        XCTAssertEqual(
            status,
            BridgeLocalStatus(
                enabled: false,
                accounts: 0,
                pendingBatches: 0,
                indexedMessages: 0,
                activityDays: 0
            )
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        XCTAssertNil(try provider.existingStateKey())
        let sourceCalls = await beeper.accountsCallCount()
        let preflightCalls = await crm.preflightCallCount()
        XCTAssertEqual(sourceCalls, 0)
        XCTAssertEqual(preflightCalls, 0)
    }

    func testOneChatCrawlsQueuesSubmitsAndPersistsEncryptedState() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-engine-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let provider = EngineStateKeyProvider(generated: stateKey)
        let stateURL = temporary
            .appendingPathComponent(BridgePaths.applicationSupportComponent, isDirectory: true)
            .appendingPathComponent("state-v1.aesgcm")
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()
        try await store.save(BridgeState())

        let beeper = FixtureBeeper()
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let report = try await engine.synchronize(now: now)
        XCTAssertEqual(report.acceptedBatches, 1)
        XCTAssertEqual(report.countedMessages, 1)

        let reloadedStore = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        let state = try await reloadedStore.load()
        let account = try XCTUnwrap(state.accounts.values.first)
        XCTAssertEqual(account.nextSequence, 2)
        XCTAssertTrue(account.outbox.isEmpty)
        XCTAssertEqual(account.timezoneID, "Europe/Berlin")
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(account.chats.count, 1)
        XCTAssertEqual(account.days.values.first?.inboundCount, 1)
        XCTAssertTrue(account.days.values.first?.exported == true)

        let decodedState = try JSONEncoder().encode(state)
        XCTAssertNil(decodedState.range(of: Data("CANARY-MESSAGE-CONTENT".utf8)))
        let status = try await engine.status()
        XCTAssertEqual(status.indexedMessages, 1)

        let blob = try Data(contentsOf: stateURL)
        XCTAssertNil(blob.range(of: Data("peer-1".utf8)))
        XCTAssertNil(blob.range(of: Data("CANARY-MESSAGE-CONTENT".utf8)))
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(submitted.count, 1)
        XCTAssertNil(submitted[0].range(of: Data("CANARY-MESSAGE-CONTENT".utf8)))
    }

    func testRawContentCanariesNeverReachStateOutboxCRMOrStatus() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-privacy-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let provider = EngineStateKeyProvider(generated: stateKey)
        let stateURL = temporary
            .appendingPathComponent(BridgePaths.applicationSupportComponent, isDirectory: true)
            .appendingPathComponent("state-v1.aesgcm")
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()
        try await store.save(BridgeState())

        let beeper = try PrivacyCanaryBeeper()
        let canaries = await beeper.canaries()
        for projected in try await beeper.projectedDTOBytes() {
            assertAbsent(canaries, from: projected, surface: "narrow source DTO")
        }
        let crm = FixtureCRM(failures: [.retryable(retryAfterSeconds: 120)])
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("retry fixture unexpectedly accepted the canary batch")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .retryable(retryAfterSeconds: 120))
        }

        let reloadedStore = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        let state = try await reloadedStore.load()
        let pending = try XCTUnwrap(state.accounts.values.first?.outbox.first)
        let capturedBodies = await crm.submittedBodies()
        XCTAssertEqual(capturedBodies.count, 1)
        XCTAssertEqual(pending.body, capturedBodies[0])

        let decryptedStateJSON = try JSONEncoder().encode(state)
        let status = try await engine.status()
        let statusProjection = Data(String(reflecting: status).utf8)
        let encryptedBlob = try Data(contentsOf: stateURL)
        assertAbsent(canaries, from: decryptedStateJSON, surface: "decrypted state JSON")
        assertAbsent(canaries, from: pending.body, surface: "durable pending body")
        assertAbsent(canaries, from: capturedBodies[0], surface: "captured CRM request")
        assertAbsent(canaries, from: statusProjection, surface: "local status")
        assertAbsent(canaries, from: encryptedBlob, surface: "encrypted state blob")
    }

    func testResetRejectsStaleEngineBeforeSourceOrCRMAndReplacementEngineActivates() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-reset-engine-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        let provider = EngineStateKeyProvider(generated: stateKey)
        let stateURL = temporary
            .appendingPathComponent(BridgePaths.applicationSupportComponent, isDirectory: true)
            .appendingPathComponent("state-v1.aesgcm")
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()
        try await store.save(BridgeState())
        let beeper = FixtureBeeper()
        let crm = FixtureCRM()
        let staleEngine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await staleEngine.activate(consent: ownerConsent())

        let resetResult = try await store.resetIfOutboxEmpty()
        XCTAssertEqual(resetResult, .rotatedKeyRequiresEngineRecreation)

        let replacementKey = try XCTUnwrap(provider.existingStateKey())
        XCTAssertNotEqual(replacementKey, stateKey)
        let replacementEngine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: replacementKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await replacementEngine.activate(consent: ownerConsent())

        do {
            _ = try await staleEngine.synchronize(now: now)
            XCTFail("engine retaining the pre-reset index key was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }
        let staleSourceCalls = await beeper.accountsCallCount()
        let stalePreflightCalls = await crm.preflightCallCount()
        XCTAssertEqual(staleSourceCalls, 0)
        XCTAssertEqual(stalePreflightCalls, 0)

        let status = try await replacementEngine.status()
        XCTAssertTrue(status.enabled)
        let replacementSourceCalls = await beeper.accountsCallCount()
        let replacementPreflightCalls = await crm.preflightCallCount()
        XCTAssertEqual(replacementSourceCalls, 0)
        XCTAssertEqual(replacementPreflightCalls, 0)
    }

    func testRetryPreservesExactHeadAndFlushesBeforeAnyNewCapture() async throws {
        let store = MemoryStateStore()
        let beeper = FixtureBeeper()
        let crm = FixtureCRM(failures: [.retryable(retryAfterSeconds: 120)])
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true,
            retryClock: FixedBridgeClock(value: now)
        )
        try await engine.activate(consent: ownerConsent())

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("retryable upload unexpectedly succeeded")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .retryable(retryAfterSeconds: 120))
        }
        let afterFailure = await store.snapshot()
        let pending = try XCTUnwrap(afterFailure.accounts.values.first?.outbox.first)
        XCTAssertEqual(pending.attemptCount, 1)
        let exactHead = pending.body
        let preflightCalls = await crm.preflightCallCount()
        let sourceCalls = await beeper.accountsCallCount()

        do {
            _ = try await engine.synchronize(now: now.addingTimeInterval(1))
            XCTFail("retry window was ignored")
        } catch {
            guard case .retryable = error as? BridgeFailure else {
                return XCTFail("wrong retry error: \(error)")
            }
        }
        let preflightCallsAfterWait = await crm.preflightCallCount()
        let sourceCallsAfterWait = await beeper.accountsCallCount()
        let bodiesAfterWait = await crm.submittedBodies()
        XCTAssertEqual(preflightCallsAfterWait, preflightCalls)
        XCTAssertEqual(sourceCallsAfterWait, sourceCalls)
        XCTAssertEqual(bodiesAfterWait, [exactHead])

        _ = try await engine.synchronize(now: now.addingTimeInterval(121))
        let bodies = await crm.submittedBodies()
        XCTAssertEqual(bodies.count, 2)
        XCTAssertEqual(bodies[0], bodies[1])
        let finished = await store.snapshot()
        XCTAssertTrue(finished.accounts.values.first!.outbox.isEmpty)
    }

    func testRetryDeadlineStartsWhenSubmissionFailsRatherThanWhenSyncStarts() async throws {
        let store = MemoryStateStore()
        let beeper = FixtureBeeper()
        let crm = FixtureCRM(failures: [.retryable(retryAfterSeconds: 120)])
        let failedAt = now.addingTimeInterval(300)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true,
            retryClock: FixedBridgeClock(value: failedAt)
        )
        try await engine.activate(consent: ownerConsent())

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("retryable upload unexpectedly succeeded")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .retryable(retryAfterSeconds: 120))
        }

        let afterFailure = await store.snapshot()
        let pending = try XCTUnwrap(afterFailure.accounts.values.first?.outbox.first)
        XCTAssertEqual(pending.attemptCount, 1)
        XCTAssertEqual(pending.retryNotBefore, failedAt.addingTimeInterval(120))

        do {
            _ = try await engine.synchronize(now: now.addingTimeInterval(121))
            XCTFail("run-start-relative deadline permitted an early retry")
        } catch {
            guard case .retryable = error as? BridgeFailure else {
                return XCTFail("wrong retry error: \(error)")
            }
        }
        let bodiesBeforeDeadline = await crm.submittedBodies()
        XCTAssertEqual(bodiesBeforeDeadline.count, 1)

        _ = try await engine.synchronize(now: failedAt.addingTimeInterval(121))
        let bodiesAfterDeadline = await crm.submittedBodies()
        XCTAssertEqual(bodiesAfterDeadline.count, 2)
        XCTAssertEqual(bodiesAfterDeadline[0], bodiesAfterDeadline[1])
    }

    func testStandbyLeaseDoesNotReadBeeperOrSubmitActivity() async throws {
        let store = MemoryStateStore()
        let beeper = FixtureBeeper()
        let crm = RecoveryCRM(mode: .standby)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        XCTAssertEqual(report.writerStatus, .standby)
        let sourceCalls = await beeper.accountsCallCount()
        let submissions = await crm.submissions()
        XCTAssertEqual(sourceCalls, 0)
        XCTAssertTrue(submissions.isEmpty)
        let state = await store.snapshot()
        XCTAssertNotNil(state.writerGrant)
        XCTAssertNil(state.writerGrant?.ownedEpoch)
    }

    func testDeactivateBestEffortReleasesOwnedWriterLease() async throws {
        let store = MemoryStateStore()
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: FixtureBeeper(),
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        try await engine.deactivate()

        let operations = await crm.writerLeaseOperations()
        let final = await store.snapshot()
        XCTAssertEqual(operations.last, .release)
        XCTAssertFalse(final.syncEnabled)
    }

    func testLegacyPendingDuplicateIsAcknowledgedWithNoInventedFence() async throws {
        let prepared = try await makeLegacyPendingFixture()
        let crm = RecoveryCRM(mode: .legacyDuplicate)
        let engine = try BridgeSyncEngine(
            testingBeeper: prepared.beeper,
            crm: crm,
            store: prepared.store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        let report = try await engine.synchronize(now: now.addingTimeInterval(121))

        XCTAssertEqual(report.writerStatus, .active)
        let submissions = await crm.submissions()
        XCTAssertEqual(submissions.first?.body, prepared.body)
        XCTAssertNil(submissions.first?.fence)
        let final = await prepared.store.snapshot()
        XCTAssertTrue(final.accounts.values.first?.outbox.isEmpty == true)
        XCTAssertTrue(final.accounts.values.first?.supersededOutbox.isEmpty == true)
        XCTAssertEqual(final.accounts.values.first?.nextSequence, 2)
    }

    func testLegacyPendingFenceFailureQuarantinesExactBytesThenReconcilesSameSequence() async throws {
        let prepared = try await makeLegacyPendingFixture()
        let crm = RecoveryCRM(mode: .legacyFenceRequired)
        let engine = try BridgeSyncEngine(
            testingBeeper: prepared.beeper,
            crm: crm,
            store: prepared.store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        let report = try await engine.synchronize(now: now.addingTimeInterval(121))

        XCTAssertEqual(report.writerStatus, .active)
        let submissions = await crm.submissions()
        XCTAssertGreaterThanOrEqual(submissions.count, 2)
        XCTAssertEqual(submissions[0].body, prepared.body)
        XCTAssertNil(submissions[0].fence)
        XCTAssertEqual(submissions[1].fence?.epoch, 2)
        let replacement = try JSONDecoder().decode(CRMChatBatch.self, from: submissions[1].body)
        XCTAssertEqual(replacement.sequence, 1)
        let final = await prepared.store.snapshot()
        XCTAssertTrue(final.accounts.values.first?.outbox.isEmpty == true)
        XCTAssertTrue(final.accounts.values.first?.supersededOutbox.isEmpty == true)
        XCTAssertFalse(final.writerGrant?.reconciliationRequired == true)
    }

    func testFenceFailureRetainsImmutableSupersededBytesWhenReconciliationCannotFinish() async throws {
        let prepared = try await makeLegacyPendingFixture()
        let crm = RecoveryCRM(mode: .legacyFenceThenPreflightFailure)
        let engine = try BridgeSyncEngine(
            testingBeeper: prepared.beeper,
            crm: crm,
            store: prepared.store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        do {
            _ = try await engine.synchronize(now: now.addingTimeInterval(121))
            XCTFail("failed reconciliation unexpectedly completed")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .retryable(retryAfterSeconds: 60))
        }

        let state = await prepared.store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let superseded = try XCTUnwrap(account.supersededOutbox.first)
        XCTAssertEqual(superseded.pending.body, prepared.body)
        XCTAssertNil(superseded.pending.writerEpoch)
        XCTAssertNil(superseded.pending.writerGrantID)
        XCTAssertEqual(
            superseded.remainingDayKeys,
            Set(superseded.pending.affectedDayRevisions.keys)
        )
        XCTAssertTrue(account.outbox.isEmpty)
        XCTAssertTrue(account.sequenceRebaseRequired)
        XCTAssertTrue(account.days.values.allSatisfy({ $0.dirty && $0.exported }))
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
    }

    func testAllLegacyAccountHeadsAreQuarantinedBeforeReconciliationCrawls() async throws {
        let grantID = UUID().uuidString.lowercased()
        let firstLane = "lane-a"
        let secondLane = "lane-b"
        let first = try legacyPendingAccount(lane: firstLane, peerID: "peer-a")
        let second = try legacyPendingAccount(lane: secondLane, peerID: "peer-b")
        let initial = try enabledState(
            writerGrant: DurableWriterGrant(grantID: grantID, ownedEpoch: 2),
            accounts: [firstLane: first.account, secondLane: second.account]
        )
        let store = MemoryStateStore(initial: initial)
        let crm = MultiLaneRecoveryCRM(outcomes: [
            firstLane: .writerFenceRequired,
            secondLane: .writerFenceRequired,
        ])
        let beeper = FailingAccountsBeeper()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("reconciliation unexpectedly crawled")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .retryable(retryAfterSeconds: 60))
        }

        let state = await store.snapshot()
        XCTAssertTrue(state.accounts[firstLane]?.outbox.isEmpty == true)
        XCTAssertTrue(state.accounts[secondLane]?.outbox.isEmpty == true)
        XCTAssertEqual(state.accounts[firstLane]?.supersededOutbox.first?.pending.body, first.body)
        XCTAssertEqual(state.accounts[secondLane]?.supersededOutbox.first?.pending.body, second.body)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
        let submittedLanes = await crm.submittedLanes()
        let accountsCalls = await beeper.accountsCallCount()
        XCTAssertEqual(submittedLanes, [firstLane, secondLane])
        XCTAssertEqual(accountsCalls, 1)
    }

    func testRetryableSecondLegacyHeadStopsBeforeCrawlWithoutLosingFirstQuarantine() async throws {
        let grantID = UUID().uuidString.lowercased()
        let firstLane = "lane-a"
        let secondLane = "lane-b"
        let first = try legacyPendingAccount(lane: firstLane, peerID: "peer-a")
        let second = try legacyPendingAccount(lane: secondLane, peerID: "peer-b")
        let initial = try enabledState(
            writerGrant: DurableWriterGrant(grantID: grantID, ownedEpoch: 2),
            accounts: [firstLane: first.account, secondLane: second.account]
        )
        let store = MemoryStateStore(initial: initial)
        let crm = MultiLaneRecoveryCRM(outcomes: [
            firstLane: .writerFenceRequired,
            secondLane: .retryable(retryAfterSeconds: 60),
        ])
        let beeper = FailingAccountsBeeper()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true,
            retryClock: FixedBridgeClock(value: now)
        )

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("retryable old head was skipped")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .retryable(retryAfterSeconds: 60))
        }

        let state = await store.snapshot()
        XCTAssertEqual(state.accounts[firstLane]?.supersededOutbox.first?.pending.body, first.body)
        XCTAssertTrue(state.accounts[firstLane]?.outbox.isEmpty == true)
        XCTAssertEqual(state.accounts[secondLane]?.outbox.first?.body, second.body)
        XCTAssertEqual(state.accounts[secondLane]?.outbox.first?.attemptCount, 1)
        let accountsCalls = await beeper.accountsCallCount()
        XCTAssertEqual(accountsCalls, 0)
    }

    func testHeartbeatEpochChangeCannotBeErasedByDelayedAcceptedReceipt() async throws {
        let store = MemoryStateStore()
        let fixture = FixtureBeeper()
        let beeper = CountingBeeper(base: fixture)
        let crm = EpochRaceCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)
        await fixture.markMessageDeleted()
        let searchCountBeforeRace = await beeper.searchCallCount()
        await crm.blockNextAcceptedReceipt()

        let synchronization = Task {
            try await engine.synchronize(now: now.addingTimeInterval(60))
        }
        await crm.waitForBlockedReceipt()
        await crm.supersedeNextRenew()
        let heartbeat = try await engine.maintainWriterLease(now: now.addingTimeInterval(61))
        XCTAssertEqual(heartbeat.epoch, 2)
        XCTAssertTrue(heartbeat.ownershipChanged)
        let duringRace = await store.snapshot()
        XCTAssertEqual(duringRace.writerGrant?.ownedEpoch, 2)
        XCTAssertTrue(duringRace.writerGrant?.reconciliationRequired == true)

        await crm.releaseBlockedReceipt()
        _ = try await synchronization.value

        let final = await store.snapshot()
        XCTAssertEqual(final.writerGrant?.ownedEpoch, 2)
        XCTAssertFalse(final.writerGrant?.reconciliationRequired == true)
        let searchCountAfterRace = await beeper.searchCallCount()
        XCTAssertGreaterThanOrEqual(searchCountAfterRace - searchCountBeforeRace, 2)
    }

    func testCancelledTakeoverPersistsAndBestEffortReleasesReturnedEpoch() async throws {
        let store = MemoryStateStore()
        let crm = CancellationLeaseCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: FailingAccountsBeeper(),
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let initial = try await engine.maintainWriterLease(now: now)
        XCTAssertEqual(initial.epoch, 1)
        await crm.blockTakeoverAcquire()

        let heartbeat = Task {
            try await engine.maintainWriterLease(now: now.addingTimeInterval(60))
        }
        await crm.waitForBlockedAcquire()
        heartbeat.cancel()
        await crm.releaseBlockedAcquire()
        do {
            _ = try await heartbeat.value
            XCTFail("cancelled heartbeat returned active")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }

        let final = await store.snapshot()
        XCTAssertEqual(final.writerGrant?.ownedEpoch, 2)
        XCTAssertTrue(final.writerGrant?.reconciliationRequired == true)
        let releasedEpochs = await crm.releasedEpochs()
        XCTAssertTrue(releasedEpochs.contains(2))
    }

    func testActiveLeaseResponseIsReleasedWhenDurableEpochSaveFails() async throws {
        let store = MemoryStateStore()
        let crm = CancellationLeaseCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: FailingAccountsBeeper(),
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.maintainWriterLease(now: now)
        await store.failNextSave(with: .stateCrypto)

        do {
            _ = try await engine.maintainWriterLease(now: now.addingTimeInterval(60))
            XCTFail("active response survived a failed durable save")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .stateCrypto)
        }

        let releasedEpochs = await crm.releasedEpochs()
        XCTAssertTrue(releasedEpochs.contains(1))
    }

    func testActiveLeaseResponseIsReleasedWhenPostResponseStateLoadFails() async throws {
        let store = NumberedFailingLoadStore(failOnLoad: 3)
        let crm = CancellationLeaseCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: FailingAccountsBeeper(),
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        do {
            _ = try await engine.maintainWriterLease(now: now)
            XCTFail("active response survived a failed post-response state load")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .stateCrypto)
        }

        let releasedEpochs = await crm.releasedEpochs()
        XCTAssertTrue(releasedEpochs.contains(1))
    }

    func testTimezoneDriftFailsBeforeCrawlAndPreservesPersistedRows() async throws {
        let store = MemoryStateStore()
        let beeper = FixtureBeeper()
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)
        let before = await store.snapshot()
        let messageCalls = await beeper.messageCallCount()
        await crm.setTimezone("Etc/UTC")

        do {
            _ = try await engine.synchronize(now: now.addingTimeInterval(3600))
            XCTFail("timezone drift was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidTimezone)
        }
        let finalMessageCalls = await beeper.messageCallCount()
        let after = await store.snapshot()
        XCTAssertEqual(finalMessageCalls, messageCalls)
        assertStateUnchangedExceptWriterLease(after, before)
    }

    func testOverlapReconciliationUploadsExplicitDeletion() async throws {
        let store = MemoryStateStore()
        let beeper = FixtureBeeper()
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)
        let initial = await store.snapshot()
        XCTAssertEqual(initial.accounts.values.first?.days.count, 1)

        await beeper.markMessageDeleted()
        _ = try await engine.synchronize(now: now.addingTimeInterval(3_600))
        let final = await store.snapshot()
        XCTAssertEqual(final.accounts.values.first?.messageIndex.count, 0)
        XCTAssertEqual(final.accounts.values.first?.days.count, 0)
        let bodies = await crm.submittedBodies()
        XCTAssertEqual(bodies.count, 2)
        let correction = try JSONDecoder().decode(CRMChatBatch.self, from: bodies[1])
        XCTAssertEqual(correction.activityDays.first?.deleted, true)
    }

    func testResetRecoveryDiscoversMetadataAndAdoptsServerSequenceBeforeCrawl() async throws {
        let configuration = BridgeDurableConfiguration(
            canonicalCRMOrigin: destination.url.absoluteString,
            acceptedSecurityModelIdentifier: BridgeSecurityModel.identifier,
            acceptedHostBuildIdentifier: BridgeSecurityModel.hostBuildIdentifier,
            loopbackSourceAccepted: true,
            writerCoordinationAccepted: true
        )
        let store = MemoryStateStore(initial: BridgeState(
            syncEnabled: true,
            configuration: configuration,
            sequenceRecoveryRequired: true,
            destinationBinding: try BridgeIdentity.stateBinding(for: destination.url),
            indexKeyBinding: BridgeIdentity.stateKeyBinding(from: stateKey)
        ))
        let beeper = FixtureBeeper()
        let crm = FixtureCRM(expectedSequence: 7)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        try await engine.prepareForSynchronization()
        let recovered = await store.snapshot()
        let account = try XCTUnwrap(recovered.accounts.values.first)
        XCTAssertEqual(account.nextSequence, 7)
        XCTAssertTrue(account.preflightEstablished)
        XCTAssertTrue(recovered.sequenceRecoveryRequired)
        let messageCalls = await beeper.messageCallCount()
        XCTAssertEqual(messageCalls, 0)

        let report = try await engine.synchronize(now: now)
        XCTAssertEqual(report.acceptedBatches, 1)
    }

    func testDestinationMismatchBlocksRecoveryBeforeCRMDisclosure() async throws {
        let other = try CRMOrigin(URL(string: "https://other.example.test")!)
        let originalBinding = try BridgeIdentity.stateBinding(for: destination.url)
        let store = MemoryStateStore(initial: BridgeState(
            syncEnabled: false,
            configuration: BridgeDurableConfiguration(
                canonicalCRMOrigin: destination.url.absoluteString
            ),
            destinationBinding: originalBinding
        ))
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: FixtureBeeper(), crm: crm, store: store,
            stateKey: stateKey, destination: other,
            unsafeWithoutProcessLockForTests: true
        )

        do {
            _ = try await engine.status()
            XCTFail("wrong destination was reported ready")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidConfiguration)
        }

        do {
            try await engine.recoverEmptyAccountSequence(accountLaneID: "beeper-account-v1-deadbeef")
            XCTFail("wrong destination was allowed to preflight")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidConfiguration)
        }
        let calls = await crm.preflightCallCount()
        XCTAssertEqual(calls, 0)
    }

    func testWrongStateKeyFailsBeforeAnySourceOrCRMCall() async throws {
        let store = MemoryStateStore()
        let beeper = FixtureBeeper()
        let crm = FixtureCRM()
        let first = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await first.activate(consent: ownerConsent())
        _ = try await first.synchronize(now: now)
        let sourceCalls = await beeper.accountsCallCount()
        let preflightCalls = await crm.preflightCallCount()

        let wrong = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: Data(repeating: 0x99, count: 32), destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        do {
            _ = try await wrong.synchronize(now: now.addingTimeInterval(60))
            XCTFail("wrong state key was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }
        let sourceCallsAfter = await beeper.accountsCallCount()
        let preflightCallsAfter = await crm.preflightCallCount()
        XCTAssertEqual(sourceCallsAfter, sourceCalls)
        XCTAssertEqual(preflightCallsAfter, preflightCalls)
    }

    func testExactUTF8RepeatedChatCursorFailsClosedWithoutPersistingPartialCrawl() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .repeatedChatCursor)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxChatPages: 5),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("repeated chat cursor was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.chatCursorStalled))
        }

        let after = await store.snapshot()
        let searchCalls = await beeper.searchCallCount()
        let messageCalls = await beeper.messageCallIDs()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(searchCalls, 3)
        XCTAssertTrue(messageCalls.isEmpty)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testCanonicallyEquivalentChatCursorsAreDistinctUTF8CycleKeys() async throws {
        XCTAssertEqual(composedCursor, decomposedCursor)
        XCTAssertNotEqual(Data(composedCursor.utf8), Data(decomposedCursor.utf8))
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .canonicallyEquivalentChatCursors)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxChatPages: 5),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let requestCursors = await beeper.searchRequestCursors()
        XCTAssertEqual(requestCursors.count, 3)
        XCTAssertNil(requestCursors[0])
        XCTAssertEqual(Data(try XCTUnwrap(requestCursors[1]).utf8), Data(composedCursor.utf8))
        XCTAssertEqual(Data(try XCTUnwrap(requestCursors[2]).utf8), Data(decomposedCursor.utf8))
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(report.acceptedBatches, 1)
    }

    func testChatPageLimitFailsClosedWithoutPersistingPartialCrawl() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .exhaustedChatPageLimit)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxChatPages: 2),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("chat page ceiling was accepted while the source still had more pages")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.chatPageCapacity))
        }

        let after = await store.snapshot()
        let searchCalls = await beeper.searchCallCount()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(searchCalls, 2)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testExactUTF8RepeatedMessageCursorFailsClosedWithoutPersistingPartialAggregation() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .repeatedMessageCursor)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxMessagePagesPerChat: 5),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("repeated message cursor was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorStalled))
        }

        let after = await store.snapshot()
        let messageCalls = await beeper.messageCallIDs()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(messageCalls, ["chat-valid", "chat-valid", "chat-valid"])
        XCTAssertTrue(submitted.isEmpty)
    }

    func testCanonicallyEquivalentMessageCursorsAreDistinctUTF8CycleKeys() async throws {
        XCTAssertEqual(composedCursor, decomposedCursor)
        XCTAssertNotEqual(Data(composedCursor.utf8), Data(decomposedCursor.utf8))
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .canonicallyEquivalentMessageCursors)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxMessagePagesPerChat: 5),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let requestCursors = await beeper.messageRequestCursors()
        XCTAssertEqual(requestCursors.count, 3)
        XCTAssertNil(requestCursors[0])
        XCTAssertEqual(Data(try XCTUnwrap(requestCursors[1]).utf8), Data(composedCursor.utf8))
        XCTAssertEqual(Data(try XCTUnwrap(requestCursors[2]).utf8), Data(decomposedCursor.utf8))
        XCTAssertEqual(report.countedMessages, 3)
        XCTAssertEqual(report.acceptedBatches, 1)
    }

    func testMessagePageLimitFailsClosedWithoutPersistingPartialAggregation() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .exhaustedMessagePageLimit)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxMessagePagesPerChat: 2),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("message page ceiling was accepted while the source still had more pages")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messagePageCapacity))
        }

        let after = await store.snapshot()
        let messageCalls = await beeper.messageCallIDs()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(messageCalls, ["chat-valid", "chat-valid"])
        XCTAssertTrue(submitted.isEmpty)
    }

    func testNilAndEmptyChatContinuationUseMissingFailureCode() async throws {
        for mode in [CrawlBoundaryMode.nilChatCursor, .emptyChatCursor] {
            let store = MemoryStateStore()
            let beeper = CrawlBoundaryBeeper(mode: mode)
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: FixtureCRM(), store: store,
                stateKey: stateKey, destination: destination,
                unsafeWithoutProcessLockForTests: true
            )
            try await engine.activate(consent: ownerConsent())
            let before = await store.snapshot()

            do {
                _ = try await engine.synchronize(now: now)
                XCTFail("missing chat continuation cursor was accepted")
            } catch {
                XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.chatCursorMissing))
            }

            let after = await store.snapshot()
            assertStateUnchangedExceptWriterLease(after, before)
        }
    }

    func testNilAndEmptyMessageContinuationUseMissingFailureCode() async throws {
        for mode in [CrawlBoundaryMode.nilMessageCursor, .emptyMessageCursor] {
            let store = MemoryStateStore()
            let beeper = CrawlBoundaryBeeper(mode: mode)
            let crm = FixtureCRM()
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: crm, store: store,
                stateKey: stateKey, destination: destination,
                unsafeWithoutProcessLockForTests: true
            )
            try await engine.activate(consent: ownerConsent())
            let before = await store.snapshot()

            do {
                _ = try await engine.synchronize(now: now)
                XCTFail("missing message continuation cursor was accepted")
            } catch {
                XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorMissing))
            }

            let after = await store.snapshot()
            let submitted = await crm.submittedBodies()
            assertStateUnchangedExceptWriterLease(after, before)
            XCTAssertTrue(submitted.isEmpty)
        }
    }

    func testOverCapacityChatCursorHasPrivacySafeFailureCode() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .overCapacityChatCursor)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("over-capacity chat cursor was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.chatCursorCapacity))
        }

        let after = await store.snapshot()
        assertStateUnchangedExceptWriterLease(after, before)
    }

    func testOverCapacityMessageCursorHasPrivacySafeFailureCode() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .overCapacityMessageCursor)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("over-capacity message cursor was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorCapacity))
        }

        let after = await store.snapshot()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testTerminalPageUsesSortKeyWhenNewestCheckpointIsAbsent() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .terminalMessageCheckpointMissing)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let state = await store.snapshot()
        let locator = try XCTUnwrap(state.accounts.values.first?.chats.values.first)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(locator.newestCursor, "message-sort-valid")
    }

    func testOverCapacityExplicitNewestCheckpointDoesNotFallBackToSortKey() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .terminalMessageCheckpointOverCapacity)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("over-capacity explicit checkpoint was bypassed by the sort-key fallback")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorCapacity))
        }

        let after = await store.snapshot()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testLegacySortKeyUsesFirstInitialItemForCheckpointAndLastForBeforeContinuation() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .initial)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let locator = try XCTUnwrap(account.chats.values.first)
        XCTAssertEqual(requests.count, 2)
        XCTAssertNil(requests[0].cursor)
        XCTAssertNil(requests[0].direction)
        XCTAssertEqual(
            Data(try XCTUnwrap(requests[1].cursor).utf8),
            Data(legacyOldestSortKey.utf8)
        )
        XCTAssertEqual(requests[1].direction, "before")
        XCTAssertEqual(
            Data(try XCTUnwrap(locator.newestCursor).utf8),
            Data(legacyNewestSortKey.utf8)
        )
        XCTAssertEqual(report.countedMessages, 3)
        XCTAssertEqual(account.messageIndex.count, 3)
    }

    func testLegacySortKeyUsesLastItemForAfterCheckpointAndContinuation() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .incremental)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        _ = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let locator = try XCTUnwrap(state.accounts.values.first?.chats.values.first)
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests[1], MessageRequest(cursor: "seed-newest", direction: "after"))
        XCTAssertEqual(requests[2], MessageRequest(cursor: "after-page-new", direction: "after"))
        XCTAssertEqual(requests[3], MessageRequest(cursor: nil, direction: nil))
        XCTAssertEqual(locator.newestCursor, "after-page-newest")
    }

    func testTransientEmptyAfterCheckpointRetriesSameRequestThenContinues() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .transientEmptyAfter)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: FixtureCRM(),
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        let report = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let locator = try XCTUnwrap(account.chats.values.first)
        XCTAssertEqual(
            requests,
            [
                MessageRequest(cursor: nil, direction: nil),
                MessageRequest(cursor: "seed-newest", direction: "after"),
                MessageRequest(cursor: "seed-newest", direction: "after"),
                MessageRequest(cursor: nil, direction: nil),
            ]
        )
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(account.messageIndex.count, 2)
        XCTAssertEqual(locator.newestCursor, "retry-newest")
    }

    func testPersistentEmptyAfterCheckpointRebasesThroughFullHistory() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyAfterHistoryRebase)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: FixtureCRM(),
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        let report = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let locator = try XCTUnwrap(account.chats.values.first)
        XCTAssertEqual(
            requests,
            [
                MessageRequest(cursor: nil, direction: nil),
                MessageRequest(cursor: "seed-newest", direction: "after"),
                MessageRequest(cursor: "seed-newest", direction: "after"),
                MessageRequest(cursor: nil, direction: nil),
                MessageRequest(cursor: "rebase-oldest", direction: "before"),
            ]
        )
        XCTAssertEqual(report.countedMessages, 2)
        XCTAssertEqual(account.messageIndex.count, 3)
        XCTAssertEqual(locator.newestCursor, "rebase-newest")
    }

    func testTransientEmptyAfterContinuationRetriesExactRequestAndKeepsEarlierMessages() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .transientEmptyAfterContinuation)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        let report = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        XCTAssertEqual(requests.suffix(4), [
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: "after-first", direction: "after"),
            MessageRequest(cursor: "after-first", direction: "after"),
            MessageRequest(cursor: nil, direction: nil),
        ])
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        XCTAssertEqual(report.countedMessages, 2)
        XCTAssertEqual(account.messageIndex.count, 3)
        XCTAssertEqual(account.days.values.reduce(0) { $0 + $1.inboundCount }, 3)
        XCTAssertEqual(account.chats.values.first?.newestCursor, "retry-newest")
    }

    func testPersistentEmptyAfterContinuationKeepsCheckpointAndUsesRollingReconciliation() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyAfterContinuation)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        let report = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        XCTAssertEqual(requests.suffix(4), [
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: "after-first", direction: "after"),
            MessageRequest(cursor: "after-first", direction: "after"),
            MessageRequest(cursor: nil, direction: nil),
        ])
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(account.messageIndex.count, 2)
        XCTAssertEqual(account.days.values.reduce(0) { $0 + $1.inboundCount }, 2)
        XCTAssertEqual(account.chats.values.first?.newestCursor, "after-first")
    }

    func testEmptyAfterContinuationRecoveryRespectsSharedPageAndMessageBudgets() async throws {
        for policy in [
            try BridgeSyncPolicy(maxMessagePagesPerChat: 3),
            try BridgeSyncPolicy(maxMessagesPerChat: 1),
        ] {
            let store = MemoryStateStore()
            let crm = FixtureCRM()
            let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyAfterContinuation)
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: crm, store: store,
                stateKey: stateKey, destination: destination, policy: policy,
                unsafeWithoutProcessLockForTests: true
            )
            try await engine.activate(consent: ownerConsent())
            _ = try await engine.synchronize(now: now)
            let before = await store.snapshot()
            let submittedBefore = await crm.submittedBodies()

            do {
                _ = try await engine.synchronize(now: now.addingTimeInterval(60))
                XCTFail("continuation recovery exceeded its shared crawl budget")
            } catch {
                let expected: BridgeFailure = policy.maxMessagePagesPerChat == 3
                    ? .sourceCrawl(.messagePageCapacity)
                    : .sourceCrawl(.messageCountCapacity)
                XCTAssertEqual(error as? BridgeFailure, expected)
            }

            let after = await store.snapshot()
            assertStateUnchangedExceptWriterLease(after, before)
            let submittedAfter = await crm.submittedBodies()
            XCTAssertEqual(submittedAfter, submittedBefore)
            let requests = await beeper.messageRequests()
            XCTAssertEqual(requests.count, 4)
            XCTAssertEqual(requests.suffix(3), [
                MessageRequest(cursor: "seed-newest", direction: "after"),
                MessageRequest(cursor: "after-first", direction: "after"),
                MessageRequest(cursor: "after-first", direction: "after"),
            ])
        }
    }

    func testEmptyHistoryRebaseKeepsStoredCursor() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyAfterEmptyRebase)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: FixtureCRM(),
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        let report = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let locator = try XCTUnwrap(account.chats.values.first)
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.suffix(3), [
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: nil, direction: nil),
        ])
        XCTAssertEqual(report.countedMessages, 0)
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(locator.newestCursor, "seed-newest")
    }

    func testTransientEmptyReconciliationPageRetriesExactRequest() async throws {
        for anomalyPage in [0, 2] {
            let store = MemoryStateStore()
            let beeper = ReconciliationBeeper(anomalyPage: anomalyPage, persistent: false)
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: FixtureCRM(), store: store,
                stateKey: stateKey, destination: destination,
                unsafeWithoutProcessLockForTests: true
            )
            try await engine.activate(consent: ownerConsent())
            _ = try await engine.synchronize(now: now)

            let report = try await engine.synchronize(now: now.addingTimeInterval(60))

            var expected = [
                MessageRequest(cursor: nil, direction: nil),
                MessageRequest(cursor: "seed-newest", direction: "after"),
                MessageRequest(cursor: nil, direction: nil),
                MessageRequest(cursor: "reconcile-1", direction: "before"),
                MessageRequest(cursor: "reconcile-2", direction: "before"),
            ]
            expected.insert(expected[anomalyPage + 2], at: anomalyPage + 3)
            let requests = await beeper.messageRequests()
            XCTAssertEqual(requests, expected)
            let state = await store.snapshot()
            let account = try XCTUnwrap(state.accounts.values.first)
            XCTAssertEqual(report.deferredChats, 0)
            XCTAssertEqual(report.countedMessages, 3)
            XCTAssertEqual(account.messageIndex.count, 4)
            XCTAssertEqual(account.days.values.reduce(0) { $0 + $1.inboundCount }, 4)
            XCTAssertEqual(account.chats.values.first?.newestCursor, "reconcile-newest")
        }
    }

    func testPersistentEmptyReconciliationPreservesStateThenRecoversWithoutDuplicates() async throws {
        for anomalyPage in [0, 2] {
            let store = MemoryStateStore()
            let crm = FixtureCRM()
            let beeper = ReconciliationBeeper(anomalyPage: anomalyPage, persistent: true)
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: crm, store: store,
                stateKey: stateKey, destination: destination,
                unsafeWithoutProcessLockForTests: true
            )
            try await engine.activate(consent: ownerConsent())
            _ = try await engine.synchronize(now: now)
            let before = await store.snapshot()
            let submittedBefore = await crm.submittedBodies()

            let deferred = try await engine.synchronize(now: now.addingTimeInterval(60))

            let deferredState = await store.snapshot()
            assertStateUnchangedExceptWriterLease(deferredState, before)
            let submittedAfterDeferral = await crm.submittedBodies()
            XCTAssertEqual(submittedAfterDeferral, submittedBefore)
            XCTAssertEqual(deferred.deferredChats, 1)
            XCTAssertEqual(deferred.countedMessages, 0)
            XCTAssertEqual(deferred.acceptedBatches, 0)
            let deferredRequests = await beeper.messageRequests()
            let anomalyRequest = MessageRequest(
                cursor: anomalyPage == 0 ? nil : "reconcile-2",
                direction: anomalyPage == 0 ? nil : "before"
            )
            XCTAssertEqual(deferredRequests.suffix(2), [anomalyRequest, anomalyRequest])

            let recovered = try await engine.synchronize(now: now.addingTimeInterval(120))
            let repeated = try await engine.synchronize(now: now.addingTimeInterval(180))

            let recoveredState = await store.snapshot()
            let account = try XCTUnwrap(recoveredState.accounts.values.first)
            XCTAssertEqual(recovered.deferredChats, 0)
            XCTAssertEqual(recovered.countedMessages, 3)
            XCTAssertEqual(repeated.countedMessages, 0)
            XCTAssertEqual(repeated.acceptedBatches, 0)
            XCTAssertEqual(account.messageIndex.count, 4)
            XCTAssertEqual(account.days.values.reduce(0) { $0 + $1.inboundCount }, 4)
            XCTAssertEqual(account.chats.values.first?.newestCursor, "reconcile-newest")
        }
    }

    func testDeferredReconciliationPublishesOnlyUnrelatedPeersAndRetainsWriterReconciliation() async throws {
        for deferredPeerID in ["peer-deferred", "peer-1"] {
            let store = MemoryStateStore()
            let crm = FixtureCRM()
            let beeper = ReconciliationBeeper(
                anomalyPage: 2, persistent: true,
                includeHealthyChat: true, deferredPeerID: deferredPeerID
            )
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: crm, store: store,
                stateKey: stateKey, destination: destination,
                unsafeWithoutProcessLockForTests: true
            )
            try await engine.activate(consent: ownerConsent())
            _ = try await engine.synchronize(now: now)
            var before = await store.snapshot()
            let lane = try XCTUnwrap(before.accounts.keys.first)
            let oldLocator = try XCTUnwrap(before.accounts[lane]?.chats.values.first {
                $0.chatID == "chat-z-reconciliation"
            })
            for dayKey in before.accounts[lane]!.days.keys {
                before.accounts[lane]?.days[dayKey]?.dirty = true
            }
            before.writerGrant?.reconciliationRequired = true
            try await store.save(before)
            let submittedBefore = await crm.submittedBodies()
            let reconcilingEngine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: crm, store: store,
                stateKey: stateKey, destination: destination,
                unsafeWithoutProcessLockForTests: true
            )

            let report = try await reconcilingEngine.synchronize(now: now.addingTimeInterval(60))

            let after = await store.snapshot()
            let account = try XCTUnwrap(after.accounts[lane])
            XCTAssertEqual(account.chats.values.first { $0.chatID == oldLocator.chatID }, oldLocator)
            XCTAssertEqual(account.messageIndex.count, 3)
            XCTAssertEqual(report.deferredChats, 1)
            XCTAssertEqual(report.countedMessages, 1)
            XCTAssertTrue(after.writerGrant?.reconciliationRequired == true)
            XCTAssertTrue(account.days.values.contains { $0.peerID == deferredPeerID && $0.dirty })
            let submitted = await crm.submittedBodies()
            let newBodies = submitted.dropFirst(submittedBefore.count)
            XCTAssertEqual(newBodies.count, deferredPeerID == "peer-1" ? 0 : 1)
            for body in newBodies {
                let batch = try JSONDecoder().decode(CRMChatBatch.self, from: body)
                XCTAssertTrue(batch.activityDays.allSatisfy { $0.peerID == "peer-1" })
            }
        }
    }

    func testEmptyReconciliationRetryRespectsSharedPageBudget() async throws {
        for anomalyPage in [0, 2] {
            let store = MemoryStateStore()
            let crm = FixtureCRM()
            let beeper = ReconciliationBeeper(anomalyPage: anomalyPage, persistent: false)
            let maximumPages = anomalyPage + 2
            let engine = try BridgeSyncEngine(
                testingBeeper: beeper, crm: crm, store: store,
                stateKey: stateKey, destination: destination,
                policy: try BridgeSyncPolicy(maxMessagePagesPerChat: maximumPages),
                unsafeWithoutProcessLockForTests: true
            )
            try await engine.activate(consent: ownerConsent())
            _ = try await engine.synchronize(now: now)
            let before = await store.snapshot()
            let submittedBefore = await crm.submittedBodies()

            do {
                _ = try await engine.synchronize(now: now.addingTimeInterval(60))
                XCTFail("reconciliation retry exceeded its shared page budget")
            } catch {
                XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messagePageCapacity))
            }

            let after = await store.snapshot()
            assertStateUnchangedExceptWriterLease(after, before)
            let submittedAfter = await crm.submittedBodies()
            XCTAssertEqual(submittedAfter, submittedBefore)
            let requests = await beeper.messageRequests()
            XCTAssertEqual(requests.count, maximumPages + 1)
        }
    }

    func testEmptyAfterRetryAndHistoryRebaseSharePageBudgetAtomically() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyAfterHistoryRebase)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            policy: try BridgeSyncPolicy(maxMessagePagesPerChat: 3),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)
        let before = await store.snapshot()
        let submittedBefore = await crm.submittedBodies()

        do {
            _ = try await engine.synchronize(now: now.addingTimeInterval(60))
            XCTFail("empty-after retry and history rebase exceeded their shared page budget")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messagePageCapacity))
        }

        let after = await store.snapshot()
        let submittedAfter = await crm.submittedBodies()
        let requests = await beeper.messageRequests()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(submittedAfter, submittedBefore)
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.suffix(3), [
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: nil, direction: nil),
        ])
    }

    func testEmptyAfterHistoryRebaseSharesMessageBudgetAtomically() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyAfterMessageCapacity)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            policy: try BridgeSyncPolicy(maxMessagesPerChat: 1),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)
        let before = await store.snapshot()
        let submittedBefore = await crm.submittedBodies()

        do {
            _ = try await engine.synchronize(now: now.addingTimeInterval(60))
            XCTFail("history rebase exceeded the shared message budget")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCountCapacity))
        }

        let after = await store.snapshot()
        let submittedAfter = await crm.submittedBodies()
        let requests = await beeper.messageRequests()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(submittedAfter, submittedBefore)
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.suffix(3), [
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: nil, direction: nil),
        ])
    }

    func testExplicitMessageCursorsTakePrecedenceOverLegacySortKeys() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .explicitPrecedence)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        _ = try await engine.synchronize(now: now)

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let locator = try XCTUnwrap(state.accounts.values.first?.chats.values.first)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[1], MessageRequest(cursor: "explicit-oldest", direction: "before"))
        XCTAssertEqual(locator.newestCursor, "explicit-newest")
    }

    func testTransientEmptyInitialHistoryRetriesSameRequestThenContinues() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .transientEmptyInitial)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let locator = try XCTUnwrap(account.chats.values.first)
        XCTAssertEqual(requests, [
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: nil, direction: nil),
        ])
        XCTAssertEqual(report.chats, 1)
        XCTAssertEqual(report.deferredChats, 0)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(locator.newestCursor, "seed-newest")
    }

    func testTransientEmptyInitialHistoryContinuationRetriesSameRequestThenContinues() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .transientEmptyInitialContinuation)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let locator = try XCTUnwrap(account.chats.values.first)
        XCTAssertEqual(requests, [
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
        ])
        XCTAssertEqual(report.chats, 1)
        XCTAssertEqual(report.deferredChats, 0)
        XCTAssertEqual(report.countedMessages, 2)
        XCTAssertEqual(account.messageIndex.count, 2)
        XCTAssertEqual(locator.newestCursor, "continuation-newest")
    }

    func testPersistentEmptyInitialHistoryDefersWithoutCheckpointOrBatch() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyInitial)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let first = try await engine.synchronize(now: now)
        let second = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        XCTAssertEqual(
            requests,
            Array(repeating: MessageRequest(cursor: nil, direction: nil), count: 4)
        )
        XCTAssertEqual(first.accounts, 1)
        XCTAssertEqual(first.chats, 0)
        XCTAssertEqual(first.deferredChats, 1)
        XCTAssertEqual(second.deferredChats, 1)
        XCTAssertTrue(account.chats.isEmpty)
        XCTAssertTrue(account.messageIndex.isEmpty)
        XCTAssertTrue(account.days.isEmpty)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
        let submitted = await crm.submittedBodies()
        XCTAssertTrue(submitted.isEmpty)
    }

    func testPersistentEmptyInitialHistoryContinuationDiscardsProvisionalChat() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyInitialContinuation)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        XCTAssertEqual(requests, [
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
        ])
        XCTAssertEqual(report.accounts, 1)
        XCTAssertEqual(report.chats, 0)
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(report.countedMessages, 0)
        XCTAssertTrue(account.chats.isEmpty)
        XCTAssertTrue(account.messageIndex.isEmpty)
        XCTAssertTrue(account.days.isEmpty)
        XCTAssertTrue(account.outbox.isEmpty)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
        let submitted = await crm.submittedBodies()
        XCTAssertTrue(submitted.isEmpty)
    }

    func testDeferredInitialHistoryRecoversOnNextRunWithoutDuplicateAggregation() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .deferredThenRecoveredInitial)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let deferred = try await engine.synchronize(now: now)
        let recovered = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let day = try XCTUnwrap(account.days.values.first)
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(requests, [
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: nil, direction: nil),
        ])
        XCTAssertEqual(deferred.deferredChats, 1)
        XCTAssertEqual(deferred.countedMessages, 0)
        XCTAssertEqual(recovered.deferredChats, 0)
        XCTAssertEqual(recovered.countedMessages, 1)
        XCTAssertEqual(account.chats.values.first?.newestCursor, "seed-newest")
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(day.inboundCount, 1)
        XCTAssertEqual(day.outboundCount, 0)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertFalse(state.writerGrant?.reconciliationRequired == true)
    }

    func testDeferredInitialHistoryContinuationRecoversWithoutDuplicateAggregation() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .deferredThenRecoveredInitialContinuation)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let deferred = try await engine.synchronize(now: now)
        let recovered = try await engine.synchronize(now: now.addingTimeInterval(60))

        let requests = await beeper.messageRequests()
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let day = try XCTUnwrap(account.days.values.first)
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(requests, [
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
        ])
        XCTAssertEqual(deferred.deferredChats, 1)
        XCTAssertEqual(deferred.countedMessages, 0)
        XCTAssertEqual(recovered.deferredChats, 0)
        XCTAssertEqual(recovered.countedMessages, 2)
        XCTAssertEqual(account.chats.values.first?.newestCursor, "continuation-newest")
        XCTAssertEqual(account.messageIndex.count, 2)
        XCTAssertEqual(day.inboundCount, 2)
        XCTAssertEqual(day.outboundCount, 0)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertFalse(state.writerGrant?.reconciliationRequired == true)
    }

    func testDeferredInitialHistoryDoesNotBlockHealthyChatDuringWriterReconciliation() async throws {
        let store = MemoryStateStore()
        let beeper = MixedInitialHistoryBeeper()
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let submitted = await crm.submittedBodies()
        let deferredMessageCalls = await beeper.deferredMessageCallCount()
        XCTAssertEqual(report.chats, 1)
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(report.acceptedBatches, 1)
        XCTAssertEqual(account.chats.count, 1)
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(account.days.count, 1)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
        XCTAssertEqual(deferredMessageCalls, 2)
    }

    func testDeferredInitialContinuationDoesNotBlockUnrelatedPeerPublication() async throws {
        let store = MemoryStateStore()
        let beeper = MixedInitialHistoryBeeper(deferAtContinuation: true)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let submitted = await crm.submittedBodies()
        let deferredMessageCalls = await beeper.deferredMessageCallCount()
        XCTAssertEqual(report.chats, 1)
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(report.acceptedBatches, 1)
        XCTAssertEqual(account.chats.count, 1)
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(account.days.count, 1)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
        XCTAssertEqual(deferredMessageCalls, 3)
    }

    func testDeferredChatCannotPublishPartialAggregateForSamePeerAndDay() async throws {
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: "telegram",
            selfUserID: "self-1"
        )
        let initial = try enabledState(
            writerGrant: DurableWriterGrant(
                grantID: UUID().uuidString.lowercased(),
                ownedEpoch: 1,
                reconciliationRequired: true
            ),
            accounts: [lane: AccountSyncState(sequenceRebaseRequired: true)]
        )
        let store = MemoryStateStore(initial: initial)
        let beeper = MixedInitialHistoryBeeper(deferredPeerID: "peer-1")
        let crm = FixtureCRM(expectedSequence: 2)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        let report = try await engine.synchronize(now: now)

        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts[lane])
        let day = try XCTUnwrap(account.days.values.first)
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(report.chats, 1)
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(report.acceptedBatches, 0)
        XCTAssertEqual(account.nextSequence, 2)
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(day.peerID, "peer-1")
        XCTAssertEqual(day.inboundCount, 1)
        XCTAssertTrue(day.dirty)
        XCTAssertFalse(day.exported)
        XCTAssertTrue(account.outbox.isEmpty)
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
    }

    func testDeferredContinuationCannotReplaceFullerSamePeerDayOnTakeover() async throws {
        let lane = try BridgeIdentity.accountLaneID(
            bridgeType: "telegram",
            selfUserID: "self-1"
        )
        let initial = try enabledState(
            writerGrant: DurableWriterGrant(
                grantID: UUID().uuidString.lowercased(),
                ownedEpoch: 1,
                reconciliationRequired: true
            ),
            accounts: [lane: AccountSyncState(sequenceRebaseRequired: true)]
        )
        let store = MemoryStateStore(initial: initial)
        let beeper = MixedInitialHistoryBeeper(
            deferredPeerID: "peer-1",
            deferAtContinuation: true
        )
        let crm = FixtureCRM(expectedSequence: 2)
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        let report = try await engine.synchronize(now: now)

        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts[lane])
        let day = try XCTUnwrap(account.days.values.first)
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(report.chats, 1)
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(report.acceptedBatches, 0)
        XCTAssertEqual(account.nextSequence, 2)
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(day.peerID, "peer-1")
        XCTAssertEqual(day.inboundCount, 1)
        XCTAssertTrue(day.dirty)
        XCTAssertFalse(day.exported)
        XCTAssertTrue(account.outbox.isEmpty)
        XCTAssertTrue(submitted.isEmpty)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
    }

    func testDeferredHistoryRebasePreservesDirtyLaneUntilReconciliationCanFinish() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .deferredInitialDuringHistoryRebase)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        var pendingReconciliation = await store.snapshot()
        let lane = try XCTUnwrap(pendingReconciliation.accounts.keys.first)
        var account = try XCTUnwrap(pendingReconciliation.accounts[lane])
        let locatorBefore = try XCTUnwrap(account.chats.values.first)
        let indexBefore = account.messageIndex
        let dayKey = try XCTUnwrap(account.days.keys.first)
        account.days[dayKey]?.dirty = true
        pendingReconciliation.accounts[lane] = account
        pendingReconciliation.writerGrant?.reconciliationRequired = true
        try await store.save(pendingReconciliation)
        let reconcilingEngine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        let report = try await reconcilingEngine.synchronize(
            now: now.addingTimeInterval(60)
        )

        let state = await store.snapshot()
        let preserved = try XCTUnwrap(state.accounts[lane])
        let requests = await beeper.messageRequests()
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(report.acceptedBatches, 0)
        XCTAssertEqual(requests.suffix(4), [
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: nil, direction: nil),
        ])
        XCTAssertEqual(preserved.chats.values.first, locatorBefore)
        XCTAssertEqual(preserved.messageIndex, indexBefore)
        XCTAssertTrue(preserved.days[dayKey]?.dirty == true)
        XCTAssertTrue(preserved.outbox.isEmpty)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
    }

    func testDeferredContinuationHistoryRebasePreservesLocatorIndexAndDirtyDay() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(
            mode: .deferredInitialContinuationDuringHistoryRebase
        )
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)

        var pendingReconciliation = await store.snapshot()
        let lane = try XCTUnwrap(pendingReconciliation.accounts.keys.first)
        var account = try XCTUnwrap(pendingReconciliation.accounts[lane])
        let locatorBefore = try XCTUnwrap(account.chats.values.first)
        let indexBefore = account.messageIndex
        let dayKey = try XCTUnwrap(account.days.keys.first)
        let dayBefore = try XCTUnwrap(account.days[dayKey])
        account.days[dayKey]?.dirty = true
        pendingReconciliation.accounts[lane] = account
        pendingReconciliation.writerGrant?.reconciliationRequired = true
        try await store.save(pendingReconciliation)
        let reconcilingEngine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )

        let report = try await reconcilingEngine.synchronize(
            now: now.addingTimeInterval(60)
        )

        let state = await store.snapshot()
        let preserved = try XCTUnwrap(state.accounts[lane])
        let requests = await beeper.messageRequests()
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(report.deferredChats, 1)
        XCTAssertEqual(report.acceptedBatches, 0)
        XCTAssertEqual(requests.suffix(5), [
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: "seed-newest", direction: "after"),
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: "rebase-continuation", direction: "before"),
            MessageRequest(cursor: "rebase-continuation", direction: "before"),
        ])
        XCTAssertEqual(preserved.chats.values.first, locatorBefore)
        XCTAssertEqual(preserved.messageIndex, indexBefore)
        XCTAssertEqual(preserved.days[dayKey]?.inboundCount, dayBefore.inboundCount)
        XCTAssertTrue(preserved.days[dayKey]?.dirty == true)
        XCTAssertTrue(preserved.outbox.isEmpty)
        XCTAssertEqual(submitted.count, 1)
        XCTAssertTrue(state.writerGrant?.reconciliationRequired == true)
    }

    func testEmptyInitialHistoryRetryConsumesSharedPageBudgetAtomically() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyInitial)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxMessagePagesPerChat: 1),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("initial empty-page recovery exceeded its shared page budget")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messagePageCapacity))
        }

        let after = await store.snapshot()
        let requests = await beeper.messageRequests()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(requests, [MessageRequest(cursor: nil, direction: nil)])
        XCTAssertTrue(submitted.isEmpty)
    }

    func testEmptyInitialHistoryContinuationRetryConsumesSharedPageBudgetAtomically() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .persistentEmptyInitialContinuation)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxMessagePagesPerChat: 2),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("initial continuation recovery exceeded its shared page budget")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messagePageCapacity))
        }

        let after = await store.snapshot()
        let requests = await beeper.messageRequests()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(requests, [
            MessageRequest(cursor: nil, direction: nil),
            MessageRequest(cursor: "continuation-cursor", direction: "before"),
        ])
        XCTAssertTrue(submitted.isEmpty)
    }

    func testMissingLegacyCursorOnNonemptyPageFailsClosedWithoutPersistence() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .emptyRequiredCursor)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("empty message sort key was accepted as a legacy cursor")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorMissing))
        }

        let after = await store.snapshot()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testOverCapacityLegacySortKeyFailsClosedWithoutPersistence() async throws {
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .overCapacityFallback)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("over-capacity sort key was accepted as a message cursor")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorCapacity))
        }

        let after = await store.snapshot()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testLegacySortKeyCyclesUseExactUTF8AndDiscardPartialAggregation() async throws {
        XCTAssertEqual(composedCursor, decomposedCursor)
        XCTAssertNotEqual(Data(composedCursor.utf8), Data(decomposedCursor.utf8))
        let store = MemoryStateStore()
        let beeper = CursorCompatibilityBeeper(mode: .exactByteCycle)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("repeated exact sort-key bytes were accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCursorStalled))
        }

        let requests = await beeper.messageRequests()
        let after = await store.snapshot()
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(Data(try XCTUnwrap(requests[1].cursor).utf8), Data(composedCursor.utf8))
        XCTAssertEqual(Data(try XCTUnwrap(requests[2].cursor).utf8), Data(decomposedCursor.utf8))
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testStandardPolicyTraversesMoreThanOneHundredMessagePages() async throws {
        XCTAssertEqual(BridgeSyncPolicy.standard.maxMessagePagesPerChat, 500)
        XCTAssertNoThrow(try BridgeSyncPolicy(maxMessagePagesPerChat: 500))
        XCTAssertThrowsError(try BridgeSyncPolicy(maxMessagePagesPerChat: 501))

        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .finiteMessagePages(101))
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: FixtureCRM(), store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)
        let messageCalls = await beeper.messageCallIDs()
        let status = try await engine.status()
        XCTAssertEqual(messageCalls.count, 101)
        XCTAssertEqual(report.countedMessages, 101)
        XCTAssertEqual(status.accounts, 1)
        XCTAssertEqual(status.indexedMessages, 101)
    }

    func testIncrementalAndOverlapShareOneMessagePageBudget() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .incrementalSharedPageBudget)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(maxMessagePagesPerChat: 3),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        _ = try await engine.synchronize(now: now)
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now.addingTimeInterval(60))
            XCTFail("incremental and overlap passes exceeded their shared page budget")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messagePageCapacity))
        }

        let after = await store.snapshot()
        let messageCalls = await beeper.messageCallIDs()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertEqual(messageCalls.count, 4)
        XCTAssertEqual(submitted.count, 1)
    }

    func testMessageCountCapacityHasPrivacySafeFailureCode() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .finiteMessagePages(2))
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            policy: try BridgeSyncPolicy(
                maxMessagePagesPerChat: 5,
                maxMessagesPerChat: 1
            ),
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()

        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("per-chat message count capacity was exceeded")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .sourceCrawl(.messageCountCapacity))
        }

        let after = await store.snapshot()
        let submitted = await crm.submittedBodies()
        assertStateUnchangedExceptWriterLease(after, before)
        XCTAssertTrue(submitted.isEmpty)
    }

    func testAmbiguousBotChatIsSkippedWithoutAbortingValidChatInSameAccount() async throws {
        let store = MemoryStateStore()
        let beeper = CrawlBoundaryBeeper(mode: .botAndValidChat)
        let crm = FixtureCRM()
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination,
            unsafeWithoutProcessLockForTests: true
        )
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        let messageCalls = await beeper.messageCallIDs()
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(report.chats, 1)
        XCTAssertEqual(report.countedMessages, 1)
        XCTAssertEqual(report.acceptedBatches, 1)
        XCTAssertEqual(account.chats.count, 1)
        XCTAssertEqual(account.messageIndex.count, 1)
        XCTAssertEqual(account.days.values.first?.inboundCount, 1)
        XCTAssertEqual(messageCalls, ["chat-valid"])
        XCTAssertEqual(submitted.count, 1)
    }

    func testTwoEnginesCannotShareOneCanonicalLockFile() throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("bridge-lock-tests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let lockURL = temporary
            .appendingPathComponent(BridgePaths.applicationSupportComponent, isDirectory: true)
            .appendingPathComponent("bridge.lock")
        let first = try BridgeSyncEngine(
            testingLockedBeeper: FixtureBeeper(), crm: FixtureCRM(),
            store: MemoryStateStore(), stateKey: stateKey,
            destination: destination, testingLockFileURL: lockURL
        )
        XCTAssertThrowsError(try BridgeSyncEngine(
            testingLockedBeeper: FixtureBeeper(), crm: FixtureCRM(),
            store: MemoryStateStore(), stateKey: stateKey,
            destination: destination, testingLockFileURL: lockURL
        )) { error in
            XCTAssertEqual(error as? BridgeFailure, .lockUnavailable)
        }
        _ = first
    }

    func testMergedChatsSyncMembersUnderTheirOwnAccountAndDeduplicatePages() async throws {
        let member = mergedChat(id: "member-one", parentID: "merged-parent")
        let otherMember = mergedChat(id: "member-two", parentID: "merged-parent")
        let foreignMember = mergedChat(
            id: "foreign-member", accountID: "route-other", parentID: "merged-parent"
        )
        let parent = mergedChat(
            id: "merged-parent", accountID: "matrix",
            members: [member.id, otherMember.id, foreignMember.id, member.id]
        )
        let beeper = MergedChatBeeper(
            pages: [
                BeeperChatPage(
                    items: [member, parent], hasMore: true,
                    oldestCursor: "next-search-page", newestCursor: nil
                ),
                BeeperChatPage(
                    items: [parent, otherMember], hasMore: false,
                    oldestCursor: nil, newestCursor: nil
                ),
            ],
            details: [member, otherMember, foreignMember]
        )
        let store = MemoryStateStore()
        let crm = FixtureCRM()
        let engine = try mergedEngine(beeper: beeper, crm: crm, store: store)
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        XCTAssertEqual(report.chats, 2)
        XCTAssertEqual(report.countedMessages, 2)
        XCTAssertEqual(report.acceptedBatches, 1)
        let state = await store.snapshot()
        let account = try XCTUnwrap(state.accounts.values.first)
        XCTAssertEqual(Set(account.chats.values.map(\.chatID)), [member.id, otherMember.id])
        XCTAssertTrue(account.chats.values.allSatisfy { $0.routingAccountID == "route-1" })
        XCTAssertEqual(account.messageIndex.count, 2)
        XCTAssertEqual(account.days.values.reduce(0) { $0 + $1.inboundCount }, 2)
        let messageIDs = await beeper.messageChatIDs()
        XCTAssertEqual(messageIDs, [member.id, otherMember.id])
        let cursors = await beeper.searchRequestCursors()
        XCTAssertEqual(cursors, [nil, "next-search-page"])
        let fetched = await beeper.detailChatIDs()
        XCTAssertFalse(fetched.contains(parent.id))
        XCTAssertEqual(fetched.filter { $0 == foreignMember.id }.count, 1)
        let submitted = await crm.submittedBodies()
        XCTAssertEqual(submitted.count, 1)
        XCTAssertNil(submitted[0].range(of: Data("matrix".utf8)))
        XCTAssertNil(submitted[0].range(of: Data("foreign-member".utf8)))
    }

    func testMergedChatWithOnlyForeignMembersDoesNotReadTheirMessages() async throws {
        let foreign = mergedChat(
            id: "foreign-member", accountID: "route-other", parentID: "merged-parent"
        )
        let parent = mergedChat(
            id: "merged-parent", accountID: "matrix", members: [foreign.id]
        )
        let beeper = MergedChatBeeper(chats: [parent], details: [foreign])
        let engine = try mergedEngine(beeper: beeper)
        try await engine.activate(consent: ownerConsent())

        let report = try await engine.synchronize(now: now)

        XCTAssertEqual(report.chats, 0)
        XCTAssertEqual(report.countedMessages, 0)
        let messages = await beeper.messageChatIDs()
        XCTAssertTrue(messages.isEmpty)
    }

    func testForeignAccountSearchResultWithoutMergeStillFailsClosed() async throws {
        let chat = mergedChat(id: "foreign-member", accountID: "route-other")
        try await assertMergedChatFailure(MergedChatBeeper(chats: [chat], details: []))
    }

    func testMalformedMergedChatMembershipFailsBeforeReadingMessages() async throws {
        let member = mergedChat(id: "member-one", parentID: "merged-parent")
        for members in [[], ["merged-parent"], [""], [String(repeating: "x", count: 4_097)]] {
            let parent = mergedChat(
                id: "merged-parent", accountID: "matrix", members: members
            )
            try await assertMergedChatFailure(MergedChatBeeper(chats: [parent], details: [member]))
        }
    }

    func testMergedChatRejectsNestedAndChangedMembership() async throws {
        let parent = mergedChat(
            id: "merged-parent", accountID: "matrix", members: ["member-one"]
        )
        let invalidMembers = [
            mergedChat(id: "member-one", members: ["nested-member"], parentID: parent.id),
            mergedChat(id: "member-one", parentID: "another-parent"),
            mergedChat(id: "member-one"),
        ]
        for member in invalidMembers {
            try await assertMergedChatFailure(MergedChatBeeper(chats: [parent], details: [member]))
        }
    }

    func testMergedChatMemberDetailMustMatchRequestedID() async throws {
        let parent = mergedChat(
            id: "merged-parent", accountID: "matrix", members: ["member-one"]
        )
        let beeper = MergedChatBeeper(
            chats: [parent],
            details: [mergedChat(id: "member-one", parentID: parent.id)],
            replaceDetailID: true
        )
        try await assertMergedChatFailure(beeper)
    }

    func testMergedChatMembershipCannotChangeBetweenSearchPages() async throws {
        let first = mergedChat(id: "member-one", parentID: "merged-parent")
        let second = mergedChat(id: "member-two", parentID: "merged-parent")
        let parent = mergedChat(
            id: "merged-parent", accountID: "matrix", members: [first.id]
        )
        let changed = mergedChat(
            id: parent.id, accountID: "matrix", members: [second.id]
        )
        let beeper = MergedChatBeeper(
            pages: [
                BeeperChatPage(
                    items: [parent], hasMore: true,
                    oldestCursor: "next-search-page", newestCursor: nil
                ),
                BeeperChatPage(
                    items: [changed], hasMore: false,
                    oldestCursor: nil, newestCursor: nil
                ),
            ],
            details: [first, second]
        )
        try await assertMergedChatFailure(beeper)
    }

    func testMergedChatMemberCannotBeClaimedByTwoParents() async throws {
        let member = mergedChat(id: "member-one", parentID: "parent-one")
        let parents = ["parent-one", "parent-two"].map {
            mergedChat(id: $0, accountID: "matrix", members: [member.id])
        }
        let beeper = MergedChatBeeper(chats: parents, details: [member])
        try await assertMergedChatFailure(beeper)
    }

    func testMergedChatExpansionUsesChatCountBudgetBeforeFetchingExcessMembers() async throws {
        let members = (1...3).map { mergedChat(id: "member-\($0)", parentID: "merged-parent") }
        let parent = mergedChat(
            id: "merged-parent", accountID: "matrix", members: members.map(\.id)
        )
        let beeper = MergedChatBeeper(chats: [parent], details: members)
        try await assertMergedChatFailure(
            beeper, policy: BridgeSyncPolicy(maxChatsPerRun: 2),
            expected: .sourceCrawl(.chatCountCapacity)
        )
        let fetched = await beeper.detailChatIDs()
        XCTAssertLessThanOrEqual(fetched.count, 1)
    }

    func testMergedChatMessagesStillRequireMatchingAccount() async throws {
        let member = mergedChat(id: "member-one", parentID: "merged-parent")
        let parent = mergedChat(id: "merged-parent", accountID: "matrix", members: [member.id])
        let beeper = MergedChatBeeper(
            chats: [parent], details: [member], foreignMessages: true
        )
        try await assertMergedChatFailure(beeper, expectNoMessages: false)
    }

    private func mergedChat(
        id: String,
        accountID: String = "route-1",
        members: [String]? = nil,
        parentID: String? = nil
    ) -> BeeperChat {
        BeeperChat(
            id: id, accountID: accountID, type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "self-1", isSelf: true),
                    BeeperParticipant(id: "peer-1", isSelf: false),
                ],
                hasMore: false, total: 2
            ),
            merge: members.map { BeeperChatMerge(chatIDs: $0) },
            mergedIntoChatID: parentID
        )
    }

    private func mergedEngine(
        beeper: MergedChatBeeper,
        crm: FixtureCRM = FixtureCRM(),
        store: MemoryStateStore = MemoryStateStore(),
        policy: BridgeSyncPolicy = .standard
    ) throws -> BridgeSyncEngine {
        try BridgeSyncEngine(
            testingBeeper: beeper, crm: crm, store: store,
            stateKey: stateKey, destination: destination, policy: policy,
            unsafeWithoutProcessLockForTests: true
        )
    }

    private func assertMergedChatFailure(
        _ beeper: MergedChatBeeper,
        policy: BridgeSyncPolicy = .standard,
        expected: BridgeFailure = .unexpectedResponse,
        expectNoMessages: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let store = MemoryStateStore()
        let crm = FixtureCRM()
        let engine = try mergedEngine(beeper: beeper, crm: crm, store: store, policy: policy)
        try await engine.activate(consent: ownerConsent())
        let before = await store.snapshot()
        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("invalid merged chat was accepted", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? BridgeFailure, expected, file: file, line: line)
        }
        let after = await store.snapshot()
        assertStateUnchangedExceptWriterLease(after, before, file: file, line: line)
        let submitted = await crm.submittedBodies()
        XCTAssertTrue(submitted.isEmpty, file: file, line: line)
        if expectNoMessages {
            let messages = await beeper.messageChatIDs()
            XCTAssertTrue(messages.isEmpty, file: file, line: line)
        }
    }

    private func assertAbsent(_ canaries: [String], from data: Data, surface: String) {
        for canary in canaries {
            XCTAssertNil(
                data.range(of: Data(canary.utf8)),
                "content canary leaked into \(surface): \(canary)"
            )
        }
    }

    private func assertStateUnchangedExceptWriterLease(
        _ after: BridgeState,
        _ before: BridgeState,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if before.writerGrant == nil, let acquired = after.writerGrant {
            XCTAssertTrue(
                BridgeState.validWriterGrantID(acquired.grantID),
                file: file,
                line: line
            )
            XCTAssertEqual(acquired.ownedEpoch, 1, file: file, line: line)
            XCTAssertTrue(acquired.reconciliationRequired, file: file, line: line)
        } else {
            XCTAssertEqual(after.writerGrant, before.writerGrant, file: file, line: line)
        }
        var normalized = after
        normalized.writerGrant = before.writerGrant
        XCTAssertEqual(normalized, before, file: file, line: line)
    }

    private func enabledState(
        writerGrant: DurableWriterGrant,
        accounts: [String: AccountSyncState]
    ) throws -> BridgeState {
        BridgeState(
            syncEnabled: true,
            configuration: BridgeDurableConfiguration(
                canonicalCRMOrigin: destination.url.absoluteString,
                acceptedSecurityModelIdentifier: BridgeSecurityModel.identifier,
                acceptedHostBuildIdentifier: BridgeSecurityModel.hostBuildIdentifier,
                loopbackSourceAccepted: true,
                writerCoordinationAccepted: true
            ),
            destinationBinding: try BridgeIdentity.stateBinding(for: destination.url),
            indexKeyBinding: BridgeIdentity.stateKeyBinding(from: stateKey),
            writerGrant: writerGrant,
            accounts: accounts
        )
    }

    private func legacyPendingAccount(
        lane: String,
        peerID: String
    ) throws -> (account: AccountSyncState, body: Data) {
        let network = "telegram"
        let localDate = "2026-08-09"
        let dayKey = BridgeIdentity.dayKey(
            network: network,
            peerID: peerID,
            localDate: localDate
        )
        let day = DailyAggregate(
            network: network,
            peerID: peerID,
            displayName: nil,
            phoneE164: nil,
            email: nil,
            username: nil,
            localDate: localDate,
            firstAtUTC: "2026-08-09T10:00:00.000Z",
            lastAtUTC: "2026-08-09T10:00:00.000Z",
            inboundCount: 1,
            revision: 1,
            dirty: false,
            exported: true
        )
        let batchID = UUID().uuidString.lowercased()
        let batch = CRMChatBatch(
            accountID: lane,
            batchID: batchID,
            sequence: 1,
            timezone: "Europe/Berlin",
            coverage: CRMCoverage(
                fromUTC: "2026-08-08T22:00:00.000Z",
                toUTC: "2026-08-09T22:00:00.000Z",
                complete: false
            ),
            identities: [CRMIdentity(network: network, peerID: peerID)],
            activityDays: [.active(
                network: network,
                peerID: peerID,
                localDate: localDate,
                firstAtUTC: "2026-08-09T10:00:00.000Z",
                lastAtUTC: "2026-08-09T10:00:00.000Z",
                inboundCount: 1,
                outboundCount: 0
            )]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let body = try encoder.encode(batch)
        let pending = PendingBatch(
            accountLaneID: lane,
            batchID: batchID,
            sequence: 1,
            body: body,
            identityCount: 1,
            activityDayCount: 1,
            affectedDayRevisions: [dayKey: 1]
        )
        return (
            AccountSyncState(
                nextSequence: 1,
                preflightEstablished: true,
                timezoneID: "Europe/Berlin",
                days: [dayKey: day],
                outbox: [pending]
            ),
            body
        )
    }

    private func makeLegacyPendingFixture() async throws -> (
        store: MemoryStateStore,
        beeper: FixtureBeeper,
        body: Data
    ) {
        let store = MemoryStateStore()
        let beeper = FixtureBeeper()
        let crm = FixtureCRM(failures: [.retryable(retryAfterSeconds: 120)])
        let engine = try BridgeSyncEngine(
            testingBeeper: beeper,
            crm: crm,
            store: store,
            stateKey: stateKey,
            destination: destination,
            unsafeWithoutProcessLockForTests: true,
            retryClock: FixedBridgeClock(value: now)
        )
        try await engine.activate(consent: ownerConsent())
        do {
            _ = try await engine.synchronize(now: now)
            XCTFail("retry fixture unexpectedly accepted its pending batch")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .retryable(retryAfterSeconds: 120))
        }

        var legacy = await store.snapshot()
        let lane = try XCTUnwrap(legacy.accounts.keys.first)
        var account = try XCTUnwrap(legacy.accounts[lane])
        let current = try XCTUnwrap(account.outbox.first)
        account.outbox = [PendingBatch(
            accountLaneID: current.accountLaneID,
            batchID: current.batchID,
            sequence: current.sequence,
            body: current.body,
            identityCount: current.identityCount,
            activityDayCount: current.activityDayCount,
            affectedDayRevisions: current.affectedDayRevisions,
            retryNotBefore: current.retryNotBefore,
            attemptCount: current.attemptCount
        )]
        legacy.accounts[lane] = account
        legacy.writerGrant = nil
        try await store.save(legacy)
        return (store, beeper, current.body)
    }

    private func ownerConsent() -> BridgeActivationConsent {
        BridgeActivationConsent(
            loopbackSource: .acceptUnauthenticatedLoopbackSource,
            writerCoordination: .acceptActiveStandbyCoordination
        )
    }
}

private actor MemoryStateStore: BridgeStatePersistence {
    private var state: BridgeState
    private var nextSaveFailure: BridgeFailure?

    init(initial: BridgeState = BridgeState()) {
        state = initial
    }

    func load() async throws -> BridgeState { state }

    func save(_ state: BridgeState) async throws {
        if let failure = nextSaveFailure {
            nextSaveFailure = nil
            throw failure
        }
        try state.validate()
        self.state = state
    }

    func snapshot() -> BridgeState { state }
    func failNextSave(with failure: BridgeFailure) { nextSaveFailure = failure }
}

private actor NumberedFailingLoadStore: BridgeStatePersistence {
    private var state = BridgeState()
    private var loadCount = 0
    private let failOnLoad: Int

    init(failOnLoad: Int) { self.failOnLoad = failOnLoad }

    func load() async throws -> BridgeState {
        loadCount += 1
        if loadCount == failOnLoad { throw BridgeFailure.stateCrypto }
        return state
    }

    func save(_ state: BridgeState) async throws {
        try state.validate()
        self.state = state
    }
}

private struct FixedBridgeClock: BridgeClock {
    let value: Date

    func now() -> Date { value }
}

private actor FixtureCRM: CRMAPI {
    private var failures: [BridgeFailure]
    private var bodies: [Data] = []
    private var expectedSequence = 1
    private var timezone = "Europe/Berlin"
    private var preflightCalls = 0
    private let writerEpoch = 1
    private var leaseOperations: [CRMWriterLeaseOperation] = []

    init(failures: [BridgeFailure] = [], expectedSequence: Int = 1) {
        self.failures = failures
        self.expectedSequence = expectedSequence
    }

    func preflight(accountID: String) async throws -> CRMPreflightResponse {
        preflightCalls += 1
        return CRMPreflightResponse(
            schemaVersion: 1,
            source: "beeper",
            timezone: timezone,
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
        leaseOperations.append(request.operation)
        let status: CRMWriterLeaseStatus
        switch request.operation {
        case .acquire:
            status = .active
        case .renew:
            guard request.epoch == writerEpoch else { throw BridgeFailure.writerSuperseded }
            status = .active
        case .release:
            guard request.epoch == writerEpoch else { throw BridgeFailure.writerSuperseded }
            status = .released
        }
        return CRMWriterLeaseResponse(
            status: status,
            epoch: writerEpoch,
            leaseExpiresAt: "2026-08-10T12:05:00.000Z",
            serverTime: "2026-08-10T12:00:00.000Z",
            renewAfterSeconds: status == .released ? 0 : 75
        )
    }

    func submit(body: Data, fence: CRMWriterFence?) async throws -> CRMReceipt {
        guard fence?.epoch == writerEpoch else { throw BridgeFailure.writerFenceRequired }
        bodies.append(body)
        if !failures.isEmpty { throw failures.removeFirst() }
        let batch = try JSONDecoder().decode(CRMChatBatch.self, from: body)
        guard batch.sequence == expectedSequence else { throw BridgeFailure.sequenceConflict }
        expectedSequence += 1
        return CRMReceipt(
            accepted: true,
            receiptID: UUID().uuidString,
            operation: "accepted",
            sequence: batch.sequence,
            identityCount: batch.identities.count,
            activityDayCount: batch.activityDays.count
        )
    }

    func submittedBodies() -> [Data] { bodies }
    func preflightCallCount() -> Int { preflightCalls }
    func setTimezone(_ value: String) { timezone = value }
    func writerLeaseOperations() -> [CRMWriterLeaseOperation] { leaseOperations }
}

private enum RecoveryCRMMode: Equatable, Sendable {
    case standby
    case legacyDuplicate
    case legacyFenceRequired
    case legacyFenceThenPreflightFailure
}

private struct RecoverySubmission: Equatable, Sendable {
    let body: Data
    let fence: CRMWriterFence?
}

private actor RecoveryCRM: CRMAPI {
    private let mode: RecoveryCRMMode
    private var expectedSequence: Int
    private var captured: [RecoverySubmission] = []

    init(mode: RecoveryCRMMode) {
        self.mode = mode
        expectedSequence = mode == .legacyDuplicate ? 2 : 1
    }

    func preflight(accountID: String) async throws -> CRMPreflightResponse {
        if mode == .legacyFenceThenPreflightFailure {
            throw BridgeFailure.retryable(retryAfterSeconds: 60)
        }
        return CRMPreflightResponse(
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
        let status: CRMWriterLeaseStatus
        if request.operation == .release {
            status = .released
        } else {
            status = mode == .standby ? .standby : .active
        }
        return CRMWriterLeaseResponse(
            status: status,
            epoch: 2,
            leaseExpiresAt: "2026-08-10T12:05:00.000Z",
            serverTime: "2026-08-10T12:00:00.000Z",
            renewAfterSeconds: status == .released ? 0 : 75
        )
    }

    func submit(body: Data, fence: CRMWriterFence?) async throws -> CRMReceipt {
        captured.append(RecoverySubmission(body: body, fence: fence))
        let batch = try JSONDecoder().decode(CRMChatBatch.self, from: body)
        if fence == nil {
            switch mode {
            case .legacyDuplicate:
                return CRMReceipt(
                    accepted: true,
                    receiptID: UUID().uuidString,
                    operation: "duplicate",
                    sequence: batch.sequence,
                    identityCount: batch.identities.count,
                    activityDayCount: batch.activityDays.count
                )
            case .legacyFenceRequired, .legacyFenceThenPreflightFailure:
                throw BridgeFailure.writerFenceRequired
            case .standby:
                throw BridgeFailure.writerSuperseded
            }
        }
        guard fence?.epoch == 2, batch.sequence == expectedSequence else {
            throw BridgeFailure.sequenceConflict
        }
        expectedSequence += 1
        return CRMReceipt(
            accepted: true,
            receiptID: UUID().uuidString,
            operation: "accepted",
            sequence: batch.sequence,
            identityCount: batch.identities.count,
            activityDayCount: batch.activityDays.count
        )
    }

    func submissions() -> [RecoverySubmission] { captured }
}

private actor MultiLaneRecoveryCRM: CRMAPI {
    private let outcomes: [String: BridgeFailure]
    private var lanes: [String] = []

    init(outcomes: [String: BridgeFailure]) {
        self.outcomes = outcomes
    }

    func preflight(accountID: String) async throws -> CRMPreflightResponse {
        _ = accountID
        throw BridgeFailure.unexpectedResponse
    }

    func writerLease(_ request: CRMWriterLeaseRequest) async throws -> CRMWriterLeaseResponse {
        CRMWriterLeaseResponse(
            status: request.operation == .release ? .released : .active,
            epoch: 2,
            leaseExpiresAt: "2026-08-10T12:05:00.000Z",
            serverTime: "2026-08-10T12:00:00.000Z",
            renewAfterSeconds: request.operation == .release ? 0 : 75
        )
    }

    func submit(body: Data, fence: CRMWriterFence?) async throws -> CRMReceipt {
        guard fence == nil else { throw BridgeFailure.unexpectedResponse }
        let batch = try JSONDecoder().decode(CRMChatBatch.self, from: body)
        lanes.append(batch.accountID)
        throw outcomes[batch.accountID] ?? BridgeFailure.unexpectedResponse
    }

    func submittedLanes() -> [String] { lanes }
}

private actor FailingAccountsBeeper: BeeperAPI {
    private var accountCalls = 0

    func accounts() async throws -> [BeeperAccount] {
        accountCalls += 1
        throw BridgeFailure.retryable(retryAfterSeconds: 60)
    }

    func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage {
        _ = accountID; _ = activeAfter; _ = cursor
        throw BridgeFailure.unexpectedResponse
    }

    func chat(id: String) async throws -> BeeperChat {
        _ = id
        throw BridgeFailure.unexpectedResponse
    }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        _ = chatID; _ = cursor; _ = direction
        throw BridgeFailure.unexpectedResponse
    }

    func accountsCallCount() -> Int { accountCalls }
}

private actor CountingBeeper: BeeperAPI {
    private let base: FixtureBeeper
    private var searchCalls = 0

    init(base: FixtureBeeper) { self.base = base }

    func accounts() async throws -> [BeeperAccount] { try await base.accounts() }

    func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage {
        searchCalls += 1
        return try await base.searchDirectChats(
            accountID: accountID,
            activeAfter: activeAfter,
            cursor: cursor
        )
    }

    func chat(id: String) async throws -> BeeperChat { try await base.chat(id: id) }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        try await base.messages(chatID: chatID, cursor: cursor, direction: direction)
    }

    func searchCallCount() -> Int { searchCalls }
}

private actor EpochRaceCRM: CRMAPI {
    private var epoch = 1
    private var expectedSequence = 1
    private var blockReceipt = false
    private var blockedReceiptContinuation: CheckedContinuation<Void, Never>?
    private var blockedReceiptDidStart = false
    private var blockedReceiptWaiters: [CheckedContinuation<Void, Never>] = []
    private var shouldSupersedeNextRenew = false

    func preflight(accountID: String) async throws -> CRMPreflightResponse {
        _ = accountID
        return CRMPreflightResponse(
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
        switch request.operation {
        case .renew:
            if shouldSupersedeNextRenew {
                shouldSupersedeNextRenew = false
                epoch += 1
                throw BridgeFailure.writerSuperseded
            }
            guard request.epoch == epoch else { throw BridgeFailure.writerSuperseded }
        case .release:
            guard request.epoch == epoch else { throw BridgeFailure.writerSuperseded }
        case .acquire:
            break
        }
        let released = request.operation == .release
        return CRMWriterLeaseResponse(
            status: released ? .released : .active,
            epoch: epoch,
            leaseExpiresAt: "2026-08-10T12:05:00.000Z",
            serverTime: "2026-08-10T12:00:00.000Z",
            renewAfterSeconds: released ? 0 : 75
        )
    }

    func submit(body: Data, fence: CRMWriterFence?) async throws -> CRMReceipt {
        guard fence?.epoch == epoch else { throw BridgeFailure.writerSuperseded }
        let batch = try JSONDecoder().decode(CRMChatBatch.self, from: body)
        guard batch.sequence == expectedSequence else { throw BridgeFailure.sequenceConflict }
        expectedSequence += 1
        if blockReceipt {
            blockReceipt = false
            blockedReceiptDidStart = true
            let waiters = blockedReceiptWaiters
            blockedReceiptWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { blockedReceiptContinuation = $0 }
        }
        return CRMReceipt(
            accepted: true,
            receiptID: UUID().uuidString,
            operation: "accepted",
            sequence: batch.sequence,
            identityCount: batch.identities.count,
            activityDayCount: batch.activityDays.count
        )
    }

    func blockNextAcceptedReceipt() { blockReceipt = true }
    func supersedeNextRenew() { shouldSupersedeNextRenew = true }
    func waitForBlockedReceipt() async {
        guard !blockedReceiptDidStart else { return }
        await withCheckedContinuation { blockedReceiptWaiters.append($0) }
    }
    func releaseBlockedReceipt() {
        blockedReceiptContinuation?.resume()
        blockedReceiptContinuation = nil
    }
}

private actor CancellationLeaseCRM: CRMAPI {
    private var epoch = 1
    private var shouldBlockTakeover = false
    private var blockedAcquireContinuation: CheckedContinuation<Void, Never>?
    private var blockedAcquireDidStart = false
    private var blockedAcquireWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseEpochValues: [Int] = []

    func preflight(accountID: String) async throws -> CRMPreflightResponse {
        _ = accountID
        throw BridgeFailure.unexpectedResponse
    }

    func writerLease(_ request: CRMWriterLeaseRequest) async throws -> CRMWriterLeaseResponse {
        switch request.operation {
        case .renew:
            if shouldBlockTakeover {
                epoch = 2
                throw BridgeFailure.writerSuperseded
            }
            guard request.epoch == epoch else { throw BridgeFailure.writerSuperseded }
        case .acquire:
            if shouldBlockTakeover {
                shouldBlockTakeover = false
                blockedAcquireDidStart = true
                let waiters = blockedAcquireWaiters
                blockedAcquireWaiters.removeAll(keepingCapacity: false)
                for waiter in waiters { waiter.resume() }
                await withCheckedContinuation { blockedAcquireContinuation = $0 }
            }
        case .release:
            if let epoch = request.epoch { releaseEpochValues.append(epoch) }
        }
        let released = request.operation == .release
        return CRMWriterLeaseResponse(
            status: released ? .released : .active,
            epoch: request.epoch ?? epoch,
            leaseExpiresAt: "2026-08-10T12:05:00.000Z",
            serverTime: "2026-08-10T12:00:00.000Z",
            renewAfterSeconds: released ? 0 : 75
        )
    }

    func submit(body: Data, fence: CRMWriterFence?) async throws -> CRMReceipt {
        _ = body; _ = fence
        throw BridgeFailure.unexpectedResponse
    }

    func blockTakeoverAcquire() { shouldBlockTakeover = true }
    func waitForBlockedAcquire() async {
        guard !blockedAcquireDidStart else { return }
        await withCheckedContinuation { blockedAcquireWaiters.append($0) }
    }
    func releaseBlockedAcquire() {
        blockedAcquireContinuation?.resume()
        blockedAcquireContinuation = nil
    }
    func releasedEpochs() -> [Int] { releaseEpochValues }
}

private actor FixtureBeeper: BeeperAPI {
    private let account: BeeperAccount
    private let chatValue: BeeperChat
    private var messageValue: BeeperMessage
    private var accountsCalls = 0
    private var messageCalls = 0

    init() {
        account = BeeperAccount(
            accountID: "route-1",
            bridge: BeeperBridge(id: "bridge-1", type: "telegram", provider: "cloud"),
            user: BeeperUser(id: "self-1", isSelf: true),
            status: "connected"
        )
        chatValue = BeeperChat(
            id: "chat-1",
            accountID: "route-1",
            type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "self-1", isSelf: true),
                    BeeperParticipant(
                        id: "peer-1",
                        username: "alice",
                        phoneNumber: "+12025550100",
                        email: "alice@example.test",
                        fullName: "Alice Example",
                        isSelf: false
                    ),
                ],
                hasMore: false,
                total: 2
            )
        )
        messageValue = try! JSONDecoder().decode(BeeperMessage.self, from: Data("""
        {
          "id":"message-1","chatID":"chat-1","accountID":"route-1",
          "senderID":"peer-1","timestamp":"2026-08-09T10:00:00.000Z",
          "sortKey":"1","type":"TEXT","isSender":false,
          "text":"CANARY-MESSAGE-CONTENT",
          "attachments":[{"fileName":"CANARY-MESSAGE-CONTENT","transcription":"CANARY-MESSAGE-CONTENT"}],
          "links":[{"title":"CANARY-MESSAGE-CONTENT"}],
          "reactions":[{"key":"CANARY-MESSAGE-CONTENT"}],
          "sendStatus":{"status":"SUCCESS","error":"CANARY-MESSAGE-CONTENT"}
        }
        """.utf8))
    }

    func accounts() async throws -> [BeeperAccount] {
        accountsCalls += 1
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
            newestCursor: "chat-cursor"
        )
    }

    func chat(id: String) async throws -> BeeperChat { chatValue }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        messageCalls += 1
        if cursor == nil {
            return BeeperMessagePage(
                items: [messageValue],
                hasMore: false,
                oldestCursor: "oldest",
                newestCursor: "cursor+/=?&"
            )
        }
        return BeeperMessagePage(
            items: [],
            hasMore: false,
            oldestCursor: nil,
            newestCursor: cursor
        )
    }

    func accountsCallCount() -> Int { accountsCalls }
    func messageCallCount() -> Int { messageCalls }

    func markMessageDeleted() {
        messageValue = BeeperMessage(
            id: messageValue.id,
            chatID: messageValue.chatID,
            accountID: messageValue.accountID,
            senderID: messageValue.senderID,
            timestamp: messageValue.timestamp,
            sortKey: messageValue.sortKey,
            type: messageValue.type,
            isSender: messageValue.isSender,
            isHidden: messageValue.isHidden,
            isDeleted: true,
            sendStatus: messageValue.sendStatus
        )
    }
}

private actor MergedChatBeeper: BeeperAPI {
    private let pages: [BeeperChatPage]
    private let details: [String: BeeperChat]
    private let replaceDetailID: Bool
    private let foreignMessages: Bool
    private var searchCursors: [String?] = []
    private var detailIDs: [String] = []
    private var messageIDs: [String] = []

    init(
        pages: [BeeperChatPage]? = nil,
        chats: [BeeperChat] = [],
        details: [BeeperChat],
        replaceDetailID: Bool = false,
        foreignMessages: Bool = false
    ) {
        self.pages = pages ?? [
            BeeperChatPage(items: chats, hasMore: false, oldestCursor: nil, newestCursor: nil),
        ]
        self.details = Dictionary(uniqueKeysWithValues: details.map { ($0.id, $0) })
        self.replaceDetailID = replaceDetailID
        self.foreignMessages = foreignMessages
    }

    func accounts() async throws -> [BeeperAccount] {
        try await FixtureBeeper().accounts()
    }

    func searchDirectChats(
        accountID: String, activeAfter: Date, cursor: String?
    ) async throws -> BeeperChatPage {
        searchCursors.append(cursor)
        guard searchCursors.count <= pages.count else { throw BridgeFailure.unexpectedResponse }
        return pages[searchCursors.count - 1]
    }

    func chat(id: String) async throws -> BeeperChat {
        detailIDs.append(id)
        guard let chat = details[id] else { throw BridgeFailure.unexpectedResponse }
        guard replaceDetailID else { return chat }
        return BeeperChat(
            id: "wrong-member", accountID: chat.accountID, type: chat.type,
            participants: chat.participants, mergedIntoChatID: chat.mergedIntoChatID
        )
    }

    func messages(
        chatID: String, cursor: String?, direction: String?
    ) async throws -> BeeperMessagePage {
        messageIDs.append(chatID)
        guard let chat = details[chatID] else { throw BridgeFailure.unexpectedResponse }
        return BeeperMessagePage(
            items: [BeeperMessage(
                id: "message-\(chatID)", chatID: chatID,
                accountID: foreignMessages ? "route-other" : chat.accountID,
                senderID: "peer-1", timestamp: "2026-08-09T10:00:00.000Z",
                sortKey: "sort-\(chatID)", type: "TEXT", isSender: false
            )],
            hasMore: false, oldestCursor: "oldest-\(chatID)", newestCursor: "newest-\(chatID)"
        )
    }

    func searchRequestCursors() -> [String?] { searchCursors }
    func detailChatIDs() -> [String] { detailIDs }
    func messageChatIDs() -> [String] { messageIDs }
}

private enum CrawlBoundaryMode: Sendable {
    case repeatedChatCursor
    case canonicallyEquivalentChatCursors
    case exhaustedChatPageLimit
    case nilChatCursor
    case emptyChatCursor
    case overCapacityChatCursor
    case repeatedMessageCursor
    case canonicallyEquivalentMessageCursors
    case exhaustedMessagePageLimit
    case nilMessageCursor
    case emptyMessageCursor
    case overCapacityMessageCursor
    case terminalMessageCheckpointMissing
    case terminalMessageCheckpointOverCapacity
    case finiteMessagePages(Int)
    case incrementalSharedPageBudget
    case botAndValidChat
}

private actor CrawlBoundaryBeeper: BeeperAPI {
    private let mode: CrawlBoundaryMode
    private let account: BeeperAccount
    private let validChat: BeeperChat
    private let botChat: BeeperChat
    private let message: BeeperMessage
    private var searchCalls = 0
    private var searchCursors: [String?] = []
    private var messageCalls: [String] = []
    private var messageCursors: [String?] = []
    private var incrementalAfterCalls = 0

    init(mode: CrawlBoundaryMode) {
        self.mode = mode
        account = BeeperAccount(
            accountID: "route-boundary",
            bridge: BeeperBridge(id: "bridge-boundary", type: "telegram", provider: "cloud"),
            user: BeeperUser(id: "self-boundary", isSelf: true),
            status: "connected"
        )
        validChat = BeeperChat(
            id: "chat-valid",
            accountID: "route-boundary",
            type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "self-boundary", isSelf: true),
                    BeeperParticipant(id: "peer-valid", username: "valid-peer", isSelf: false),
                ],
                hasMore: false,
                total: 2
            )
        )
        botChat = BeeperChat(
            id: "chat-bot",
            accountID: "route-boundary",
            type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "self-boundary", isSelf: true),
                    BeeperParticipant(
                        id: "peer-bot",
                        username: "bot-peer",
                        isSelf: false,
                        isNetworkBot: true
                    ),
                ],
                hasMore: false,
                total: 2
            )
        )
        message = BeeperMessage(
            id: "message-valid",
            chatID: "chat-valid",
            accountID: "route-boundary",
            senderID: "peer-valid",
            timestamp: "2026-08-09T10:00:00.000Z",
            sortKey: "message-sort-valid",
            type: "TEXT",
            isSender: false,
            sendStatus: BeeperSendStatus(status: "SUCCESS")
        )
    }

    func accounts() async throws -> [BeeperAccount] { [account] }

    func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage {
        searchCalls += 1
        searchCursors.append(cursor)
        switch mode {
        case .repeatedChatCursor:
            let cursor = switch searchCalls {
            case 1: "chat-cycle-a"
            case 2: "chat-cycle-b"
            default: "chat-cycle-a"
            }
            return BeeperChatPage(
                items: [validChat],
                hasMore: true,
                oldestCursor: cursor,
                newestCursor: nil
            )
        case .canonicallyEquivalentChatCursors:
            switch searchCalls {
            case 1:
                return BeeperChatPage(
                    items: [validChat],
                    hasMore: true,
                    oldestCursor: composedCursor,
                    newestCursor: nil
                )
            case 2:
                return BeeperChatPage(
                    items: [validChat],
                    hasMore: true,
                    oldestCursor: decomposedCursor,
                    newestCursor: nil
                )
            default:
                return BeeperChatPage(
                    items: [validChat],
                    hasMore: false,
                    oldestCursor: nil,
                    newestCursor: "chat-newest"
                )
            }
        case .nilChatCursor:
            return BeeperChatPage(
                items: [validChat],
                hasMore: true,
                oldestCursor: nil,
                newestCursor: nil
            )
        case .emptyChatCursor:
            return BeeperChatPage(
                items: [validChat],
                hasMore: true,
                oldestCursor: "",
                newestCursor: nil
            )
        case .overCapacityChatCursor:
            return BeeperChatPage(
                items: [validChat],
                hasMore: true,
                oldestCursor: String(repeating: "x", count: 4_097),
                newestCursor: nil
            )
        case .exhaustedChatPageLimit:
            return BeeperChatPage(
                items: [validChat],
                hasMore: true,
                oldestCursor: "chat-page-\(searchCalls)",
                newestCursor: nil
            )
        case .repeatedMessageCursor, .canonicallyEquivalentMessageCursors,
             .exhaustedMessagePageLimit, .nilMessageCursor, .emptyMessageCursor,
             .overCapacityMessageCursor, .terminalMessageCheckpointMissing,
             .terminalMessageCheckpointOverCapacity,
             .finiteMessagePages, .incrementalSharedPageBudget:
            return BeeperChatPage(
                items: [validChat],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: "chat-newest"
            )
        case .botAndValidChat:
            return BeeperChatPage(
                items: [botChat, validChat],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: "chat-newest"
            )
        }
    }

    func chat(id: String) async throws -> BeeperChat {
        switch id {
        case validChat.id: validChat
        case botChat.id: botChat
        default: throw BridgeFailure.unexpectedResponse
        }
    }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        messageCalls.append(chatID)
        messageCursors.append(cursor)
        guard chatID == validChat.id else { throw BridgeFailure.unexpectedResponse }
        switch mode {
        case .repeatedMessageCursor:
            let cursor = switch messageCalls.count {
            case 1: "message-cycle-a"
            case 2: "message-cycle-b"
            default: "message-cycle-a"
            }
            return BeeperMessagePage(
                items: [message],
                hasMore: true,
                oldestCursor: cursor,
                newestCursor: "message-newest"
            )
        case .canonicallyEquivalentMessageCursors:
            switch messageCalls.count {
            case 1:
                return BeeperMessagePage(
                    items: [messageForPage(1)],
                    hasMore: true,
                    oldestCursor: composedCursor,
                    newestCursor: "message-newest-1"
                )
            case 2:
                return BeeperMessagePage(
                    items: [messageForPage(2)],
                    hasMore: true,
                    oldestCursor: decomposedCursor,
                    newestCursor: "message-newest-2"
                )
            default:
                return BeeperMessagePage(
                    items: [messageForPage(3)],
                    hasMore: false,
                    oldestCursor: nil,
                    newestCursor: "message-newest-3"
                )
            }
        case .nilMessageCursor:
            return BeeperMessagePage(
                items: [],
                hasMore: true,
                oldestCursor: nil,
                newestCursor: "message-newest"
            )
        case .emptyMessageCursor:
            return BeeperMessagePage(
                items: [],
                hasMore: true,
                oldestCursor: "",
                newestCursor: "message-newest"
            )
        case .overCapacityMessageCursor:
            return BeeperMessagePage(
                items: [message],
                hasMore: true,
                oldestCursor: String(repeating: "x", count: 4_097),
                newestCursor: "message-newest"
            )
        case .terminalMessageCheckpointMissing:
            return BeeperMessagePage(
                items: [message],
                hasMore: false,
                oldestCursor: "message-oldest",
                newestCursor: nil
            )
        case .terminalMessageCheckpointOverCapacity:
            return BeeperMessagePage(
                items: [message],
                hasMore: false,
                oldestCursor: "message-oldest",
                newestCursor: String(repeating: "x", count: 4_097)
            )
        case .exhaustedMessagePageLimit:
            return BeeperMessagePage(
                items: [message],
                hasMore: true,
                oldestCursor: "message-page-\(messageCalls.count)",
                newestCursor: "message-newest"
            )
        case let .finiteMessagePages(total):
            let page = messageCalls.count
            return BeeperMessagePage(
                items: [messageForPage(page)],
                hasMore: page < total,
                oldestCursor: "message-page-\(page)",
                newestCursor: "message-newest-\(page)"
            )
        case .incrementalSharedPageBudget:
            if searchCalls == 1 {
                return BeeperMessagePage(
                    items: [messageForPage(1)],
                    hasMore: false,
                    oldestCursor: "message-initial-oldest",
                    newestCursor: "message-initial-newest"
                )
            }
            if direction == "after" {
                incrementalAfterCalls += 1
                return BeeperMessagePage(
                    items: [messageForPage(10 + incrementalAfterCalls)],
                    hasMore: incrementalAfterCalls == 1,
                    oldestCursor: "message-after-oldest-\(incrementalAfterCalls)",
                    newestCursor: "message-after-newest-\(incrementalAfterCalls)"
                )
            }
            return BeeperMessagePage(
                items: [messageForPage(20)],
                hasMore: true,
                oldestCursor: "message-overlap-oldest",
                newestCursor: "message-overlap-newest"
            )
        case .botAndValidChat, .canonicallyEquivalentChatCursors:
            return BeeperMessagePage(
                items: [message],
                hasMore: false,
                oldestCursor: "message-oldest",
                newestCursor: "message-newest"
            )
        case .repeatedChatCursor, .exhaustedChatPageLimit,
             .nilChatCursor, .emptyChatCursor,
             .overCapacityChatCursor:
            throw BridgeFailure.unexpectedResponse
        }
    }

    private func messageForPage(_ page: Int) -> BeeperMessage {
        BeeperMessage(
            id: "message-valid-\(page)",
            chatID: validChat.id,
            accountID: account.accountID,
            senderID: "peer-valid",
            timestamp: "2026-08-09T10:00:00.000Z",
            sortKey: "message-sort-valid-\(page)",
            type: "TEXT",
            isSender: false,
            sendStatus: BeeperSendStatus(status: "SUCCESS")
        )
    }

    func searchCallCount() -> Int { searchCalls }
    func searchRequestCursors() -> [String?] { searchCursors }
    func messageCallIDs() -> [String] { messageCalls }
    func messageRequestCursors() -> [String?] { messageCursors }
}

private struct MessageRequest: Equatable, Sendable {
    let cursor: String?
    let direction: String?
}

private enum CursorCompatibilityMode: Equatable, Sendable {
    case initial
    case incremental
    case transientEmptyInitial
    case persistentEmptyInitial
    case transientEmptyInitialContinuation
    case persistentEmptyInitialContinuation
    case deferredThenRecoveredInitial
    case deferredThenRecoveredInitialContinuation
    case deferredInitialDuringHistoryRebase
    case deferredInitialContinuationDuringHistoryRebase
    case transientEmptyAfter
    case transientEmptyAfterContinuation
    case persistentEmptyAfterHistoryRebase
    case persistentEmptyAfterContinuation
    case persistentEmptyAfterEmptyRebase
    case persistentEmptyAfterMessageCapacity
    case explicitPrecedence
    case emptyRequiredCursor
    case overCapacityFallback
    case exactByteCycle
}

private actor CursorCompatibilityBeeper: BeeperAPI {
    private let mode: CursorCompatibilityMode
    private let account: BeeperAccount
    private let chatValue: BeeperChat
    private var accountRuns = 0
    private var requests: [MessageRequest] = []
    private var afterCalls = 0

    init(mode: CursorCompatibilityMode) {
        self.mode = mode
        account = BeeperAccount(
            accountID: "route-compatibility",
            bridge: BeeperBridge(
                id: "bridge-compatibility",
                type: "telegram",
                provider: "cloud"
            ),
            user: BeeperUser(id: "self-compatibility", isSelf: true),
            status: "connected"
        )
        chatValue = BeeperChat(
            id: "chat-compatibility",
            accountID: "route-compatibility",
            type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "self-compatibility", isSelf: true),
                    BeeperParticipant(
                        id: "peer-compatibility",
                        username: "compatibility-peer",
                        isSelf: false
                    ),
                ],
                hasMore: false,
                total: 2
            )
        )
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
            newestCursor: "chat-compatibility-newest"
        )
    }

    func chat(id: String) async throws -> BeeperChat {
        guard id == chatValue.id else { throw BridgeFailure.unexpectedResponse }
        return chatValue
    }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        guard chatID == chatValue.id else { throw BridgeFailure.unexpectedResponse }
        requests.append(MessageRequest(cursor: cursor, direction: direction))

        switch mode {
        case .transientEmptyInitial:
            guard cursor == nil, direction == nil else {
                throw BridgeFailure.unexpectedResponse
            }
            if requests.count == 1 {
                return BeeperMessagePage(
                    items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
                )
            }
            guard requests.count == 2 else { throw BridgeFailure.unexpectedResponse }
            return seedPage()

        case .persistentEmptyInitial:
            guard cursor == nil, direction == nil else {
                throw BridgeFailure.unexpectedResponse
            }
            return BeeperMessagePage(
                items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
            )

        case .transientEmptyInitialContinuation,
             .persistentEmptyInitialContinuation:
            if cursor == nil, direction == nil {
                return BeeperMessagePage(
                    items: [message(id: "continuation-newest", sortKey: "continuation-newest")],
                    hasMore: true,
                    oldestCursor: "continuation-cursor",
                    newestCursor: "continuation-newest"
                )
            }
            guard cursor == "continuation-cursor", direction == "before" else {
                throw BridgeFailure.unexpectedResponse
            }
            if mode == .transientEmptyInitialContinuation, requests.count == 3 {
                return BeeperMessagePage(
                    items: [message(id: "continuation-oldest", sortKey: "continuation-oldest")],
                    hasMore: false,
                    oldestCursor: nil,
                    newestCursor: nil
                )
            }
            return BeeperMessagePage(
                items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
            )

        case .deferredThenRecoveredInitial:
            guard cursor == nil, direction == nil else {
                throw BridgeFailure.unexpectedResponse
            }
            if requests.count <= 2 {
                return BeeperMessagePage(
                    items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
                )
            }
            guard requests.count == 3 else { throw BridgeFailure.unexpectedResponse }
            return seedPage()

        case .deferredThenRecoveredInitialContinuation:
            if cursor == nil, direction == nil {
                return BeeperMessagePage(
                    items: [message(id: "continuation-newest", sortKey: "continuation-newest")],
                    hasMore: true,
                    oldestCursor: "continuation-cursor",
                    newestCursor: "continuation-newest"
                )
            }
            guard cursor == "continuation-cursor", direction == "before" else {
                throw BridgeFailure.unexpectedResponse
            }
            if accountRuns == 1 {
                return BeeperMessagePage(
                    items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
                )
            }
            return BeeperMessagePage(
                items: [message(id: "continuation-oldest", sortKey: "continuation-oldest")],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: nil
            )

        case .deferredInitialDuringHistoryRebase:
            if accountRuns == 1 { return seedPage() }
            if direction == "after" {
                afterCalls += 1
                guard afterCalls <= 2 else { throw BridgeFailure.unexpectedResponse }
                return emptyAfterPage()
            }
            guard cursor == nil, direction == nil else {
                throw BridgeFailure.unexpectedResponse
            }
            return BeeperMessagePage(
                items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
            )

        case .deferredInitialContinuationDuringHistoryRebase:
            if accountRuns == 1 { return seedPage() }
            if direction == "after" {
                afterCalls += 1
                guard afterCalls <= 2 else { throw BridgeFailure.unexpectedResponse }
                return emptyAfterPage()
            }
            if cursor == nil, direction == nil {
                return BeeperMessagePage(
                    items: [message(id: "rebase-newest", sortKey: "rebase-newest")],
                    hasMore: true,
                    oldestCursor: "rebase-continuation",
                    newestCursor: "rebase-newest"
                )
            }
            guard cursor == "rebase-continuation", direction == "before" else {
                throw BridgeFailure.unexpectedResponse
            }
            return BeeperMessagePage(
                items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
            )

        case .initial:
            switch requests.count {
            case 1:
                return BeeperMessagePage(
                    items: [
                        message(id: "initial-newest", sortKey: legacyNewestSortKey),
                        message(id: "initial-oldest", sortKey: legacyOldestSortKey),
                    ],
                    hasMore: true,
                    oldestCursor: "",
                    newestCursor: nil
                )
            case 2:
                return BeeperMessagePage(
                    items: [message(id: "initial-older", sortKey: "legacy-older-sort-key")],
                    hasMore: false,
                    oldestCursor: nil,
                    newestCursor: nil
                )
            default:
                throw BridgeFailure.unexpectedResponse
            }

        case .incremental:
            if accountRuns == 1 {
                guard cursor == nil, direction == nil else {
                    throw BridgeFailure.unexpectedResponse
                }
                return BeeperMessagePage(
                    items: [message(id: "seed", sortKey: "seed-sort-key")],
                    hasMore: false,
                    oldestCursor: "seed-oldest",
                    newestCursor: "seed-newest"
                )
            }
            if direction == "after" {
                afterCalls += 1
                switch afterCalls {
                case 1:
                    return BeeperMessagePage(
                        items: [
                            message(id: "after-old", sortKey: "after-page-old"),
                            message(id: "after-new", sortKey: "after-page-new"),
                        ],
                        hasMore: true,
                        oldestCursor: nil,
                        newestCursor: nil
                    )
                case 2:
                    return BeeperMessagePage(
                        items: [
                            message(id: "after-later-old", sortKey: "after-page-later-old"),
                            message(id: "after-newest", sortKey: "after-page-newest"),
                        ],
                        hasMore: false,
                        oldestCursor: nil,
                        newestCursor: nil
                    )
                default:
                    throw BridgeFailure.unexpectedResponse
                }
            }
            guard cursor == nil, direction == nil else {
                throw BridgeFailure.unexpectedResponse
            }
            return BeeperMessagePage(
                items: [],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: nil
            )

        case .transientEmptyAfterContinuation, .persistentEmptyAfterContinuation:
            if accountRuns == 1 { return seedPage() }
            if direction == "after" {
                afterCalls += 1
                if afterCalls == 1 {
                    guard cursor == "seed-newest" else { throw BridgeFailure.unexpectedResponse }
                    return BeeperMessagePage(
                        items: [message(id: "after-first", sortKey: "after-first")],
                        hasMore: true, oldestCursor: nil, newestCursor: nil
                    )
                }
                guard cursor == "after-first", afterCalls <= 3 else {
                    throw BridgeFailure.unexpectedResponse
                }
                if mode == .transientEmptyAfterContinuation, afterCalls == 3 {
                    return BeeperMessagePage(
                        items: [message(id: "retry-new", sortKey: "retry-new")],
                        hasMore: false, oldestCursor: "retry-oldest", newestCursor: "retry-newest"
                    )
                }
                return emptyAfterPage(emptyCursors: afterCalls == 3)
            }
            if mode == .transientEmptyAfterContinuation {
                guard cursor == nil, direction == nil else { throw BridgeFailure.unexpectedResponse }
                return BeeperMessagePage(
                    items: [], hasMore: false, oldestCursor: nil, newestCursor: nil
                )
            }
            guard cursor == nil, direction == nil else {
                throw BridgeFailure.unexpectedResponse
            }
            return BeeperMessagePage(
                items: [
                    message(id: "after-first", sortKey: "after-first"),
                    message(
                        id: "outside-overlap", sortKey: "outside-overlap",
                        timestamp: "2026-07-10T10:00:00.000Z"
                    ),
                ],
                hasMore: true, oldestCursor: "older-history", newestCursor: nil
            )

        case .transientEmptyAfter:
            if accountRuns == 1 {
                return seedPage()
            }
            if direction == "after" {
                afterCalls += 1
                if afterCalls == 1 {
                    return emptyAfterPage()
                }
                guard afterCalls == 2 else { throw BridgeFailure.unexpectedResponse }
                return BeeperMessagePage(
                    items: [message(id: "retry-new", sortKey: "retry-new")],
                    hasMore: false,
                    oldestCursor: "retry-oldest",
                    newestCursor: "retry-newest"
                )
            }
            guard cursor == nil, direction == nil else {
                throw BridgeFailure.unexpectedResponse
            }
            return BeeperMessagePage(
                items: [],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: nil
            )

        case .persistentEmptyAfterHistoryRebase,
             .persistentEmptyAfterEmptyRebase,
             .persistentEmptyAfterMessageCapacity:
            if accountRuns == 1 {
                return seedPage()
            }
            if direction == "after" {
                afterCalls += 1
                guard afterCalls <= 2 else { throw BridgeFailure.unexpectedResponse }
                return emptyAfterPage(emptyCursors: afterCalls == 2)
            }
            if mode == .persistentEmptyAfterEmptyRebase {
                guard cursor == nil, direction == nil else {
                    throw BridgeFailure.unexpectedResponse
                }
                return BeeperMessagePage(
                    items: [],
                    hasMore: false,
                    oldestCursor: nil,
                    newestCursor: nil
                )
            }
            if mode == .persistentEmptyAfterMessageCapacity {
                guard cursor == nil, direction == nil else {
                    throw BridgeFailure.unexpectedResponse
                }
                return BeeperMessagePage(
                    items: [
                        message(id: "capacity-one", sortKey: "capacity-one"),
                        message(id: "capacity-two", sortKey: "capacity-two"),
                    ],
                    hasMore: false,
                    oldestCursor: "capacity-oldest",
                    newestCursor: "capacity-newest"
                )
            }
            if cursor == nil, direction == nil {
                return BeeperMessagePage(
                    items: [message(id: "rebase-new", sortKey: "rebase-new")],
                    hasMore: true,
                    oldestCursor: "rebase-oldest",
                    newestCursor: "rebase-newest"
                )
            }
            guard cursor == "rebase-oldest", direction == "before" else {
                throw BridgeFailure.unexpectedResponse
            }
            return BeeperMessagePage(
                items: [
                    message(
                        id: "rebase-outside-overlap",
                        sortKey: "rebase-outside-overlap",
                        timestamp: "2026-07-10T10:00:00.000Z"
                    ),
                ],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: nil
            )

        case .explicitPrecedence:
            switch requests.count {
            case 1:
                return BeeperMessagePage(
                    items: [
                        message(id: "explicit-new", sortKey: "fallback-newest"),
                        message(id: "explicit-old", sortKey: "fallback-oldest"),
                    ],
                    hasMore: true,
                    oldestCursor: "explicit-oldest",
                    newestCursor: "explicit-newest"
                )
            case 2:
                return BeeperMessagePage(
                    items: [message(id: "explicit-older", sortKey: "fallback-older")],
                    hasMore: false,
                    oldestCursor: nil,
                    newestCursor: nil
                )
            default:
                throw BridgeFailure.unexpectedResponse
            }

        case .emptyRequiredCursor:
            return BeeperMessagePage(
                items: [message(id: "empty-sort-key", sortKey: "")],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: nil
            )

        case .overCapacityFallback:
            return BeeperMessagePage(
                items: [
                    message(
                        id: "over-capacity-fallback",
                        sortKey: String(repeating: "x", count: 4_097)
                    ),
                ],
                hasMore: false,
                oldestCursor: nil,
                newestCursor: nil
            )

        case .exactByteCycle:
            let sortKey = switch requests.count {
            case 1: composedCursor
            case 2: decomposedCursor
            default: composedCursor
            }
            return BeeperMessagePage(
                items: [message(id: "cycle-\(requests.count)", sortKey: sortKey)],
                hasMore: true,
                oldestCursor: nil,
                newestCursor: nil
            )
        }
    }

    private func seedPage() -> BeeperMessagePage {
        BeeperMessagePage(
            items: [message(id: "seed", sortKey: "seed-sort-key")],
            hasMore: false,
            oldestCursor: "seed-oldest",
            newestCursor: "seed-newest"
        )
    }

    private func emptyAfterPage(emptyCursors: Bool = false) -> BeeperMessagePage {
        BeeperMessagePage(
            items: [],
            hasMore: true,
            oldestCursor: emptyCursors ? "" : nil,
            newestCursor: emptyCursors ? "" : nil
        )
    }

    private func message(
        id: String,
        sortKey: String,
        timestamp: String = "2026-08-09T10:00:00.000Z"
    ) -> BeeperMessage {
        BeeperMessage(
            id: id,
            chatID: chatValue.id,
            accountID: account.accountID,
            senderID: "peer-compatibility",
            timestamp: timestamp,
            sortKey: sortKey,
            type: "TEXT",
            isSender: false,
            sendStatus: BeeperSendStatus(status: "SUCCESS")
        )
    }

    func messageRequests() -> [MessageRequest] { requests }
}

private actor ReconciliationBeeper: BeeperAPI {
    private let base = FixtureBeeper()
    private let anomalyPage: Int
    private let persistent: Bool
    private let includeHealthyChat: Bool
    private let deferredPeerID: String
    private let deferredChat: BeeperChat
    private var runs = 0
    private var requests: [MessageRequest] = []
    private var pageCalls: [Int: Int] = [:]

    init(
        anomalyPage: Int,
        persistent: Bool,
        includeHealthyChat: Bool = false,
        deferredPeerID: String = "peer-deferred"
    ) {
        self.anomalyPage = anomalyPage
        self.persistent = persistent
        self.includeHealthyChat = includeHealthyChat
        self.deferredPeerID = deferredPeerID
        deferredChat = BeeperChat(
            id: "chat-z-reconciliation", accountID: "route-1", type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "self-1", isSelf: true),
                    BeeperParticipant(id: deferredPeerID, isSelf: false),
                ], hasMore: false, total: 2
            )
        )
    }

    func accounts() async throws -> [BeeperAccount] {
        runs += 1
        pageCalls = [:]
        return try await base.accounts()
    }

    func searchDirectChats(
        accountID: String, activeAfter: Date, cursor: String?
    ) async throws -> BeeperChatPage {
        var chats = [deferredChat]
        if includeHealthyChat { chats.append(try await base.chat(id: "chat-1")) }
        return BeeperChatPage(items: chats, hasMore: false, oldestCursor: nil, newestCursor: nil)
    }

    func chat(id: String) async throws -> BeeperChat {
        if id == deferredChat.id { return deferredChat }
        return try await base.chat(id: id)
    }

    func messages(
        chatID: String, cursor: String?, direction: String?
    ) async throws -> BeeperMessagePage {
        if chatID != deferredChat.id {
            let healthy = try await base.chat(id: chatID)
            return BeeperMessagePage(
                items: [message(id: "healthy-\(runs)", chat: healthy, peerID: "peer-1")],
                hasMore: false, oldestCursor: "healthy-oldest", newestCursor: "healthy-newest"
            )
        }
        requests.append(MessageRequest(cursor: cursor, direction: direction))
        if runs == 1 {
            return BeeperMessagePage(
                items: [message(id: "seed", chat: deferredChat, peerID: deferredPeerID)],
                hasMore: false, oldestCursor: "seed-oldest", newestCursor: "seed-newest"
            )
        }
        if direction == "after" {
            return BeeperMessagePage(
                items: [message(id: "incremental-new", chat: deferredChat, peerID: deferredPeerID)],
                hasMore: false, oldestCursor: "incremental-oldest", newestCursor: "incremental-newest"
            )
        }
        let page: Int
        switch (cursor, direction) {
        case (nil, nil): page = 0
        case ("reconcile-1"?, "before"?): page = 1
        case ("reconcile-2"?, "before"?): page = 2
        default: throw BridgeFailure.unexpectedResponse
        }
        pageCalls[page, default: 0] += 1
        if runs == 2, page == anomalyPage, persistent || pageCalls[page] == 1 {
            let isRetry = pageCalls[page] == 2
            return BeeperMessagePage(
                items: [], hasMore: true,
                oldestCursor: isRetry && page == 0 ? "" : nil,
                newestCursor: isRetry && page > 0 ? "" : nil
            )
        }
        let id = page == 0 ? "incremental-new" : "reconciliation-\(page)"
        return BeeperMessagePage(
            items: [message(id: id, chat: deferredChat, peerID: deferredPeerID)],
            hasMore: page < 2,
            oldestCursor: "reconcile-\(page + 1)",
            newestCursor: "reconcile-newest"
        )
    }

    private func message(id: String, chat: BeeperChat, peerID: String) -> BeeperMessage {
        BeeperMessage(
            id: id, chatID: chat.id, accountID: chat.accountID, senderID: peerID,
            timestamp: "2026-08-09T10:00:00.000Z", sortKey: id,
            type: "TEXT", isSender: false
        )
    }

    func messageRequests() -> [MessageRequest] { requests }
}

private actor MixedInitialHistoryBeeper: BeeperAPI {
    private let healthy = FixtureBeeper()
    private let deferredChat: BeeperChat
    private let deferredPeerID: String
    private let deferAtContinuation: Bool
    private var deferredMessageCalls = 0

    init(
        deferredPeerID: String = "peer-deferred",
        deferAtContinuation: Bool = false
    ) {
        self.deferredPeerID = deferredPeerID
        self.deferAtContinuation = deferAtContinuation
        deferredChat = BeeperChat(
            id: "chat-z-deferred",
            accountID: "route-1",
            type: "single",
            participants: BeeperParticipants(
                items: [
                    BeeperParticipant(id: "self-1", isSelf: true),
                    BeeperParticipant(id: deferredPeerID, isSelf: false),
                ],
                hasMore: false,
                total: 2
            )
        )
    }

    func accounts() async throws -> [BeeperAccount] {
        try await healthy.accounts()
    }

    func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage {
        let page = try await healthy.searchDirectChats(
            accountID: accountID,
            activeAfter: activeAfter,
            cursor: cursor
        )
        return BeeperChatPage(
            items: page.items + [deferredChat],
            hasMore: page.hasMore,
            oldestCursor: page.oldestCursor,
            newestCursor: page.newestCursor
        )
    }

    func chat(id: String) async throws -> BeeperChat {
        if id == deferredChat.id { return deferredChat }
        return try await healthy.chat(id: id)
    }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        if chatID == deferredChat.id {
            deferredMessageCalls += 1
            if deferAtContinuation, cursor == nil, direction == nil {
                return BeeperMessagePage(
                    items: [BeeperMessage(
                        id: "deferred-continuation-newest",
                        chatID: deferredChat.id,
                        accountID: deferredChat.accountID,
                        senderID: deferredPeerID,
                        timestamp: "2026-08-09T10:00:00.000Z",
                        sortKey: "deferred-continuation-newest",
                        type: "TEXT",
                        isSender: false,
                        sendStatus: BeeperSendStatus(status: "SUCCESS")
                    )],
                    hasMore: true,
                    oldestCursor: "deferred-continuation",
                    newestCursor: "deferred-continuation-newest"
                )
            }
            guard (cursor == nil && direction == nil) ||
                    (deferAtContinuation &&
                        cursor == "deferred-continuation" && direction == "before")
            else { throw BridgeFailure.unexpectedResponse }
            return BeeperMessagePage(
                items: [], hasMore: true, oldestCursor: nil, newestCursor: nil
            )
        }
        return try await healthy.messages(
            chatID: chatID,
            cursor: cursor,
            direction: direction
        )
    }

    func deferredMessageCallCount() -> Int { deferredMessageCalls }
}

private actor PrivacyCanaryBeeper: BeeperAPI {
    private let account: BeeperAccount
    private let chatValue: BeeperChat
    private let messageValue: BeeperMessage
    private let forbiddenCanaries = [
        "TEXT-CANARY-7f3b",
        "DRAFT-CANARY-a912",
        "TRANSCRIPTION-CANARY-39cd",
        "ATTACHMENT-CANARY-cc41",
        "LINK-CANARY-b558",
        "REACTION-CANARY-90fe",
        "SEND-ERROR-CANARY-e204",
    ]

    init() throws {
        let decoder = JSONDecoder()
        account = try decoder.decode(BeeperAccount.self, from: Data("""
        {
          "accountID":"route-privacy","status":"connected",
          "bridge":{"id":"bridge-privacy","type":"telegram","provider":"cloud"},
          "user":{"id":"self-privacy","isSelf":true}
        }
        """.utf8))
        chatValue = try decoder.decode(BeeperChat.self, from: Data("""
        {
          "id":"chat-privacy","accountID":"route-privacy","type":"single",
          "participants":{"items":[
            {"id":"self-privacy","isSelf":true},
            {"id":"peer-privacy","isSelf":false,"username":"safe-peer"}
          ],"hasMore":false,"total":2},
          "title":"safe title",
          "draft":{"text":"DRAFT-CANARY-a912"}
        }
        """.utf8))
        messageValue = try decoder.decode(BeeperMessage.self, from: Data("""
        {
          "id":"message-privacy","chatID":"chat-privacy","accountID":"route-privacy",
          "senderID":"peer-privacy","timestamp":"2026-08-09T10:00:00.000Z",
          "sortKey":"privacy-sort-1","type":"TEXT","isSender":false,
          "text":"TEXT-CANARY-7f3b",
          "attachments":[{
            "fileName":"ATTACHMENT-CANARY-cc41",
            "transcription":"TRANSCRIPTION-CANARY-39cd"
          }],
          "links":[{"title":"LINK-CANARY-b558"}],
          "reactions":[{"key":"REACTION-CANARY-90fe"}],
          "sendStatus":{"status":"SUCCESS","error":"SEND-ERROR-CANARY-e204"}
        }
        """.utf8))
    }

    func accounts() async throws -> [BeeperAccount] { [account] }

    func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage {
        BeeperChatPage(
            items: [chatValue],
            hasMore: false,
            oldestCursor: nil,
            newestCursor: "privacy-chat-cursor"
        )
    }

    func chat(id: String) async throws -> BeeperChat { chatValue }

    func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        BeeperMessagePage(
            items: [messageValue],
            hasMore: false,
            oldestCursor: "privacy-oldest",
            newestCursor: "privacy-newest"
        )
    }

    func canaries() -> [String] { forbiddenCanaries }

    func projectedDTOBytes() throws -> [Data] {
        let encoder = JSONEncoder()
        return [
            try encoder.encode(account),
            try encoder.encode(chatValue),
            try encoder.encode(messageValue),
        ]
    }
}

private final class EngineStateKeyProvider: @unchecked Sendable, StateKeyProviding {
    private let lock = NSLock()
    private let generated: Data
    private var key: Data?
    private var initialized = false

    init(generated: Data) {
        self.generated = generated
    }

    func existingStateKey() throws -> Data? { lock.withLock { key } }

    func createStateKeyIfMissing() throws -> Data {
        lock.withLock {
            if let key { return key }
            key = generated
            return generated
        }
    }

    func replaceStateKey(with data: Data) throws {
        lock.withLock { key = data }
    }

    func hasStateInitializationWitness() throws -> Bool { lock.withLock { initialized } }
    func markStateInitialized() throws { lock.withLock { initialized = true } }
    func clearStateInitializationWitness() throws { lock.withLock { initialized = false } }
    func deleteStateKey() throws { lock.withLock { key = nil } }
}
