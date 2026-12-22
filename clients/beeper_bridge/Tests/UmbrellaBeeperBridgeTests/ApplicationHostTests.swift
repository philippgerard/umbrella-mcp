import Foundation
import XCTest
@testable import UmbrellaBeeperBridge

@MainActor
final class ApplicationHostTests: XCTestCase {
    private let origin = try! CRMOrigin(URL(string: "https://crm.example.test")!)
    private let consent = BridgeActivationConsent(
        loopbackSource: .acceptUnauthenticatedLoopbackSource,
        writerCoordination: .acceptActiveStandbyCoordination
    )

    func testFreshInstallRemainsDisabledAndDoesNotBuildEngine() async throws {
        let factory = HostFactory()
        let host = try BridgeApplicationHost(settings: HostSettings(), factory: factory)
        await host.start()
        let status = await host.status()
        XCTAssertEqual(status.phase, .unconfigured)
        XCTAssertFalse(status.enabled)
        let makeCount = await factory.makeCount()
        XCTAssertEqual(makeCount, 0)
    }

    func testActivationRequiresCompleteCredentialsAndExplicitConsent() async throws {
        let settings = HostSettings()
        let engine = HostEngine()
        let factory = HostFactory(engine: engine)
        let host = try BridgeApplicationHost(settings: settings, factory: factory)
        try await host.configureInitialDestination(origin.url.absoluteString)
        do {
            try await host.activate(consent: consent)
            XCTFail("activation accepted missing credentials")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .missingBeeperCredential)
        }
        try await host.saveCredentials(
            beeperToken: "beeper-token",
            crmToken: String(repeating: "A", count: 32)
        )
        try await host.activate(consent: consent)
        let activationCount = await engine.activationCount()
        let activeStatus = await host.status()
        XCTAssertEqual(activationCount, 1)
        XCTAssertTrue(activeStatus.enabled)
    }

    func testCredentialRotationQuiescesAndRequiresReenable() async throws {
        let settings = HostSettings()
        let engine = HostEngine()
        let factory = HostFactory(engine: engine)
        let host = try BridgeApplicationHost(settings: settings, factory: factory)
        try await host.configureInitialDestination(origin.url.absoluteString)
        try await host.saveCredentials(
            beeperToken: "old-beeper", crmToken: String(repeating: "B", count: 32)
        )
        try await host.activate(consent: consent)
        try await host.saveCredentials(
            beeperToken: "new-beeper", crmToken: String(repeating: "C", count: 32)
        )
        let deactivationCount = await engine.deactivationCount()
        let disabledStatus = await host.status()
        let savedToken = await settings.currentBeeperToken()
        XCTAssertGreaterThanOrEqual(deactivationCount, 1)
        XCTAssertFalse(disabledStatus.enabled)
        XCTAssertEqual(savedToken, "new-beeper")
    }

    func testDestinationResetFailsClosedWithPendingOutbox() async throws {
        let factory = HostFactory(
            summary: BridgePersistedStateSummary(
                enabled: false,
                canonicalCRMOrigin: origin.url.absoluteString,
                configurationRevision: 4,
                destinationBinding: try BridgeIdentity.stateBinding(for: origin.url),
                pendingBatches: 1
            )
        )
        let host = try BridgeApplicationHost(settings: HostSettings(), factory: factory)
        do {
            try await host.resetAndChangeDestination(
                "https://new.example.test",
                confirmation: .resetAllLocalStateAndChangeDestination
            )
            XCTFail("reset discarded a pending exact-byte outbox")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }
        let resetCount = await factory.resetCount()
        let finalSummary = await factory.stateSummary()
        XCTAssertEqual(resetCount, 0)
        XCTAssertEqual(finalSummary.canonicalCRMOrigin, origin.url.absoluteString)
    }

    func testDestinationResetWithKnownPendingOutboxPreservesEnabledRuntime() async throws {
        let engine = HostEngine()
        let scheduler = HostScheduler()
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "R", count: 32)
        )
        let factory = HostFactory(
            summary: BridgePersistedStateSummary(
                enabled: false,
                canonicalCRMOrigin: origin.url.absoluteString,
                configurationRevision: 4,
                destinationBinding: try BridgeIdentity.stateBinding(for: origin.url),
                pendingBatches: 1
            ),
            engine: engine
        )
        let host = try BridgeApplicationHost(
            settings: settings, factory: factory, scheduler: scheduler
        )
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .enabledIdle }
        let originalSyncCount = await engine.syncCount()
        let originalStopCount = await scheduler.stopCount()

        do {
            try await host.resetAndChangeDestination(
                "https://new.example.test",
                confirmation: .resetAllLocalStateAndChangeDestination
            )
            XCTFail("reset deactivated a bridge with a known pending outbox")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }

        let deactivationCount = await engine.deactivationCount()
        let stopCount = await scheduler.stopCount()
        XCTAssertEqual(deactivationCount, 0)
        XCTAssertEqual(stopCount, originalStopCount)
        let status = await host.status()
        XCTAssertTrue(status.enabled)
        XCTAssertEqual(status.phase, .enabledIdle)

        await host.trigger(.manual)
        await waitUntil { await engine.syncCount() == originalSyncCount + 1 }
    }

    func testDestinationResetPublishesDisabledStatusWhenPendingAppearsDuringQuiesce() async throws {
        let engine = HostEngine(blockDeactivation: true)
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "Q", count: 32)
        )
        let factory = HostFactory(
            summary: BridgePersistedStateSummary(
                enabled: false,
                canonicalCRMOrigin: origin.url.absoluteString,
                configurationRevision: 4,
                destinationBinding: try BridgeIdentity.stateBinding(for: origin.url),
                pendingBatches: 0
            ),
            engine: engine
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .enabledIdle }

        let reset = Task {
            try await host.resetAndChangeDestination(
                "https://new.example.test",
                confirmation: .resetAllLocalStateAndChangeDestination
            )
        }
        await engine.waitForDeactivationStart()
        await factory.setPendingBatches(1)
        await engine.releaseDeactivation()

        do {
            try await reset.value
            XCTFail("reset discarded a batch that appeared while quiescing")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }

        let status = await host.status()
        XCTAssertFalse(status.enabled)
        XCTAssertEqual(status.phase, .disabled)
        XCTAssertEqual(status.pendingBatches, 1)
        let resetCount = await factory.resetCount()
        XCTAssertEqual(resetCount, 0)
    }

    func testRepeatedTriggersCoalesceToOneFollowupRun() async throws {
        let engine = HostEngine(blockFirstRun: true)
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "D", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { await engine.syncCount() == 1 }
        await host.trigger(.wake)
        await host.trigger(.networkAvailable)
        await host.trigger(.manual)
        await engine.releaseFirstRun()
        await waitUntil { await engine.syncCount() == 2 }
        let syncCount = await engine.syncCount()
        XCTAssertEqual(syncCount, 2)
    }

    func testStandbyHeartbeatPollsIndependentlyAndTriggersSyncAfterTakeover() async throws {
        let engine = HostEngine(leaseStates: [
            BridgeWriterLeaseState(status: .standby, epoch: 4, renewAfterSeconds: 75),
            BridgeWriterLeaseState(status: .active, epoch: 5, renewAfterSeconds: 75),
            BridgeWriterLeaseState(status: .active, epoch: 5, renewAfterSeconds: 75),
        ])
        let scheduler = HostScheduler()
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "H", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings,
            factory: factory,
            scheduler: scheduler
        )
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .standby }
        let firstDelay = await scheduler.leaseDelay()
        let initialSyncCount = await engine.syncCount()
        XCTAssertEqual(firstDelay, 75)
        XCTAssertEqual(initialSyncCount, 0)

        await scheduler.fireLeaseMaintenance()
        await waitUntil { await engine.syncCount() == 1 }
        await waitUntil { (await host.status()).phase == .enabledIdle }
        let leaseSchedules = await scheduler.leaseScheduleCount()
        XCTAssertGreaterThanOrEqual(leaseSchedules, 2)
    }

    func testStandbyHeartbeatErrorStillTriggersCatchUpWhenNextPollTakesOwnership() async throws {
        let engine = HostEngine(
            leaseStates: [
                BridgeWriterLeaseState(status: .standby, epoch: 4, renewAfterSeconds: 75),
                BridgeWriterLeaseState(
                    status: .active,
                    epoch: 5,
                    renewAfterSeconds: 75,
                    ownershipChanged: true
                ),
                BridgeWriterLeaseState(status: .active, epoch: 5, renewAfterSeconds: 75),
            ],
            leaseFailureCalls: [2: .retryable(retryAfterSeconds: 60)]
        )
        let scheduler = HostScheduler()
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "I", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings,
            factory: factory,
            scheduler: scheduler
        )
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .standby }

        await scheduler.fireLeaseMaintenance()
        await waitUntil { (await host.status()).phase == .waitingRetry }
        let syncCountAfterError = await engine.syncCount()
        XCTAssertEqual(syncCountAfterError, 0)

        await scheduler.fireLeaseMaintenance()
        await engine.waitForSyncCount(1)
        await waitUntil { (await host.status()).phase == .enabledIdle }
    }

    func testStandbyHeartbeatCancelsActiveCrawlBeforeAnyFurtherSourceRead() async throws {
        let engine = CancellableCrawlEngine()
        let scheduler = HostScheduler()
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "J", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings,
            factory: factory,
            scheduler: scheduler
        )
        await host.start()
        try await host.activate(consent: consent)
        await engine.waitForCrawlStart()

        await scheduler.fireLeaseMaintenance()
        await waitUntil { await engine.cancellationCount() == 1 }
        await waitUntil { (await host.status()).phase == .standby }

        let reads = await engine.sourceReadCount()
        XCTAssertEqual(reads, 1)
    }

    func testLaunchPreferenceFailsClosedWhileSyncIsRunning() async throws {
        let engine = HostEngine(blockFirstRun: true)
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "L", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { await engine.syncCount() == 1 }

        do {
            try await host.recordLaunchAtLoginDesired(true)
            XCTFail("launch preference mutated during an active sync")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .mustDisable)
        }
        let writeCount = await factory.launchPreferenceWriteCount()
        let finalSummary = await factory.stateSummary()
        XCTAssertEqual(writeCount, 0)
        XCTAssertFalse(finalSummary.launchAtLoginDesired)
        await engine.releaseFirstRun()
    }

    func testLaunchPreferenceWriteSerializesAndCoalescesRuntimeTriggers() async throws {
        let engine = HostEngine()
        let scheduler = HostScheduler()
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "W", count: 32)
        )
        let factory = HostFactory(engine: engine, blockNextLaunchPreferenceWrite: true)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings, factory: factory, scheduler: scheduler
        )
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .enabledIdle }
        let originalSyncCount = await engine.syncCount()

        let preferenceWrite = Task {
            try await host.recordLaunchAtLoginDesired(true)
        }
        await factory.waitForLaunchPreferenceWriteStart()
        let leaseCancellations = await scheduler.leaseCancellationCount()
        XCTAssertGreaterThanOrEqual(leaseCancellations, 1)

        await host.trigger(.wake)
        await host.trigger(.networkAvailable)
        await host.trigger(.manual)
        let syncCountWhileWriting = await engine.syncCount()
        let statusWhileWriting = await host.status()
        XCTAssertEqual(syncCountWhileWriting, originalSyncCount)
        XCTAssertEqual(statusWhileWriting.phase, .enabledIdle)

        do {
            try await host.resetAndChangeDestination(
                "https://new.example.test",
                confirmation: .resetAllLocalStateAndChangeDestination
            )
            XCTFail("destination reset overlapped a durable launch-preference write")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .mustDisable)
        }

        await factory.releaseLaunchPreferenceWrite()
        try await preferenceWrite.value
        await waitUntil { await engine.syncCount() == originalSyncCount + 1 }
        let finalSyncCount = await engine.syncCount()
        let finalSummary = await factory.stateSummary()
        XCTAssertEqual(finalSyncCount, originalSyncCount + 1)
        XCTAssertTrue(finalSummary.launchAtLoginDesired)
    }

    func testUnauthorizedStopsPeriodicSchedulingAndSanitizesStatus() async throws {
        let engine = HostEngine(failure: .unauthorized)
        let scheduler = HostScheduler()
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "E", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings, factory: factory, scheduler: scheduler
        )
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .attention }
        let status = await host.status()
        XCTAssertEqual(status.lastErrorCode, "unauthorized")
        let stopCount = await scheduler.stopCount()
        let retryCount = await scheduler.retryCount()
        XCTAssertGreaterThanOrEqual(stopCount, 1)
        XCTAssertEqual(retryCount, 0)

        await host.trigger(.wake)
        await host.trigger(.networkAvailable)
        await host.trigger(.periodic)
        await host.trigger(.retry)
        for _ in 0 ..< 10 { await Task.yield() }
        let suspendedSyncCount = await engine.syncCount()
        XCTAssertEqual(suspendedSyncCount, 1)

        await host.trigger(.manual)
        await waitUntil { await engine.syncCount() == 2 }
        let restartedPeriodicCount = await scheduler.periodicCount()
        XCTAssertGreaterThanOrEqual(restartedPeriodicCount, 2)
    }

    func testSourceCrawlFailurePublishesOnlyStaticStatusCode() async throws {
        let engine = HostEngine(failure: .messagePageCapacity)
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "S", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)

        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .attention }

        let status = await host.status()
        XCTAssertEqual(status.lastErrorCode, "message_page_capacity")
        XCTAssertEqual(status.accounts, 0)
        XCTAssertEqual(status.indexedMessages, 0)
    }

    func testDeferredMessageHistoryRemainsActiveAndKeepsScheduling() async throws {
        let engine = HostEngine(deferredChats: 2)
        let scheduler = HostScheduler()
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "T", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings, factory: factory, scheduler: scheduler
        )

        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .enabledIdle }

        let status = await host.status()
        XCTAssertEqual(status.deferredChats, 2)
        XCTAssertEqual(status.lastErrorCode, "message_history_deferred")
        XCTAssertNotNil(status.lastSuccessfulSyncAt)
        let stopCount = await scheduler.stopCount()
        XCTAssertEqual(stopCount, 0)

        let syncCount = await engine.syncCount()
        await engine.setDeferredChats(0)
        await host.trigger(.manual)
        await waitUntil {
            let status = await host.status()
            return await engine.syncCount() == syncCount + 1 &&
                status.phase == .enabledIdle &&
                status.deferredChats == 0
        }

        let recoveredStatus = await host.status()
        XCTAssertEqual(recoveredStatus.deferredChats, 0)
        XCTAssertNil(recoveredStatus.lastErrorCode)
    }

    func testDeferredMessageHistoryClearsAtomicallyOnStandby() async throws {
        let engine = HostEngine(deferredChats: 2)
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "T", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings, factory: factory, scheduler: HostScheduler()
        )
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).deferredChats == 2 }
        await engine.enqueueLeaseState(BridgeWriterLeaseState(
            status: .standby,
            epoch: 1,
            renewAfterSeconds: 75
        ))

        await host.trigger(.manual)
        await waitUntil { (await host.status()).phase == .standby }

        let status = await host.status()
        XCTAssertEqual(status.deferredChats, 0)
        XCTAssertNil(status.lastErrorCode)
    }

    func testDeferredMessageHistoryClearsAtomicallyOnHardFailure() async throws {
        let engine = HostEngine(deferredChats: 2)
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "T", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings, factory: factory, scheduler: HostScheduler()
        )
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).deferredChats == 2 }
        await engine.setFailure(.unauthorized)

        await host.trigger(.manual)
        await waitUntil { (await host.status()).phase == .attention }

        let status = await host.status()
        XCTAssertEqual(status.deferredChats, 0)
        XCTAssertEqual(status.lastErrorCode, BridgeFailure.unauthorized.code)
    }

    func testDeferredMessageHistoryClearsAtomicallyWhenDisabled() async throws {
        let engine = HostEngine(deferredChats: 2)
        let settings = HostSettings(
            beeperToken: "beeper-token", crmToken: String(repeating: "T", count: 32)
        )
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(
            settings: settings, factory: factory, scheduler: HostScheduler()
        )
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).deferredChats == 2 }

        try await host.disable()

        let status = await host.status()
        XCTAssertEqual(status.phase, .disabled)
        XCTAssertEqual(status.deferredChats, 0)
        XCTAssertNil(status.lastErrorCode)
    }

    func testCredentialValidationNamesTheRejectedFieldBeforeAnyWrite() async throws {
        let settings = HostSettings()
        let host = try BridgeApplicationHost(settings: settings, factory: HostFactory())
        do {
            try await host.saveCredentials(
                beeperToken: "token\n", crmToken: String(repeating: "A", count: 32)
            )
            XCTFail("non-printable Beeper token accepted")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .invalidBeeperCredential)
        }
        var writeCount = await settings.credentialWriteCount()
        XCTAssertEqual(writeCount, 0)

        do {
            try await host.saveCredentials(
                beeperToken: "token", crmToken: String(repeating: "A", count: 31)
            )
            XCTFail("short CRM token accepted")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .invalidCRMCredential)
        }
        writeCount = await settings.credentialWriteCount()
        XCTAssertEqual(writeCount, 0)

        do {
            try await host.saveCredentials(
                beeperToken: "token", crmToken: String(repeating: "A", count: 31) + "!"
            )
            XCTFail("non-RFC6750 CRM token accepted")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .invalidCRMCredential)
        }
        writeCount = await settings.credentialWriteCount()
        XCTAssertEqual(writeCount, 0)

        do {
            try await host.saveCredentials(
                beeperToken: "token", crmToken: String(repeating: "A", count: 32) + "\n"
            )
            XCTFail("CRM token with a trailing newline accepted")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .invalidCRMCredential)
        }
        writeCount = await settings.credentialWriteCount()
        XCTAssertEqual(writeCount, 0)
    }

    func testCredentialSaveRollsBackBothValuesWhenSecondWriteFails() async throws {
        let originalCRMToken = String(repeating: "O", count: 32)
        let settings = FaultingHostSettings(
            beeperToken: "original-beeper",
            crmToken: originalCRMToken,
            failure: .nextCRMWrite
        )
        let factory = HostFactory()
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)

        do {
            try await host.saveCredentials(
                beeperToken: "replacement-beeper",
                crmToken: String(repeating: "N", count: 32)
            )
            XCTFail("partial credential rotation was reported as successful")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .keychain(-2_5291))
        }

        let stored = await settings.credentials()
        XCTAssertEqual(stored.beeper, "original-beeper")
        XCTAssertEqual(stored.crm, originalCRMToken)
        let updatePending = await settings.isCredentialUpdatePending()
        XCTAssertFalse(updatePending)
        let status = await host.status()
        XCTAssertEqual(status.phase, .disabled)
        XCTAssertTrue(status.configured)
    }

    func testCredentialSaveRollsBackWhenExactReadbackCannotBeVerified() async throws {
        let originalCRMToken = String(repeating: "P", count: 32)
        let settings = FaultingHostSettings(
            beeperToken: "original-beeper",
            crmToken: originalCRMToken,
            failure: .corruptNextCRMReadback
        )
        let factory = HostFactory()
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)

        do {
            try await host.saveCredentials(
                beeperToken: "replacement-beeper",
                crmToken: String(repeating: "Q", count: 32)
            )
            XCTFail("unverified credential rotation was reported as successful")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .credentialSaveVerificationFailed)
        }

        let stored = await settings.credentials()
        XCTAssertEqual(stored.beeper, "original-beeper")
        XCTAssertEqual(stored.crm, originalCRMToken)
        let updatePending = await settings.isCredentialUpdatePending()
        XCTAssertFalse(updatePending)
    }

    func testCredentialRollbackFailureLeavesHostDisabledAndAttentionRequired() async throws {
        let settings = FaultingHostSettings(
            beeperToken: "original-beeper",
            crmToken: String(repeating: "R", count: 32),
            failure: .crmWriteThenBeeperRollback
        )
        let factory = HostFactory()
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)

        do {
            try await host.saveCredentials(
                beeperToken: "replacement-beeper",
                crmToken: String(repeating: "S", count: 32)
            )
            XCTFail("failed credential rollback was reported as successful")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .credentialRollbackFailed)
        }

        let status = await host.status()
        XCTAssertFalse(status.enabled)
        XCTAssertFalse(status.configured)
        XCTAssertEqual(status.phase, .attention)
        XCTAssertEqual(status.lastErrorCode, BridgeHostError.credentialRollbackFailed.code)
        let updatePending = await settings.isCredentialUpdatePending()
        XCTAssertTrue(updatePending)
    }

    func testCredentialSaveKeepsRecoveryWitnessWhenDeactivationFails() async throws {
        let settings = HostSettings(
            beeperToken: "original-beeper",
            crmToken: String(repeating: "D", count: 32)
        )
        let engine = HostEngine(failDeactivationOnce: true)
        let factory = HostFactory(engine: engine)
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)
        await host.start()
        try await host.activate(consent: consent)
        await waitUntil { (await host.status()).phase == .enabledIdle }

        do {
            try await host.saveCredentials(
                beeperToken: "replacement-beeper",
                crmToken: String(repeating: "E", count: 32)
            )
            XCTFail("failed deactivation cleared the credential recovery witness")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .credentialRollbackFailed)
        }

        let updatePending = await settings.isCredentialUpdatePending()
        XCTAssertTrue(updatePending)
        let status = await host.status()
        XCTAssertEqual(status.phase, .attention)
        XCTAssertFalse(status.enabled)
        XCTAssertFalse(status.configured)
        XCTAssertEqual(status.lastErrorCode, BridgeHostError.credentialRollbackFailed.code)

        let restartedHost = try BridgeApplicationHost(settings: settings, factory: factory)
        await restartedHost.start()
        let restartedStatus = await restartedHost.status()
        XCTAssertEqual(restartedStatus.phase, .attention)
        XCTAssertFalse(restartedStatus.enabled)
        XCTAssertFalse(restartedStatus.configured)
        XCTAssertEqual(
            restartedStatus.lastErrorCode,
            BridgeHostError.credentialRecoveryRequired.code
        )
    }

    func testInterruptedCredentialUpdateBlocksRestartUntilOwnerReplacesThePair() async throws {
        let settings = HostSettings(
            beeperToken: "possibly-new-beeper",
            crmToken: String(repeating: "T", count: 32),
            credentialUpdatePending: true
        )
        let factory = HostFactory()
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let interruptedHost = try BridgeApplicationHost(settings: settings, factory: factory)

        await interruptedHost.start()
        let interruptedStatus = await interruptedHost.status()
        XCTAssertEqual(interruptedStatus.phase, .attention)
        XCTAssertFalse(interruptedStatus.configured)
        XCTAssertEqual(
            interruptedStatus.lastErrorCode,
            BridgeHostError.credentialRecoveryRequired.code
        )
        let makeCount = await factory.makeCount()
        XCTAssertEqual(makeCount, 0)

        do {
            try await interruptedHost.activate(consent: consent)
            XCTFail("activation accepted an interrupted credential pair")
        } catch {
            XCTAssertEqual(error as? BridgeHostError, .credentialRecoveryRequired)
        }

        try await interruptedHost.saveCredentials(
            beeperToken: "verified-beeper",
            crmToken: String(repeating: "U", count: 32)
        )
        let updatePending = await settings.isCredentialUpdatePending()
        XCTAssertFalse(updatePending)
        let repairedStatus = await interruptedHost.status()
        XCTAssertEqual(repairedStatus.phase, .disabled)
        XCTAssertTrue(repairedStatus.configured)

        let restartedHost = try BridgeApplicationHost(settings: settings, factory: factory)
        await restartedHost.start()
        let restartedStatus = await restartedHost.status()
        XCTAssertEqual(restartedStatus.phase, .disabled)
        XCTAssertTrue(restartedStatus.configured)
    }

    func testFailedRecoverySaveKeepsWitnessAndBlocksRestart() async throws {
        let settings = FaultingHostSettings(
            beeperToken: "unverified-beeper",
            crmToken: String(repeating: "W", count: 32),
            failure: .nextCRMWrite,
            credentialUpdatePending: true
        )
        let factory = HostFactory()
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)

        do {
            try await host.saveCredentials(
                beeperToken: "replacement-beeper",
                crmToken: String(repeating: "Y", count: 32)
            )
            XCTFail("failed recovery cleared the durable witness")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .keychain(-2_5291))
        }

        let updatePending = await settings.isCredentialUpdatePending()
        XCTAssertTrue(updatePending)
        let status = await host.status()
        XCTAssertEqual(status.phase, .attention)
        XCTAssertFalse(status.configured)
        XCTAssertEqual(status.lastErrorCode, BridgeHostError.credentialRecoveryRequired.code)

        let restartedHost = try BridgeApplicationHost(settings: settings, factory: factory)
        await restartedHost.start()
        let restartedStatus = await restartedHost.status()
        XCTAssertEqual(
            restartedStatus.lastErrorCode,
            BridgeHostError.credentialRecoveryRequired.code
        )
        XCTAssertFalse(restartedStatus.configured)
    }

    func testClearCredentialsResolvesInterruptedUpdateWithoutActivating() async throws {
        let settings = HostSettings(
            beeperToken: "possibly-new-beeper",
            crmToken: String(repeating: "V", count: 32),
            credentialUpdatePending: true
        )
        let factory = HostFactory()
        await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        let host = try BridgeApplicationHost(settings: settings, factory: factory)
        await host.start()

        try await host.clearCredentials()

        let updatePending = await settings.isCredentialUpdatePending()
        let storedBeeperToken = await settings.currentBeeperToken()
        let storedCRMToken = await settings.currentCRMToken()
        XCTAssertFalse(updatePending)
        XCTAssertNil(storedBeeperToken)
        XCTAssertNil(storedCRMToken)
        let status = await host.status()
        XCTAssertEqual(status.phase, .unconfigured)
        XCTAssertFalse(status.enabled)
    }

    func testStatusRevisionIsMonotonicForDelayedPublishers() async throws {
        let publisher = DelayedStatusPublisher()
        let host = try BridgeApplicationHost(
            settings: HostSettings(), factory: HostFactory(), publisher: publisher
        )
        await host.start()
        try? await host.disable()
        await waitUntil { await publisher.count() >= 2 }
        let revisions = await publisher.revisions()
        XCTAssertEqual(Set(revisions).count, revisions.count)
        let finalStatus = await host.status()
        XCTAssertEqual(revisions.max(), finalStatus.revision)
    }

    private func waitUntil(
        _ condition: @escaping @Sendable () async -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0 ..< 1_000 {
            if await condition() { return }
            await Task.yield()
        }
        XCTFail("condition not reached", file: file, line: line)
    }
}

private actor HostSettings: BridgeSettingsStoring {
    private var storedBeeperToken: String?
    private var storedCRMToken: String?
    private var writes = 0
    private var updatePending: Bool
    init(
        beeperToken: String? = nil,
        crmToken: String? = nil,
        credentialUpdatePending: Bool = false
    ) {
        storedBeeperToken = beeperToken
        storedCRMToken = crmToken
        updatePending = credentialUpdatePending
    }
    func beeperToken() -> String? { storedBeeperToken }
    func crmToken() -> String? { storedCRMToken }
    func setBeeperToken(_ value: String) { storedBeeperToken = value; writes += 1 }
    func setCRMToken(_ value: String) { storedCRMToken = value; writes += 1 }
    func clearBeeperToken() { storedBeeperToken = nil }
    func clearCRMToken() { storedCRMToken = nil }
    func currentBeeperToken() -> String? { storedBeeperToken }
    func currentCRMToken() -> String? { storedCRMToken }
    func credentialWriteCount() -> Int { writes }
    func credentialUpdatePending() -> Bool { updatePending }
    func markCredentialUpdatePending() { updatePending = true }
    func clearCredentialUpdatePending() { updatePending = false }
    func isCredentialUpdatePending() -> Bool { updatePending }
}

private actor FaultingHostSettings: BridgeSettingsStoring {
    enum Failure: Equatable {
        case nextCRMWrite
        case corruptNextCRMReadback
        case crmWriteThenBeeperRollback
    }

    private var storedBeeperToken: String?
    private var storedCRMToken: String?
    private var failure: Failure?
    private var beeperWriteCount = 0
    private var corruptCRMReadback = false
    private var updatePending = false
    private let failBeeperRollback: Bool

    init(
        beeperToken: String?,
        crmToken: String?,
        failure: Failure,
        credentialUpdatePending: Bool = false
    ) {
        storedBeeperToken = beeperToken
        storedCRMToken = crmToken
        self.failure = failure
        failBeeperRollback = failure == .crmWriteThenBeeperRollback
        updatePending = credentialUpdatePending
    }

    func beeperToken() -> String? { storedBeeperToken }
    func crmToken() -> String? {
        if corruptCRMReadback {
            corruptCRMReadback = false
            return String(repeating: "X", count: 32)
        }
        return storedCRMToken
    }

    func setBeeperToken(_ value: String) throws {
        beeperWriteCount += 1
        if failBeeperRollback, beeperWriteCount == 2 {
            throw BridgeFailure.keychain(-2_5291)
        }
        storedBeeperToken = value
    }

    func setCRMToken(_ value: String) throws {
        switch failure {
        case .nextCRMWrite, .crmWriteThenBeeperRollback:
            failure = nil
            throw BridgeFailure.keychain(-2_5291)
        case .corruptNextCRMReadback:
            failure = nil
            storedCRMToken = value
            corruptCRMReadback = true
        case nil:
            storedCRMToken = value
        }
    }

    func clearBeeperToken() { storedBeeperToken = nil }
    func clearCRMToken() { storedCRMToken = nil }
    func credentialUpdatePending() -> Bool { updatePending }
    func markCredentialUpdatePending() { updatePending = true }
    func clearCredentialUpdatePending() { updatePending = false }
    func isCredentialUpdatePending() -> Bool { updatePending }
    func credentials() -> (beeper: String?, crm: String?) {
        (storedBeeperToken, storedCRMToken)
    }
}

private actor CancellableCrawlEngine: BridgeEngineRunning {
    private var enabled = false
    private var leaseCall = 0
    private var reads = 0
    private var cancellations = 0
    private var crawlStarted = false
    private var crawlStartWaiters: [CheckedContinuation<Void, Never>] = []

    func activate(consent: BridgeActivationConsent) {
        _ = consent
        enabled = true
    }

    func deactivate() { enabled = false }

    func status() -> BridgeLocalStatus {
        BridgeLocalStatus(
            enabled: enabled,
            accounts: 0,
            pendingBatches: 0,
            indexedMessages: 0,
            activityDays: 0
        )
    }

    func prepareForSynchronization() {}

    func synchronize(now: Date) async throws -> BridgeSyncReport {
        _ = now
        reads += 1
        crawlStarted = true
        let waiters = crawlStartWaiters
        crawlStartWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
        do {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        } catch {
            cancellations += 1
            throw error
        }
        reads += 1
        return BridgeSyncReport()
    }

    func maintainWriterLease(now: Date) -> BridgeWriterLeaseState {
        _ = now
        leaseCall += 1
        if leaseCall == 1 {
            return BridgeWriterLeaseState(status: .active, epoch: 1, renewAfterSeconds: 75)
        }
        return BridgeWriterLeaseState(status: .standby, epoch: 2, renewAfterSeconds: 75)
    }

    func releaseWriterLease() {}

    func waitForCrawlStart() async {
        guard !crawlStarted else { return }
        await withCheckedContinuation { crawlStartWaiters.append($0) }
    }

    func sourceReadCount() -> Int { reads }
    func cancellationCount() -> Int { cancellations }
}

private actor HostEngine: BridgeEngineRunning {
    enum Failure { case none, unauthorized, messagePageCapacity }
    private var enabled = false
    private var activations = 0
    private var deactivations = 0
    private var syncs = 0
    private var firstRunContinuation: CheckedContinuation<Void, Never>?
    private var deactivationContinuation: CheckedContinuation<Void, Never>?
    private var deactivationStarted = false
    private var deactivationStartWaiters: [CheckedContinuation<Void, Never>] = []
    private let blockFirstRun: Bool
    private let blockDeactivation: Bool
    private var failDeactivationOnce: Bool
    private var failure: Failure
    private var deferredChats: Int
    private var syncWaiters: [(
        target: Int,
        continuation: CheckedContinuation<Void, Never>
    )] = []
    private var leaseStates: [BridgeWriterLeaseState]
    private let leaseFailureCalls: [Int: BridgeFailure]
    private var leaseCalls = 0
    private var releases = 0

    init(
        blockFirstRun: Bool = false,
        blockDeactivation: Bool = false,
        failDeactivationOnce: Bool = false,
        failure: Failure = .none,
        deferredChats: Int = 0,
        leaseStates: [BridgeWriterLeaseState] = [],
        leaseFailureCalls: [Int: BridgeFailure] = [:]
    ) {
        self.blockFirstRun = blockFirstRun
        self.blockDeactivation = blockDeactivation
        self.failDeactivationOnce = failDeactivationOnce
        self.failure = failure
        self.deferredChats = deferredChats
        self.leaseStates = leaseStates
        self.leaseFailureCalls = leaseFailureCalls
    }
    func activate(consent: BridgeActivationConsent) { _ = consent; enabled = true; activations += 1 }
    func deactivate() async throws {
        deactivations += 1
        if failDeactivationOnce {
            failDeactivationOnce = false
            throw BridgeFailure.invalidState
        }
        deactivationStarted = true
        let waiters = deactivationStartWaiters
        deactivationStartWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
        if blockDeactivation {
            await withCheckedContinuation { deactivationContinuation = $0 }
        }
        enabled = false
    }
    func status() -> BridgeLocalStatus {
        BridgeLocalStatus(
            enabled: enabled, accounts: 0, pendingBatches: 0, indexedMessages: 0, activityDays: 0
        )
    }
    func prepareForSynchronization() {}
    func synchronize(now: Date) async throws -> BridgeSyncReport {
        _ = now
        syncs += 1
        let readyWaiters = syncWaiters.filter { $0.target <= syncs }
        syncWaiters.removeAll { $0.target <= syncs }
        for waiter in readyWaiters { waiter.continuation.resume() }
        if blockFirstRun, syncs == 1 {
            await withCheckedContinuation { firstRunContinuation = $0 }
        }
        switch failure {
        case .none: break
        case .unauthorized: throw BridgeFailure.unauthorized
        case .messagePageCapacity:
            throw BridgeFailure.sourceCrawl(.messagePageCapacity)
        }
        var report = BridgeSyncReport()
        report.deferredChats = deferredChats
        return report
    }
    func maintainWriterLease(now: Date) throws -> BridgeWriterLeaseState {
        _ = now
        leaseCalls += 1
        if let failure = leaseFailureCalls[leaseCalls] { throw failure }
        guard !leaseStates.isEmpty else {
            return BridgeWriterLeaseState(status: .active, epoch: 1, renewAfterSeconds: 75)
        }
        return leaseStates.removeFirst()
    }
    func releaseWriterLease() { releases += 1 }
    func releaseFirstRun() { firstRunContinuation?.resume(); firstRunContinuation = nil }
    func releaseDeactivation() {
        deactivationContinuation?.resume()
        deactivationContinuation = nil
    }
    func waitForDeactivationStart() async {
        guard !deactivationStarted else { return }
        await withCheckedContinuation { deactivationStartWaiters.append($0) }
    }
    func activationCount() -> Int { activations }
    func deactivationCount() -> Int { deactivations }
    func syncCount() -> Int { syncs }
    func waitForSyncCount(_ target: Int) async {
        guard syncs < target else { return }
        await withCheckedContinuation { continuation in
            syncWaiters.append((target, continuation))
        }
    }
    func setDeferredChats(_ value: Int) { deferredChats = value }
    func setFailure(_ value: Failure) { failure = value }
    func enqueueLeaseState(_ value: BridgeWriterLeaseState) { leaseStates.append(value) }
    func releaseCount() -> Int { releases }
}

private actor HostFactory: BridgeEngineConstructing {
    private var summary: BridgePersistedStateSummary
    private let engine: any BridgeEngineRunning
    private var makes = 0
    private var resets = 0
    private var launchPreferenceWrites = 0
    private var blockNextLaunchPreferenceWrite: Bool
    private var launchPreferenceWriteContinuation: CheckedContinuation<Void, Never>?
    private var launchPreferenceWriteDidStart = false
    private var launchPreferenceWriteStartWaiters: [CheckedContinuation<Void, Never>] = []
    init(
        summary: BridgePersistedStateSummary = BridgePersistedStateSummary(
            enabled: false, destinationBinding: nil, pendingBatches: 0
        ),
        engine: any BridgeEngineRunning = HostEngine(),
        blockNextLaunchPreferenceWrite: Bool = false
    ) {
        self.summary = summary
        self.engine = engine
        self.blockNextLaunchPreferenceWrite = blockNextLaunchPreferenceWrite
    }
    func assertExclusiveAccess() {}
    func makeEngine(configuration: BridgeEngineConfiguration) -> any BridgeEngineRunning {
        _ = configuration
        makes += 1
        return engine
    }
    func stateSummary() -> BridgePersistedStateSummary { summary }
    func configureOrigin(
        _ origin: CRMOrigin,
        revision: Int,
        launchAtLoginDesired: Bool,
        requiresSequenceRecovery: Bool
    ) {
        _ = requiresSequenceRecovery
        summary = BridgePersistedStateSummary(
            enabled: false,
            canonicalCRMOrigin: origin.url.absoluteString,
            configurationRevision: revision,
            launchAtLoginDesired: launchAtLoginDesired,
            destinationBinding: try? BridgeIdentity.stateBinding(for: origin.url),
            pendingBatches: summary.pendingBatches
        )
    }
    func setLaunchAtLoginDesired(_ desired: Bool) async {
        launchPreferenceWrites += 1
        if blockNextLaunchPreferenceWrite {
            blockNextLaunchPreferenceWrite = false
            launchPreferenceWriteDidStart = true
            let waiters = launchPreferenceWriteStartWaiters
            launchPreferenceWriteStartWaiters.removeAll(keepingCapacity: false)
            for waiter in waiters { waiter.resume() }
            await withCheckedContinuation { launchPreferenceWriteContinuation = $0 }
        }
        summary = BridgePersistedStateSummary(
            enabled: summary.enabled,
            canonicalCRMOrigin: summary.canonicalCRMOrigin,
            configurationRevision: (summary.configurationRevision ?? 0) + 1,
            launchAtLoginDesired: desired,
            destinationBinding: summary.destinationBinding,
            pendingBatches: summary.pendingBatches
        )
    }
    func deactivatePersistedState() {
        summary = BridgePersistedStateSummary(
            enabled: false,
            canonicalCRMOrigin: summary.canonicalCRMOrigin,
            configurationRevision: summary.configurationRevision,
            launchAtLoginDesired: summary.launchAtLoginDesired,
            destinationBinding: summary.destinationBinding,
            pendingBatches: summary.pendingBatches
        )
    }
    func resetStateIfOutboxEmpty() throws -> StateResetResult {
        guard summary.pendingBatches == 0 else { throw BridgeFailure.invalidState }
        resets += 1
        summary = BridgePersistedStateSummary(enabled: false, destinationBinding: nil, pendingBatches: 0)
        return .rotatedKeyRequiresEngineRecreation
    }
    func makeCount() -> Int { makes }
    func resetCount() -> Int { resets }
    func launchPreferenceWriteCount() -> Int { launchPreferenceWrites }
    func waitForLaunchPreferenceWriteStart() async {
        guard !launchPreferenceWriteDidStart else { return }
        await withCheckedContinuation { launchPreferenceWriteStartWaiters.append($0) }
    }
    func releaseLaunchPreferenceWrite() {
        launchPreferenceWriteContinuation?.resume()
        launchPreferenceWriteContinuation = nil
    }
    func setPendingBatches(_ count: Int) {
        summary = BridgePersistedStateSummary(
            enabled: summary.enabled,
            canonicalCRMOrigin: summary.canonicalCRMOrigin,
            configurationRevision: summary.configurationRevision,
            launchAtLoginDesired: summary.launchAtLoginDesired,
            destinationBinding: summary.destinationBinding,
            pendingBatches: count
        )
    }
}

private actor HostScheduler: BridgeRuntimeScheduling {
    private var stops = 0
    private var retries = 0
    private var periodicStarts = 0
    private var leaseSchedules = 0
    private var leaseCancellations = 0
    private var scheduledLeaseDelay: TimeInterval?
    private var leaseOperation: (@Sendable () async -> Void)?
    func startPeriodic(every interval: TimeInterval, operation: @escaping @Sendable () async -> Void) {
        _ = interval; _ = operation; periodicStarts += 1
    }
    func scheduleRetry(after interval: TimeInterval, operation: @escaping @Sendable () async -> Void) {
        _ = interval; _ = operation; retries += 1
    }
    func cancelRetry() {}
    func scheduleLeaseMaintenance(
        after interval: TimeInterval,
        operation: @escaping @Sendable () async -> Void
    ) {
        leaseSchedules += 1
        scheduledLeaseDelay = interval
        leaseOperation = operation
    }
    func cancelLeaseMaintenance() {
        leaseCancellations += 1
        leaseOperation = nil
        scheduledLeaseDelay = nil
    }
    func stop() { stops += 1 }
    func stopCount() -> Int { stops }
    func retryCount() -> Int { retries }
    func periodicCount() -> Int { periodicStarts }
    func leaseScheduleCount() -> Int { leaseSchedules }
    func leaseCancellationCount() -> Int { leaseCancellations }
    func leaseDelay() -> TimeInterval? { scheduledLeaseDelay }
    func fireLeaseMaintenance() async {
        let operation = leaseOperation
        leaseOperation = nil
        await operation?()
    }
}

private actor DelayedStatusPublisher: BridgeStatusPublishing {
    private var values: [BridgeOwnerStatus] = []
    func publish(_ status: BridgeOwnerStatus) async {
        if status.revision == 1 { await Task.yield() }
        values.append(status)
    }
    func count() -> Int { values.count }
    func revisions() -> [UInt64] { values.map(\.revision) }
}
