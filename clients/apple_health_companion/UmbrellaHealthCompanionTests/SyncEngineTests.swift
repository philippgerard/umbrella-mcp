import XCTest
@testable import UmbrellaHealthCompanion

final class SyncEngineTests: XCTestCase {
    func testCaptureAtomicallyAdvancesCapturedCursorButNotAcknowledgedCursor() async throws {
        let initial = CompanionState.empty(installationID: fixedInstallationID)
        let store = MemoryStateStore(initial)
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )
        let engine = makeEngine(store: store, pages: [page], results: [])

        let outcome = await engine.capture(.heartRate)
        XCTAssertEqual(outcome, .staged(recordCount: 1, batchCount: 1))
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.discoveredRecordCount, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.serverConfirmedRecordCount, 0)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.knownOpenRecordCount, 1)
        XCTAssertFalse(state.lanes[.heartRate]?.importProgress?.catchUpComplete == true)
    }

    func testEmptySuccessfulReadDoesNotAdvanceAmbiguousAuthorizationCursor() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let page = CapturedPage(records: [], candidateAnchor: Data([9]), healthKitChangeCount: 0)
        let engine = makeEngine(store: store, pages: [page], results: [])

        let outcome = await engine.capture(.heartRate)
        let state = await store.snapshot()
        XCTAssertEqual(outcome, .caughtUp)
        XCTAssertNil(state.lanes[.heartRate]?.capturedAnchor)
        XCTAssertTrue(state.lanes[.heartRate]?.importProgress?.catchUpComplete == true)
    }

    func testDeletionNoticesAreNotInventedAsPositiveImportRecords() async throws {
        let deleted = DeletedRecord(
            uuid: UUID(uuidString: "49494949-4949-4949-8949-494949494949")!,
            objectKind: .quantity
        )
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let engine = makeEngine(
            store: store,
            pages: [CapturedPage(
                records: [.quantity(makeQuantityRecord()), .deleted(deleted)],
                candidateAnchor: Data([10]),
                healthKitChangeCount: 2
            )],
            results: [.accepted(makeReceipt(revision: 1, recordCount: 2))]
        )

        _ = await engine.capture(.heartRate)
        var status = await engine.status()
        XCTAssertEqual(status.discoveredRecordCount, 1)
        XCTAssertEqual(status.knownOpenRecordCount, 1)

        await engine.flush(.heartRate)
        status = await engine.status()
        XCTAssertEqual(status.discoveredRecordCount, 1)
        XCTAssertEqual(status.serverConfirmedRecordCount, 1)
        XCTAssertEqual(status.knownOpenRecordCount, 0)
        XCTAssertEqual(status.acceptedRecordCountSinceLaunch, 1)
    }

    func testCatchUpCompletesOnlyAfterEveryLaneReturnsNoChanges() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let engine = makeEngine(store: store, pages: [], results: [])

        for lane in SyncLane.allCases.dropLast() {
            let outcome = await engine.capture(lane)
            let status = await engine.status()
            XCTAssertEqual(outcome, .caughtUp)
            XCTAssertFalse(status.importCatchUpComplete)
        }

        let lastLane = try XCTUnwrap(SyncLane.allCases.last)
        let lastOutcome = await engine.capture(lastLane)
        XCTAssertEqual(lastOutcome, .caughtUp)
        let complete = await engine.status()
        XCTAssertTrue(complete.importProgressBaselineAvailable)
        XCTAssertTrue(complete.importCatchUpComplete)
        XCTAssertEqual(complete.determinateImportProgress, 1)
    }

    func testSynchronizeAllReturnsBlockedWhenAnActivationLoadFails() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = FailOnceStateStore(initial)
        let health = FakeHealthData(pages: [])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )
        await store.failOnce(afterSuccessfulLoads: 0)

        let outcome = await engine.synchronizeAll()

        XCTAssertEqual(outcome, .blocked)
        let state = await store.snapshot()
        let readCount = await health.readCount()
        XCTAssertFalse(state.lanes[.heartRate]?.importProgress?.catchUpComplete == true)
        XCTAssertEqual(readCount, SyncLane.allCases.count - 1)
    }

    func testStatusAggregatesDurableStartedAndCompletedLaneOpportunityUnits() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.lanes[.heartRate]?.importProgress?.discoveredRecordCount = 5
        initial.lanes[.heartRate]?.importProgress?.knownOpenRecordCount = 5
        initial.lanes[.bodyMass]?.importProgress?.catchUpComplete = true
        let store = MemoryStateStore(initial)
        let engine = makeEngine(store: store, pages: [], results: [])

        let status = await engine.status()

        XCTAssertEqual(status.importOpportunityCompletedUnitCount, 3)
        XCTAssertEqual(status.importOpportunityTotalUnitCount, SyncLane.allCases.count * 2)
        XCTAssertEqual(status.importOpportunityProgress, 0.3)
    }

    func testLegacyStateNeverInventsHistoricalProgressBaseline() async throws {
        var legacy = CompanionState.empty(installationID: fixedInstallationID)
        for lane in SyncLane.allCases {
            legacy.lanes[lane]?.importProgress = nil
        }
        legacy.lanes[.heartRate]?.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "legacy-open",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        let store = MemoryStateStore(legacy)
        let engine = makeEngine(store: store, pages: [], results: [])

        for lane in SyncLane.allCases {
            _ = await engine.capture(lane)
        }

        let status = await engine.status()
        XCTAssertFalse(status.importProgressBaselineAvailable)
        XCTAssertTrue(status.importCatchUpComplete)
        XCTAssertNil(status.determinateImportProgress)
        XCTAssertEqual(status.discoveredRecordCount, 1)
        XCTAssertEqual(status.serverConfirmedRecordCount, 0)
        XCTAssertEqual(status.knownOpenRecordCount, 1)
    }

    func testPausedLegacyOutboxReportsPendingImportRecordsWithoutInventingProgress() async throws {
        var legacy = CompanionState.empty(installationID: fixedInstallationID)
        for lane in SyncLane.allCases {
            legacy.lanes[lane]?.importProgress = nil
        }

        var heartRate = legacy.lanes[.heartRate] ?? .empty
        heartRate.outbox = (0..<7).map { batchIndex in
            var records = (0..<100).map { _ in
                AppleHealthRecord.quantity(makeQuantityRecord(uuid: UUID()))
            }
            if batchIndex == 0 {
                records.append(.deleted(DeletedRecord(
                    uuid: UUID(),
                    objectKind: .quantity
                )))
            }
            return PendingPage(
                pageID: UUID(),
                partIndex: batchIndex,
                partCount: 7,
                batch: AppleHealthBatch(
                    batchID: "legacy-pending-\(batchIndex)",
                    records: records
                ),
                candidateAnchor: Data([UInt8(batchIndex + 1)]),
                attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: TimeInterval(batchIndex + 1)),
                retryNotBefore: nil,
                lastErrorCode: nil
            )
        }
        legacy.lanes[.heartRate] = heartRate
        let store = MemoryStateStore(legacy)
        let engine = makeEngine(store: store, pages: [], results: [])

        let status = await engine.status()
        let unchanged = await store.snapshot()

        XCTAssertEqual(status.pendingBatchCount, 7)
        XCTAssertEqual(status.pendingRecordCount, 700)
        XCTAssertFalse(status.importProgressBaselineAvailable)
        XCTAssertEqual(status.discoveredRecordCount, 0)
        XCTAssertEqual(status.serverConfirmedRecordCount, 0)
        XCTAssertEqual(status.knownOpenRecordCount, 0)
        XCTAssertTrue(status.hasTransferActivity)
        XCTAssertTrue(unchanged.lanes.values.allSatisfy { $0.importProgress == nil })
    }

    func testFreshConfigurationIsNotMislabelledAsPausedTransferActivity() async throws {
        var fresh = CompanionState.empty(installationID: fixedInstallationID)
        fresh.destinationID = try credential().destinationID
        let engine = makeEngine(
            store: MemoryStateStore(fresh),
            pages: [],
            results: []
        )

        let status = await engine.status()

        XCTAssertTrue(status.importProgressBaselineAvailable)
        XCTAssertFalse(status.importCatchUpComplete)
        XCTAssertFalse(status.hasTransferActivity)
    }

    func testUnavailableStatusDefaultsPendingRecordCountToZero() async throws {
        let store = FailOnceStateStore(.empty(installationID: fixedInstallationID))
        await store.failOnce(afterSuccessfulLoads: 0)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: nil),
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: [])
        )

        let status = await engine.status()

        XCTAssertEqual(status.pendingRecordCount, 0)
        XCTAssertEqual(status.errorCodes, ["state_unavailable"])
    }

    func testMultipleLegacyPendingBatchesAreReconstructedExactlyOnce() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([2])
        lane.importProgress = nil
        lane.outbox = [
            PendingPage(
                pageID: UUID(),
                partIndex: 0,
                partCount: 1,
                batch: AppleHealthBatch(
                    batchID: "legacy-first",
                    records: [.quantity(makeQuantityRecord())]
                ),
                candidateAnchor: Data([1]),
                attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 1),
                retryNotBefore: nil,
                lastErrorCode: nil
            ),
            PendingPage(
                pageID: UUID(),
                partIndex: 0,
                partCount: 1,
                batch: AppleHealthBatch(
                    batchID: "legacy-second",
                    records: [.quantity(makeQuantityRecord(
                        uuid: UUID(uuidString: "74747474-7474-4474-8474-747474747474")!
                    ))]
                ),
                candidateAnchor: Data([2]),
                attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 2),
                retryNotBefore: nil,
                lastErrorCode: nil
            )
        ]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let engine = makeEngine(
            store: store,
            pages: [],
            results: [
                .accepted(makeReceipt(revision: 1)),
                .accepted(makeReceipt(revision: 1))
            ]
        )

        await engine.synchronize(.heartRate)

        let state = await store.snapshot()
        let progress = try XCTUnwrap(state.lanes[.heartRate]?.importProgress)
        XCTAssertFalse(progress.baselineAvailable)
        XCTAssertEqual(progress.discoveredRecordCount, 2)
        XCTAssertEqual(progress.serverConfirmedRecordCount, 2)
        XCTAssertEqual(progress.knownOpenRecordCount, 0)
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
    }

    func testNewPageReopensCompletedCatchUpUntilNextNoChanges() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let initialEngine = makeEngine(store: store, pages: [], results: [])
        for lane in SyncLane.allCases {
            _ = await initialEngine.capture(lane)
        }
        let initialStatus = await initialEngine.status()
        XCTAssertTrue(initialStatus.importCatchUpComplete)

        let changedEngine = makeEngine(
            store: store,
            pages: [CapturedPage(
                records: [.quantity(makeQuantityRecord())],
                candidateAnchor: Data([11]),
                healthKitChangeCount: 1
            )],
            results: []
        )
        _ = await changedEngine.capture(.heartRate)
        let changed = await changedEngine.status()
        XCTAssertFalse(changed.importCatchUpComplete)
        XCTAssertNil(changed.determinateImportProgress)
        XCTAssertEqual(changed.discoveredRecordCount, 1)
        XCTAssertEqual(changed.knownOpenRecordCount, 1)

        let caughtUpEngine = makeEngine(store: store, pages: [], results: [])
        _ = await caughtUpEngine.capture(.heartRate)
        let caughtUp = await caughtUpEngine.status()
        XCTAssertTrue(caughtUp.importCatchUpComplete)
        XCTAssertEqual(caughtUp.determinateImportProgress, 0)
    }

    func testBlockedCaptureNeverClaimsCatchUpCompletion() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FailingReadHealthData(error: .protectedDataUnavailable),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )

        let outcome = await engine.capture(.heartRate)
        XCTAssertEqual(outcome, .blocked(code: "protected_data_unavailable"))
        let status = await engine.status()
        XCTAssertFalse(status.importCatchUpComplete)
        XCTAssertNil(status.determinateImportProgress)
    }

    func testDeterminateProgressUsesKnownOpenRecordsWithoutCallingAcceptedProjected() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        for lane in SyncLane.allCases {
            initial.lanes[lane]?.importProgress?.catchUpComplete = true
        }
        initial.lanes[.heartRate]?.importProgress = LaneImportProgress(
            baselineAvailable: true,
            discoveredRecordCount: 10,
            serverConfirmedRecordCount: 6,
            knownOpenRecordCount: 3,
            resolvedWithoutConfirmationRecordCount: 1,
            catchUpComplete: true
        )
        let engine = makeEngine(
            store: MemoryStateStore(initial),
            pages: [],
            results: []
        )

        let status = await engine.status()
        XCTAssertEqual(status.discoveredRecordCount, 10)
        XCTAssertEqual(status.serverConfirmedRecordCount, 6)
        XCTAssertEqual(status.knownOpenRecordCount, 3)
        XCTAssertEqual(status.resolvedWithoutConfirmationRecordCount, 1)
        XCTAssertEqual(
            try XCTUnwrap(status.determinateImportProgress),
            0.7,
            accuracy: 0.000_001
        )
    }

    func testLocalSeriesCapacityBackpressureNeverAdvancesAnchorOrCreatesOutbox() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FailingReadHealthData(error: .quantitySeriesSpoolCapacityReached),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )

        let outcome = await engine.capture(.heartRate)

        XCTAssertEqual(outcome, .blocked(code: "quantity_series_spool_capacity_reached"))
        let state = await store.snapshot()
        XCTAssertNil(state.lanes[.heartRate]?.capturedAnchor)
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.discoveredRecordCount, 0)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.knownOpenRecordCount, 0)
        XCTAssertFalse(state.lanes[.heartRate]?.importProgress?.catchUpComplete == true)
    }

    func testSynchronizationRetriesCapacityBlockedAnchorAfterSameLaneFlush() async throws {
        try await assertSeriesCapacityRecovery(capacityOwnerLane: .heartRate)
    }

    func testSynchronizationRetriesCapacityBlockedAnchorAfterCrossLaneFlush() async throws {
        try await assertSeriesCapacityRecovery(capacityOwnerLane: .bodyMass)
    }

    func testFullProductionSpoolFlushesDurableEvidenceBeforeReusingUnanchoredReplaySeries() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("full-production-spool-recovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let spool = try FileQuantitySeriesSpool(
            rootURL: root,
            limits: QuantitySeriesSpoolLimits(
                maximumSeriesBytes: 1_000_000,
                maximumTotalBytes: 20_000_000,
                maximumSeriesCount: 100,
                maximumSeriesChunks: 100
            )
        )
        let sampleUUIDs = (0..<100).map { index in
            UUID(uuidString: String(
                format: "76767676-7676-4676-8676-%012x",
                index
            ))!
        }
        let references = try sampleUUIDs.map { sampleUUID in
            try persistTwoPointSeries(sampleUUID: sampleUUID, in: spool)
        }
        let newSeriesUUID = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
        XCTAssertThrowsError(
            try spool.makeWriter(
                sampleUUID: newSeriesUUID,
                expectedPointCount: 2
            )
        ) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .spoolCapacityReached)
        }

        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([7])
        lane.acknowledgedAnchor = Data([0])
        lane.importProgress = LaneImportProgress(
            baselineAvailable: true,
            discoveredRecordCount: 700,
            serverConfirmedRecordCount: 0,
            knownOpenRecordCount: 700,
            resolvedWithoutConfirmationRecordCount: 0,
            catchUpComplete: false
        )
        let durableSeriesRecords = zip(sampleUUIDs.prefix(96), references.prefix(96)).map {
            AppleHealthRecord.quantity(makeQuantityRecord(
                uuid: $0.0,
                count: 2,
                seriesRef: $0.1
            ))
        }
        let durableScalarRecords = (0..<604).map { index in
            AppleHealthRecord.quantity(makeQuantityRecord(uuid: UUID(uuidString: String(
                format: "78787878-7878-4878-8878-%012x",
                index
            ))!))
        }
        var seriesOffset = 0
        var scalarOffset = 0
        let seriesPerBatch = [24, 11, 23, 18, 16, 0, 4]
        lane.outbox = seriesPerBatch.enumerated().map { index, seriesCount in
            let scalarCount = 100 - seriesCount
            let records = Array(durableSeriesRecords[seriesOffset..<(seriesOffset + seriesCount)])
                + Array(durableScalarRecords[scalarOffset..<(scalarOffset + scalarCount)])
            seriesOffset += seriesCount
            scalarOffset += scalarCount
            return PendingPage(
                pageID: UUID(),
                partIndex: 0,
                partCount: 1,
                batch: AppleHealthBatch(
                    batchID: "incident-durable-batch-\(index)",
                    records: records
                ),
                candidateAnchor: Data([UInt8(index + 1)]),
                attemptCount: index == 0 ? 1 : 0,
                stagedAt: Date(timeIntervalSince1970: Double(index + 1)),
                retryNotBefore: nil,
                lastErrorCode: index == 0 ? "rate_limited" : nil,
                serverAcceptanceRecorded: false
            )
        }
        lane.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = lane

        let store = MemoryStateStore(initial)
        let replayUUIDs = Array(sampleUUIDs.suffix(4))
        let newScalarUUIDs = (0..<95).map { index in
            UUID(uuidString: String(
                format: "79797979-7979-4979-8979-%012x",
                index
            ))!
        }
        let healthData = FullSpoolReplayHealthData(
            spool: spool,
            stateStore: store,
            previouslyReferencedUUID: sampleUUIDs[0],
            replayUUIDs: replayUUIDs,
            newSeriesUUID: newSeriesUUID,
            newScalarUUIDs: newScalarUUIDs
        )
        let transport = SpoolCleaningAcceptedTransport(spool: spool)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: healthData,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let state = await store.snapshot()
        let observedFlushFirst = await healthData.observedFlushFirstState()
        let reusedSeriesCount = await healthData.reusedSeriesCount()
        let createdSeriesCount = await healthData.createdSeriesCount()
        let readCount = await healthData.readCount()
        let submissionCount = await transport.submissionCount()
        XCTAssertTrue(observedFlushFirst)
        XCTAssertEqual(reusedSeriesCount, 4)
        XCTAssertEqual(createdSeriesCount, 1)
        XCTAssertEqual(readCount, 2)
        XCTAssertEqual(submissionCount, 8)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([8]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([8]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.discoveredRecordCount, 800)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.serverConfirmedRecordCount, 800)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.knownOpenRecordCount, 0)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
        for sampleUUID in sampleUUIDs + [newSeriesUUID] {
            XCTAssertNil(try spool.existingReference(
                sampleUUID: sampleUUID,
                expectedPointCount: 2
            ))
        }
    }

    func testSynchronizationRetriesOutboxCountBlockedAnchorAfterFlushProgress() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.acknowledgedAnchor = Data([1])
        lane.outbox = (0..<200).map { index in
            PendingPage(
                pageID: UUID(),
                partIndex: 0,
                partCount: 1,
                batch: AppleHealthBatch(
                    batchID: "count-capacity-\(index)",
                    records: [.quantity(makeQuantityRecord(uuid: UUID()))]
                ),
                candidateAnchor: Data([1]),
                attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: Double(index + 1)),
                retryNotBefore: nil,
                lastErrorCode: nil
            )
        }
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord(uuid: UUID()))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )
        let transport = ScriptedTransport(results: Array(
            repeating: .accepted(makeReceipt(revision: 1)),
            count: 201
        ))
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [page]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let state = await store.snapshot()
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(submissions.count, 201)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
    }

    func testSynchronizationRetriesOutboxByteBlockedAnchorAfterFlushProgress() async throws {
        try await assertOutboxByteCapacityRecovery(capacityOwnerLane: .heartRate)
    }

    func testSynchronizationRetriesCrossLaneOutboxByteBlockAfterGlobalFlush() async throws {
        try await assertOutboxByteCapacityRecovery(capacityOwnerLane: .bodyMass)
    }

    func testSynchronizationStopsAfterCapacityBlockWithoutFlushProgress() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let healthData = FailingReadHealthData(error: .quantitySeriesSpoolCapacityReached)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: healthData,
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let readCount = await healthData.readCount()
        let state = await store.snapshot()
        XCTAssertEqual(readCount, 1)
        XCTAssertNil(state.lanes[.heartRate]?.capturedAnchor)
        XCTAssertEqual(
            state.lanes[.heartRate]?.lastErrorCode,
            "quantity_series_spool_capacity_reached"
        )
    }

    func testCapacityRecoveryCoalescesWithCleanupAlreadyInProgress() async throws {
        let fixture = try makeConcurrentSeriesCapacityFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = MemoryStateStore(fixture.initial)
        let transport = BlockingCleanupAcceptedTransport(spool: fixture.spool)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: fixture.healthData,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        let ownerFlush = Task { await engine.flush(.bodyMass) }
        await transport.waitUntilCleanupStarted()
        let recoveringSync = Task { await engine.synchronize(.heartRate) }
        await fixture.healthData.waitUntilCapacityFailure()
        let waiterObserved = await waitForSeriesCleanupWaiter(engine)
        await transport.allowCleanupToFinish()
        await ownerFlush.value
        await recoveringSync.value

        XCTAssertTrue(waiterObserved)
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
    }

    func testCapacityRecoveryCoalescesWithSubmissionAlreadyInProgress() async throws {
        let fixture = try makeConcurrentSeriesCapacityFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = MemoryStateStore(fixture.initial)
        let transport = BlockingSubmissionSpoolTransport(spool: fixture.spool)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: fixture.healthData,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        let ownerFlush = Task { await engine.flush(.bodyMass) }
        await transport.waitUntilSubmissionStarted()
        let recoveringSync = Task { await engine.synchronize(.heartRate) }
        await fixture.healthData.waitUntilCapacityFailure()
        let waiterObserved = await waitForFlushWaiter(engine, lane: .bodyMass)
        await transport.allowSubmissionToFinish()
        await ownerFlush.value
        await recoveringSync.value

        XCTAssertTrue(waiterObserved)
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
    }

    func testCapacityRecoveryObservesProgressBetweenBlockedCaptureAndFlush() async throws {
        let fixture = try makeConcurrentSeriesCapacityFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = FencedCapacityStateStore(fixture.initial)
        let transport = SpoolCleaningAcceptedTransport(spool: fixture.spool)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: fixture.healthData,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        let recoveringSync = Task { await engine.synchronize(.heartRate) }
        await store.waitUntilCapacityErrorUpdateIsSuspended()
        await engine.flush(.bodyMass)
        await store.allowCapacityErrorUpdateToReturn()
        await recoveringSync.value

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
    }

    func testAcceptedUploadCommitsAnchorAndHeadRevision() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let page = CapturedPage(
            records: [.workout(makeWorkoutRecord())],
            candidateAnchor: Data([3]),
            healthKitChangeCount: 1
        )
        let receipt = makeReceipt(revision: 1)
        let engine = makeEngine(store: store, pages: [page], results: [.accepted(receipt)])
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.workouts]?.acknowledgedAnchor, Data([3]))
        XCTAssertTrue(state.lanes[.workouts]?.outbox.isEmpty == true)
        XCTAssertEqual(state.serverRevisions[makeWorkoutRecord().uuidKey], 1)
    }

    func testAcceptedUploadUpdatesSessionProgressOnlyAfterServerConfirmation() async throws {
        let first = makeQuantityRecord(
            uuid: UUID(uuidString: "41414141-4141-4141-8141-414141414141")!
        )
        let second = makeQuantityRecord(
            uuid: UUID(uuidString: "42424242-4242-4242-8242-424242424242")!
        )
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let page = CapturedPage(
            records: [.quantity(first), .quantity(second)],
            candidateAnchor: Data([8]),
            healthKitChangeCount: 2
        )
        let engine = makeEngine(
            store: store,
            pages: [page],
            results: [.accepted(makeReceipt(revision: 1, recordCount: 2))]
        )

        _ = await engine.capture(.heartRate)
        let staged = await engine.status()
        XCTAssertEqual(staged.pendingBatchCount, 1)
        XCTAssertEqual(staged.acceptedBatchCountSinceLaunch, 0)
        XCTAssertEqual(staged.acceptedRecordCountSinceLaunch, 0)
        XCTAssertEqual(staged.discoveredRecordCount, 2)
        XCTAssertEqual(staged.serverConfirmedRecordCount, 0)
        XCTAssertEqual(staged.knownOpenRecordCount, 2)

        await engine.flush(.heartRate)

        let accepted = await engine.status()
        XCTAssertEqual(accepted.pendingBatchCount, 0)
        XCTAssertEqual(accepted.acceptedBatchCountSinceLaunch, 1)
        XCTAssertEqual(accepted.acceptedRecordCountSinceLaunch, 2)
        XCTAssertEqual(accepted.discoveredRecordCount, 2)
        XCTAssertEqual(accepted.serverConfirmedRecordCount, 2)
        XCTAssertEqual(accepted.knownOpenRecordCount, 0)
    }

    func testDurableWorkProgressReportsPersistedPageReceiptAndNoChangeCheckpoints() async throws {
        let reporter = RecordingDurableWorkProgressReporter()
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([18]),
            healthKitChangeCount: 1
        )
        let noChanges = CapturedPage(
            records: [],
            candidateAnchor: Data([18]),
            healthKitChangeCount: 0
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [page, noChanges]),
            transport: ScriptedTransport(results: [
                .accepted(makeReceipt(revision: 1))
            ]),
            durableWorkProgressReporter: reporter,
            makeUUID: fixedUUIDFactory()
        )

        let staged = await engine.capture(.heartRate)
        let afterStaging = reporter.completedUnitCount()
        XCTAssertEqual(staged, .staged(recordCount: 1, batchCount: 1))
        XCTAssertEqual(afterStaging, 1)

        await engine.flush(.heartRate)
        let afterReceipt = reporter.completedUnitCount()
        XCTAssertEqual(afterReceipt, 2)

        let completedCatchUp = await engine.capture(.heartRate)
        let afterNoChanges = reporter.completedUnitCount()
        XCTAssertEqual(completedCatchUp, .caughtUp)
        XCTAssertEqual(afterNoChanges, 3)

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([18]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([18]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.catchUpComplete, true)
    }

    func testDeferredReceiptCountsServerAcceptanceOnceWhileRemainingPending() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([9]),
            healthKitChangeCount: 1
        )
        let engine = makeEngine(
            store: store,
            pages: [page],
            results: [
                .deferred(makeReceipt(revision: 1), retryAfter: nil)
            ]
        )

        _ = await engine.capture(.heartRate)
        await engine.flush(.heartRate)

        let status = await engine.status()
        XCTAssertEqual(status.pendingBatchCount, 1)
        XCTAssertEqual(status.acceptedBatchCountSinceLaunch, 1)
        XCTAssertEqual(status.acceptedRecordCountSinceLaunch, 1)
        XCTAssertEqual(status.errorCodes, ["projection_queue_deferred"])
        XCTAssertEqual(status.discoveredRecordCount, 1)
        XCTAssertEqual(status.serverConfirmedRecordCount, 1)
        XCTAssertEqual(status.knownOpenRecordCount, 0)

        try await store.update { state in
            var lane = state.lanes[.heartRate] ?? .empty
            lane.outbox[0].retryNotBefore = nil
            state.lanes[.heartRate] = lane
        }
        let resumedEngine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: [
                .accepted(makeReceipt(revision: 1, operation: "duplicate"))
            ]),
            makeUUID: fixedUUIDFactory()
        )
        await resumedEngine.flush(.heartRate)

        let retried = await resumedEngine.status()
        XCTAssertEqual(retried.pendingBatchCount, 0)
        XCTAssertEqual(retried.acceptedBatchCountSinceLaunch, 1)
        XCTAssertEqual(retried.acceptedRecordCountSinceLaunch, 1)
        XCTAssertEqual(retried.discoveredRecordCount, 1)
        XCTAssertEqual(retried.serverConfirmedRecordCount, 1)
        XCTAssertEqual(retried.knownOpenRecordCount, 0)
    }

    func testPauseAndResumePreserveDurableImportCounts() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let firstEngine = makeEngine(
            store: store,
            pages: [CapturedPage(
                records: [.quantity(makeQuantityRecord())],
                candidateAnchor: Data([12]),
                healthKitChangeCount: 1
            )],
            results: []
        )

        _ = await firstEngine.capture(.heartRate)
        try await firstEngine.disableSynchronization()
        var paused = await firstEngine.status()
        XCTAssertEqual(paused.discoveredRecordCount, 1)
        XCTAssertEqual(paused.serverConfirmedRecordCount, 0)
        XCTAssertEqual(paused.knownOpenRecordCount, 1)

        let resumedEngine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))]),
            makeUUID: fixedUUIDFactory()
        )
        try await resumedEngine.requestAuthorizationAndStartObservers()
        await resumedEngine.flush(.heartRate)

        paused = await resumedEngine.status()
        XCTAssertEqual(paused.discoveredRecordCount, 1)
        XCTAssertEqual(paused.serverConfirmedRecordCount, 1)
        XCTAssertEqual(paused.knownOpenRecordCount, 0)
    }

    func testExplicitSynchronizationExposesActiveAndAcceptedProgress() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(uuidString: "43434343-4343-4343-8343-434343434343")!,
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "visible-explicit-progress",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([4]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = BlockingProgressTransport(
            result: .accepted(makeReceipt(revision: 1))
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        let synchronization = Task { await engine.synchronizeAll() }
        await transport.waitUntilSubmissionStarted()

        let active = await engine.status()
        XCTAssertTrue(active.isSynchronizing)
        XCTAssertEqual(active.pendingBatchCount, 1)
        XCTAssertEqual(active.acceptedBatchCountSinceLaunch, 0)

        await transport.finishSubmission()
        _ = await synchronization.value

        let finished = await engine.status()
        XCTAssertFalse(finished.isSynchronizing)
        XCTAssertEqual(finished.pendingBatchCount, 0)
        XCTAssertEqual(finished.acceptedBatchCountSinceLaunch, 1)
        XCTAssertEqual(finished.acceptedRecordCountSinceLaunch, 1)
    }

    func testProgressSnapshotLoadsStateOnceForStatusAndCompositePrompt() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        let conflictToken = UUID(uuidString: "45454545-4545-4545-8545-454545454545")!
        var pending = PendingPage(
            pageID: UUID(uuidString: "46464646-4646-4646-8646-464646464646")!,
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "combined-progress-snapshot",
                records: [.workout(makeWorkoutRecord())]
            ),
            candidateAnchor: Data([6]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: "composite_conflict_requires_resolution"
        )
        pending.retryDisposition = "composite_conflict"
        pending.conflictHints = [RevisionHint(
            ordinal: 0,
            expectedBaseRevision: 1,
            disposition: "reread_and_retry"
        )]
        pending.conflictConfirmationToken = conflictToken
        var lane = initial.lanes[.workouts] ?? .empty
        lane.outbox = [pending]
        lane.lastErrorCode = "composite_conflict_requires_resolution"
        initial.lanes[.workouts] = lane
        let store = MemoryStateStore(initial)
        let engine = makeEngine(store: store, pages: [], results: [])

        let progress = await engine.progressSnapshot()

        let loadCount = await store.loadInvocationCount()
        XCTAssertEqual(loadCount, 1)
        XCTAssertEqual(progress.status.pendingBatchCount, 1)
        XCTAssertEqual(progress.status.quarantinedBatchCount, 1)
        XCTAssertEqual(progress.status.compositeConflictBatchCount, 1)
        XCTAssertEqual(progress.compositeConflictPrompt?.token, conflictToken)
        XCTAssertEqual(progress.compositeConflictPrompt?.kind, "Workout")
    }

    func testAcceptedSeriesCleanupIntentSurvivesFailureAndRetries() async throws {
        let series = makeQuantityRecord(
            uuid: UUID(uuidString: "abababab-abab-4bab-8bab-abababababab")!,
            count: 2,
            seriesRef: QuantitySeriesReference()
        )
        let reference = SeriesCleanupReference(
            sampleUUID: series.uuid,
            expectedPointCount: series.count
        )
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = FakeHealthData(pages: [CapturedPage(
            records: [.quantity(series)],
            candidateAnchor: Data([33]),
            healthKitChangeCount: 1
        )])
        let transport = CleanupScriptedTransport(
            result: .accepted(makeReceipt(revision: 1)),
            cleanupFailures: [[reference], []]
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        _ = await engine.capture(.heartRate)
        await engine.flush(.heartRate)

        var state = await store.snapshot()
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([33]))
        XCTAssertEqual(state.pendingSeriesCleanup, [reference])
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
        XCTAssertEqual(state.seriesCleanupErrorCode, "series_spool_cleanup_failed")

        await engine.retryAcceptedSeriesCleanup()
        state = await store.snapshot()
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
        XCTAssertNil(state.seriesCleanupErrorCode)
        let cleanupCallCount = await transport.cleanupCallCount()
        XCTAssertEqual(cleanupCallCount, 2)
    }

    func testSuccessfulCleanupClearsStaleErrorAcrossEveryLane() async throws {
        let reference = SeriesCleanupReference(sampleUUID: UUID(), expectedPointCount: 2)
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.pendingSeriesCleanup = [reference]
        initial.seriesCleanupErrorCode = "series_spool_cleanup_failed"
        let store = MemoryStateStore(initial)
        let transport = CleanupScriptedTransport(
            result: .retryable(code: "unused", retryAfter: nil),
            cleanupFailures: [[]]
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport
        )

        await engine.retryAcceptedSeriesCleanup()

        let state = await store.snapshot()
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
        XCTAssertNil(state.seriesCleanupErrorCode)
    }

    func testCleanupFailureAndRecoveryNeverMaskPermanentBatchError() async throws {
        let reference = SeriesCleanupReference(sampleUUID: UUID(), expectedPointCount: 2)
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.pendingSeriesCleanup = [reference]
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "permanent-before-cleanup",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: "invalid_local_batch",
            retryDisposition: "permanent"
        )]
        lane.lastErrorCode = "invalid_local_batch"
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = CleanupScriptedTransport(
            result: .retryable(code: "unused", retryAfter: nil),
            cleanupFailures: [[reference], []]
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport
        )

        await engine.retryAcceptedSeriesCleanup()
        var state = await store.snapshot()
        XCTAssertEqual(state.pendingSeriesCleanup, [reference])
        XCTAssertEqual(state.seriesCleanupErrorCode, "series_spool_cleanup_failed")
        XCTAssertEqual(state.lanes[.heartRate]?.lastErrorCode, "invalid_local_batch")
        let failedCleanupStatus = await engine.status()
        XCTAssertEqual(failedCleanupStatus.quarantinedBatchCount, 1)
        XCTAssertEqual(
            failedCleanupStatus.errorCodes,
            ["invalid_local_batch", "series_spool_cleanup_failed"]
        )

        await engine.retryAcceptedSeriesCleanup()
        state = await store.snapshot()
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
        XCTAssertNil(state.seriesCleanupErrorCode)
        XCTAssertEqual(state.lanes[.heartRate]?.lastErrorCode, "invalid_local_batch")
        let recoveredCleanupStatus = await engine.status()
        XCTAssertEqual(recoveredCleanupStatus.quarantinedBatchCount, 1)
        XCTAssertEqual(recoveredCleanupStatus.errorCodes, ["invalid_local_batch"])
    }

    func testDeferredAcceptanceKeepsOutboxAndAnchorUnacknowledged() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([4]),
            healthKitChangeCount: 1
        )
        let engine = makeEngine(
            store: store,
            pages: [page],
            results: [.deferred(makeReceipt(revision: 1), retryAfter: nil)]
        )
        _ = await engine.capture(.heartRate)
        await engine.flush(.heartRate)

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([4]))
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.lastErrorCode, "projection_queue_deferred")
    }

    func testUnchangedStaleCompositeIsQuarantinedInsteadOfRevertingServerHead() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = FakeHealthData(pages: [CapturedPage(
            records: [.workout(makeWorkoutRecord())],
            candidateAnchor: Data([5]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [
            .stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 2,
                disposition: "reread_and_retry"
            )])
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)

        let refreshCount = await health.refreshCount()
        XCTAssertEqual(refreshCount, 1)
        let submitted = await transport.submittedBatches()
        XCTAssertEqual(submitted.count, 1)
        let state = await store.snapshot()
        XCTAssertTrue(state.serverRevisions.isEmpty)
        XCTAssertEqual(
            state.lanes[.workouts]?.outbox.first?.retryDisposition,
            "composite_conflict"
        )
        XCTAssertNotNil(state.lanes[.workouts]?.outbox.first?.conflictConfirmationToken)
        XCTAssertEqual(state.lanes[.workouts]?.outbox.first?.conflictHints?.count, 1)
        XCTAssertEqual(
            state.lanes[.workouts]?.lastErrorCode,
            "composite_conflict_requires_resolution"
        )

        try await engine.requeueQuarantinedBatches()
        let afterGenericRequeue = await store.snapshot()
        XCTAssertEqual(
            afterGenericRequeue.lanes[.workouts]?.outbox.first?.retryDisposition,
            "composite_conflict"
        )
    }

    func testUserConfirmedLocalSuccessorUsesBoundConflictAndExpectedRevision() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = FakeHealthData(pages: [CapturedPage(
            records: [.workout(makeWorkoutRecord())],
            candidateAnchor: Data([5]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [
            .stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 2,
                disposition: "reread_and_retry"
            )]),
            .accepted(makeReceipt(revision: 3))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)

        let availablePrompt = await engine.nextCompositeConflictPrompt()
        let prompt = try XCTUnwrap(availablePrompt)
        XCTAssertEqual(prompt.kind, "Workout")
        XCTAssertEqual(prompt.startedAt, makeWorkoutRecord().startAt)

        do {
            try await engine.confirmNextCompositeConflictUsingLocalData(token: UUID())
            XCTFail("stale confirmation token must fail")
        } catch SyncEngineError.compositeConflictNotFound {}

        try await engine.confirmNextCompositeConflictUsingLocalData(token: prompt.token)
        var state = await store.snapshot()
        XCTAssertNil(state.lanes[.workouts]?.outbox.first?.retryDisposition)
        XCTAssertNotNil(
            state.lanes[.workouts]?.outbox.first?.conflictResolutionConfirmedAt
        )

        await engine.flush(.workouts)
        let submitted = await transport.submittedBatches()
        XCTAssertEqual(submitted.count, 2)
        guard case .workout(let successor) = submitted[1].records.first else {
            return XCTFail("expected confirmed workout successor")
        }
        XCTAssertEqual(successor.baseRevision, 2)
        state = await store.snapshot()
        XCTAssertTrue(state.lanes[.workouts]?.outbox.isEmpty == true)
        XCTAssertEqual(state.serverRevisions[successor.uuidKey], 3)
    }

    func testSecondServerRaceRequiresFreshConflictTokenAndConfirmation() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = FakeHealthData(pages: [CapturedPage(
            records: [.workout(makeWorkoutRecord())],
            candidateAnchor: Data([5]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [
            .stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 2,
                disposition: "reread_and_retry"
            )]),
            .stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 3,
                disposition: "reread_and_retry"
            )]),
            .accepted(makeReceipt(revision: 4))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport
        )
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)
        let firstAvailable = await engine.nextCompositeConflictPrompt()
        let first = try XCTUnwrap(firstAvailable)
        try await engine.confirmNextCompositeConflictUsingLocalData(token: first.token)

        await engine.flush(.workouts)
        let secondAvailable = await engine.nextCompositeConflictPrompt()
        let second = try XCTUnwrap(secondAvailable)
        XCTAssertNotEqual(second.token, first.token)

        do {
            try await engine.confirmNextCompositeConflictUsingLocalData(token: first.token)
            XCTFail("the first confirmation must not authorize a later server head")
        } catch SyncEngineError.compositeConflictNotFound {}

        try await engine.confirmNextCompositeConflictUsingLocalData(token: second.token)
        await engine.flush(.workouts)

        let submitted = await transport.submittedBatches()
        XCTAssertEqual(submitted.count, 3)
        guard case .workout(let secondAttempt) = submitted[1].records.first,
              case .workout(let finalAttempt) = submitted[2].records.first else {
            return XCTFail("expected two confirmed successor attempts")
        }
        XCTAssertEqual(secondAttempt.baseRevision, 2)
        XCTAssertEqual(finalAttempt.baseRevision, 3)
        let state = await store.snapshot()
        XCTAssertEqual(state.serverRevisions[finalAttempt.uuidKey], 4)
    }

    func testConflictResolutionRequiresUnchangedReread() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = ScriptedRefreshHealthData(
            pages: [CapturedPage(
                records: [.workout(makeWorkoutRecord())],
                candidateAnchor: Data([5]),
                healthKitChangeCount: 1
            )],
            refreshOutcomes: [.unchanged, .changed]
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: ScriptedTransport(results: [.stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 2,
                disposition: "reread_and_retry"
            )])]),
            makeUUID: fixedUUIDFactory()
        )
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)
        let availablePrompt = await engine.nextCompositeConflictPrompt()
        let prompt = try XCTUnwrap(availablePrompt)

        do {
            try await engine.confirmNextCompositeConflictUsingLocalData(token: prompt.token)
            XCTFail("changed HealthKit content must require a new conflict cycle")
        } catch SyncEngineError.compositeConflictChanged {}

        let state = await store.snapshot()
        XCTAssertEqual(
            state.lanes[.workouts]?.outbox.first?.retryDisposition,
            "composite_conflict"
        )
    }

    func testConflictDeletedAfterQuarantineAdvancesOnlyWithLaterExactTombstone() async throws {
        let workout = makeWorkoutRecord()
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = ScriptedRefreshHealthData(
            pages: [
                CapturedPage(
                    records: [.workout(workout)],
                    candidateAnchor: Data([5]),
                    healthKitChangeCount: 1
                ),
                CapturedPage(
                    records: [.deleted(DeletedRecord(uuid: workout.uuid, objectKind: .workout))],
                    candidateAnchor: Data([6]),
                    healthKitChangeCount: 1
                )
            ],
            refreshOutcomes: [.unchanged, .missing]
        )
        let transport = ScriptedTransport(results: [
            .stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 2,
                disposition: "reread_and_retry"
            )]),
            .accepted(makeReceipt(revision: 3))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)
        _ = await engine.capture(.workouts)

        let availablePrompt = await engine.nextCompositeConflictPrompt()
        let prompt = try XCTUnwrap(availablePrompt)
        try await engine.confirmNextCompositeConflictUsingLocalData(token: prompt.token)

        var state = await store.snapshot()
        XCTAssertEqual(state.lanes[.workouts]?.outbox.count, 1)
        guard let remaining = state.lanes[.workouts]?.outbox.first?.batch.records.first,
              case .deleted = remaining else {
            return XCTFail("later exact tombstone must become FIFO head")
        }

        await engine.flush(.workouts)
        state = await store.snapshot()
        XCTAssertTrue(state.lanes[.workouts]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.workouts]?.acknowledgedAnchor, Data([6]))
    }

    func testMissingConflictedCompositeWithoutLaterTombstoneStaysBlocked() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = ScriptedRefreshHealthData(
            pages: [CapturedPage(
                records: [.workout(makeWorkoutRecord())],
                candidateAnchor: Data([5]),
                healthKitChangeCount: 1
            )],
            refreshOutcomes: [.unchanged, .missing]
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: ScriptedTransport(results: [.stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 2,
                disposition: "reread_and_retry"
            )])]),
            makeUUID: fixedUUIDFactory()
        )
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)
        let availablePrompt = await engine.nextCompositeConflictPrompt()
        let prompt = try XCTUnwrap(availablePrompt)

        do {
            try await engine.confirmNextCompositeConflictUsingLocalData(token: prompt.token)
            XCTFail("missing source without durable deletion must stay blocked")
        } catch SyncEngineError.explicitDeletionMissing {}

        let state = await store.snapshot()
        XCTAssertEqual(
            state.lanes[.workouts]?.outbox.first?.retryDisposition,
            "composite_conflict"
        )
    }

    func testChangedStaleCompositeCanAdvanceFromExpectedServerHead() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let transport = ScriptedTransport(results: [
            .stale([RevisionHint(
                ordinal: 0,
                expectedBaseRevision: 2,
                disposition: "reread_and_retry"
            )]),
            .accepted(makeReceipt(revision: 3))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: MutatingRefreshHealthData(),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let capturing = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [CapturedPage(
                records: [.workout(makeWorkoutRecord())],
                candidateAnchor: Data([5]),
                healthKitChangeCount: 1
            )]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        _ = await capturing.capture(.workouts)

        await engine.flush(.workouts)

        let submitted = await transport.submittedBatches()
        XCTAssertEqual(submitted.count, 2)
        guard case .workout(let retried) = submitted[1].records.first else {
            return XCTFail("expected changed workout")
        }
        XCTAssertEqual(retried.baseRevision, 2)
        XCTAssertEqual(retried.totalEnergy?.value, 421)
        let state = await store.snapshot()
        XCTAssertEqual(state.serverRevisions[retried.uuidKey], 3)
    }

    func testTerminalDispositionIsPersistedAndAllowsCursorProgress() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let workout = makeWorkoutRecord()
        let page = CapturedPage(
            records: [.workout(workout)],
            candidateAnchor: Data([6]),
            healthKitChangeCount: 1
        )
        let engine = makeEngine(
            store: store,
            pages: [page],
            results: [.tombstoned([
                RevisionHint(ordinal: 0, expectedBaseRevision: nil, disposition: "tombstoned")
            ])]
        )
        _ = await engine.capture(.workouts)
        await engine.flush(.workouts)

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.workouts]?.acknowledgedAnchor, Data([6]))
        XCTAssertTrue(state.lanes[.workouts]?.outbox.isEmpty == true)
        XCTAssertTrue(state.terminalObjects.contains(workout.uuidKey))
        XCTAssertEqual(state.lanes[.workouts]?.importProgress?.discoveredRecordCount, 1)
        XCTAssertEqual(state.lanes[.workouts]?.importProgress?.serverConfirmedRecordCount, 0)
        XCTAssertEqual(state.lanes[.workouts]?.importProgress?.knownOpenRecordCount, 0)
        XCTAssertEqual(
            state.lanes[.workouts]?.importProgress?.resolvedWithoutConfirmationRecordCount,
            1
        )
    }

    func testConcurrentLaneCapturesMergeStateWithoutLosingEitherOutbox() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = BarrierHealthData()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )

        async let heartRate = engine.capture(.heartRate)
        async let bodyMass = engine.capture(.bodyMass)
        let outcomes = await [heartRate, bodyMass]

        XCTAssertTrue(outcomes.allSatisfy {
            if case .staged(recordCount: 1, batchCount: 1) = $0 { return true }
            return false
        })
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(state.lanes[.bodyMass]?.outbox.count, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertEqual(state.lanes[.bodyMass]?.capturedAnchor, Data([2]))
    }

    func testCaptureDuringInFlightUploadIsPreservedAfterReceiptCommit() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        var lane = initial.lanes[.heartRate]!
        lane.capturedAnchor = Data([1])
        let firstRecord = makeQuantityRecord()
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(batchID: "first", records: [.quantity(firstRecord)]),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let secondRecord = makeQuantityRecord(
            uuid: UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        )
        let health = FakeHealthData(pages: [CapturedPage(
            records: [.quantity(secondRecord)],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )])
        let transport = ControlledTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        async let flushing: Void = engine.flush(.heartRate)
        await transport.waitUntilFirstSubmission()
        let capture = await engine.capture(.heartRate)
        XCTAssertEqual(capture, .staged(recordCount: 1, batchCount: 1))
        await transport.completeFirst(with: .accepted(makeReceipt(revision: 1)))
        await flushing

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.batch.records.first?.identity.uuid, secondRecord.uuid)
    }

    func testLocallyResolvedDeltaCannotLeapfrogPendingServerAcknowledgement() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        let pendingRecord = makeQuantityRecord()
        var lane = initial.lanes[.heartRate]!
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(batchID: "pending", records: [.quantity(pendingRecord)]),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.heartRate] = lane
        let terminal = RecordIdentity(
            kind: .sleepSample,
            uuid: UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        )
        initial.terminalObjects.insert(terminal.storageKey)
        let terminalRecord = SleepSampleRecord(
            uuid: terminal.uuid,
            value: "HKCategoryValueSleepAnalysisAsleepCore",
            startAt: "2026-08-02T00:00:00.000Z",
            endAt: "2026-08-02T00:30:00.000Z",
            source: makeSource(),
            device: nil,
            metadata: nil
        )
        let store = MemoryStateStore(initial)
        let engine = makeEngine(
            store: store,
            pages: [CapturedPage(
                records: [.sleepSample(terminalRecord)],
                candidateAnchor: Data([2]),
                healthKitChangeCount: 1
            )],
            results: [.accepted(makeReceipt(revision: 1))]
        )

        let outcome = await engine.capture(.heartRate)
        XCTAssertEqual(outcome, .locallyResolved)
        var state = await store.snapshot()
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.discoveredRecordCount, 0)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.knownOpenRecordCount, 0)

        await engine.flush(.heartRate)
        state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
    }

    func testExplicitLaterDeletionUnblocksStaleCompositeThatDisappearedDuringReread() async throws {
        let workout = makeWorkoutRecord()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        var lane = initial.lanes[.workouts]!
        lane.capturedAnchor = Data([2])
        lane.outbox = [
            PendingPage(
                pageID: UUID(), partIndex: 0, partCount: 1,
                batch: AppleHealthBatch(batchID: "stale", records: [.workout(workout)]),
                candidateAnchor: Data([1]), attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 1), retryNotBefore: nil, lastErrorCode: nil
            ),
            PendingPage(
                pageID: UUID(), partIndex: 0, partCount: 1,
                batch: AppleHealthBatch(
                    batchID: "delete",
                    records: [.deleted(DeletedRecord(uuid: workout.uuid, objectKind: .workout))]
                ),
                candidateAnchor: Data([2]), attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 2), retryNotBefore: nil, lastErrorCode: nil
            )
        ]
        initial.lanes[.workouts] = lane
        let store = MemoryStateStore(initial)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [], refreshError: .objectNotFound),
            transport: ScriptedTransport(results: [.stale([
                RevisionHint(ordinal: 0, expectedBaseRevision: 2, disposition: "reread_and_retry")
            ])]),
            makeUUID: fixedUUIDFactory()
        )

        await engine.flush(.workouts)

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.workouts]?.outbox.count, 1)
        guard case .deleted(let deletion) = state.lanes[.workouts]?.outbox.first?.batch.records.first else {
            return XCTFail("explicit tombstone must become FIFO head")
        }
        XCTAssertEqual(deletion.uuid, workout.uuid)
    }

    func testSynchronizeDrainsEveryCapturedPageAndAcknowledgesLatestAnchor() async throws {
        let first = makeQuantityRecord()
        let second = makeQuantityRecord(
            uuid: UUID(uuidString: "88888888-8888-4888-8888-888888888888")!
        )
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let transport = ScriptedTransport(results: [
            .accepted(makeReceipt(revision: 1)),
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [
                CapturedPage(
                    records: [.quantity(first)],
                    candidateAnchor: Data([1]),
                    healthKitChangeCount: 1
                ),
                CapturedPage(
                    records: [.quantity(second)],
                    candidateAnchor: Data([2]),
                    healthKitChangeCount: 1
                )
            ]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let submitted = await transport.submittedBatches()
        XCTAssertEqual(submitted.count, 2)
        XCTAssertEqual(submitted[0].records.first?.identity.uuid, first.uuid)
        XCTAssertEqual(submitted[1].records.first?.identity.uuid, second.uuid)
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
    }

    func testUnsupportedLegacySleepCompositeIsQuarantinedWithoutRetrySpin() async throws {
        let session = SleepSessionRecord(
            uuid: UUID(uuidString: "98989898-9898-4898-8898-989898989898")!,
            baseRevision: 0,
            startAt: "2026-08-02T00:00:00+02:00",
            endAt: "2026-08-02T08:00:00+02:00",
            timezone: "Europe/Berlin",
            source: makeSource(),
            device: nil,
            metadata: nil,
            segments: []
        )
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let transport = ScriptedTransport(results: [.stale([
            RevisionHint(ordinal: 0, expectedBaseRevision: 2, disposition: "reread_and_retry")
        ])])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [], refreshError: .unsupportedComposite),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let page = CapturedPage(
            records: [.sleepSession(session)],
            candidateAnchor: Data([9]),
            healthKitChangeCount: 1
        )
        let capturingEngine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [page]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        _ = await capturingEngine.capture(.sleepSamples)

        await engine.flush(.sleepSamples)
        await engine.flush(.sleepSamples)

        let submissions = await transport.submittedBatches()
        XCTAssertEqual(submissions.count, 1)
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.sleepSamples]?.outbox.count, 1)
        XCTAssertEqual(
            state.lanes[.sleepSamples]?.lastErrorCode,
            "unsupported_composite_refresh"
        )
        XCTAssertNil(state.lanes[.sleepSamples]?.outbox.first?.retryNotBefore)
        XCTAssertEqual(state.lanes[.sleepSamples]?.outbox.first?.retryDisposition, "permanent")
    }

    func testPermanentBatchRequiresExplicitRequeueBeforeSuccessfulRemoval() async throws {
        let record = makeQuantityRecord()
        let batch = AppleHealthBatch(batchID: "quarantined", records: [.quantity(record)])
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([7])
        lane.lastErrorCode = "invalid_record"
        lane.outbox = [PendingPage(
            pageID: UUID(uuidString: "17171717-1717-4717-8717-171717171717")!,
            partIndex: 0,
            partCount: 1,
            batch: batch,
            candidateAnchor: Data([7]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: "invalid_record",
            retryDisposition: "permanent"
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.flush(.heartRate)

        let submissionsBeforeRequeue = await transport.submittedBatches()
        XCTAssertTrue(submissionsBeforeRequeue.isEmpty)
        var state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.batch, batch)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.retryDisposition, "permanent")

        try await engine.requeueQuarantinedBatches()

        state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.batch, batch)
        XCTAssertNil(state.lanes[.heartRate]?.outbox.first?.retryDisposition)
        XCTAssertNil(state.lanes[.heartRate]?.outbox.first?.lastErrorCode)

        await engine.flush(.heartRate)

        let submissionsAfterRequeue = await transport.submittedBatches()
        XCTAssertEqual(submissionsAfterRequeue, [batch])
        state = await store.snapshot()
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([7]))
    }

    func testLocalAuthorizationDoesNotEnableCaptureOrUpload() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = ObservableHealthData(page: CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        ))
        let transport = ScriptedTransport(results: [])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        engine.startObservers()

        try await engine.requestReadAuthorization()
        let completion = expectation(description: "observer completion")
        health.trigger(.heartRate, completion: { completion.fulfill() })
        await fulfillment(of: [completion], timeout: 1)

        let enabled = await engine.isSyncEnabled()
        let readCount = await health.readCount()
        let submissions = await transport.submittedBatches()
        let state = await store.snapshot()
        XCTAssertFalse(enabled)
        XCTAssertEqual(readCount, 0)
        XCTAssertTrue(submissions.isEmpty)
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
    }

    func testLaunchRegistersObserversSynchronouslyAndAuthorizationReplacesThemAfterBackgroundSetup() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let health = AuthorizationHealthData()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )

        engine.startObservers()
        XCTAssertEqual(health.events(), ["observers"])

        try await engine.requestAuthorizationAndStartObservers()

        let enabled = await engine.isSyncEnabled()
        XCTAssertTrue(enabled)
        XCTAssertEqual(
            health.events(),
            ["observers", "authorization", "background", "replace_observers"]
        )
    }

    func testObserverErrorKeepsCurrentQueryUsableUntilExplicitReplacement() throws {
        let registry = ObserverQueryRegistry<NSObject>()
        var firstQueries: [SyncLane: NSObject] = [:]
        let initial = registry.prepareInstallation(replacingExisting: false) { lane in
            let query = NSObject()
            firstQueries[lane] = query
            return query
        }
        let firstHeartRateQuery = try XCTUnwrap(firstQueries[.heartRate])

        XCTAssertEqual(initial.queriesToExecute.count, SyncLane.allCases.count)
        XCTAssertEqual(
            registry.callbackDisposition(
                for: firstHeartRateQuery,
                lane: .heartRate,
                hasError: true
            ),
            .complete
        )
        XCTAssertTrue(registry.isCurrent(firstHeartRateQuery))
        XCTAssertEqual(
            registry.callbackDisposition(
                for: firstHeartRateQuery,
                lane: .heartRate,
                hasError: false
            ),
            .deliver
        )

        var replacementQueries: [SyncLane: NSObject] = [:]
        let replacement = registry.prepareInstallation(replacingExisting: true) { lane in
            let query = NSObject()
            replacementQueries[lane] = query
            return query
        }
        let replacementHeartRateQuery = try XCTUnwrap(replacementQueries[.heartRate])

        XCTAssertTrue(replacement.queriesToStop.contains { $0 === firstHeartRateQuery })
        XCTAssertFalse(registry.isCurrent(firstHeartRateQuery))
        XCTAssertEqual(
            registry.callbackDisposition(
                for: firstHeartRateQuery,
                lane: .heartRate,
                hasError: false
            ),
            .complete
        )
        XCTAssertEqual(
            registry.callbackDisposition(
                for: replacementHeartRateQuery,
                lane: .heartRate,
                hasError: false
            ),
            .deliver
        )
    }

    @MainActor
    func testLifecycleRecoveryRestartsMissingObserversBeforeProtectedDataAndForegroundSync() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = LifecycleHealthData()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )
        let model = AppModel(credentialStore: credentials, engine: engine)

        await model.protectedDataBecameAvailable()
        XCTAssertEqual(health.events().first, "observers")
        XCTAssertTrue(health.events().dropFirst().allSatisfy { $0.hasPrefix("read:") })

        health.resetEvents()
        await model.applicationBecameActive()
        XCTAssertEqual(health.events().first, "observers")
        XCTAssertTrue(health.events().dropFirst().allSatisfy { $0.hasPrefix("read:") })
    }

    @MainActor
    func testExplicitAuthorizationSchedulesContinuedProcessingAndLifecycleDoesNotResubmit() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let credentials = MemoryCredentialStore(credential: try credential())
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        )
        let health = ObserverPagingHealthData(pages: [page])
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        await model.load()

        await model.authorizeAndSync()

        XCTAssertEqual(scheduler.submissions.count, 1)
        XCTAssertEqual(
            scheduler.submissions.first?.title,
            AppLocalization.text(.continuedProcessingTitle)
        )
        XCTAssertEqual(
            scheduler.submissions.first?.subtitle,
            AppLocalization.text(.continuedProcessingSubtitle)
        )
        XCTAssertTrue(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
        let beforeLaunch = await transport.submittedBatches()
        XCTAssertTrue(beforeLaunch.isEmpty)

        let session = FakeContinuedProcessingSession()
        await scheduler.launch(session: session)

        let state = await store.snapshot()
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(submissions.count, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(session.completions, [true])
        XCTAssertFalse(session.progressFractions.isEmpty)
        XCTAssertEqual(scheduler.cancelCount, 0)
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)

        await model.applicationBecameActive()
        XCTAssertEqual(scheduler.submissions.count, 1)
    }

    @MainActor
    func testPausingQueuedContinuedProcessingPreservesStateAndCancelsRequest() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = ObserverPagingHealthData(pages: [CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler
        )
        model.registerObserversAtLaunch()
        await model.load()
        await model.authorizeAndSync()

        XCTAssertTrue(model.canPauseSynchronization)
        await model.disableSynchronization()

        let state = await store.snapshot()
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(scheduler.cancelCount, 1)
        XCTAssertFalse(state.syncEnabled)
        XCTAssertNil(state.lanes[.heartRate]?.capturedAnchor)
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertTrue(submissions.isEmpty)
        XCTAssertFalse(model.isSyncActionRequested)
    }

    @MainActor
    func testPausedQueuedRequestCanLaunchLateThenResumeWithNewRequest() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = ObserverPagingHealthData(pages: [CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        await model.load()

        await model.authorizeAndSync()
        XCTAssertEqual(scheduler.submissions.count, 1)
        await model.disableSynchronization()
        XCTAssertEqual(scheduler.cancelCount, 1)

        let cancelledSession = FakeContinuedProcessingSession()
        await scheduler.launch(session: cancelledSession)
        let cancelledSubmissions = await transport.submittedBatches()
        XCTAssertEqual(cancelledSession.completions, [false])
        XCTAssertTrue(cancelledSubmissions.isEmpty)
        XCTAssertEqual(health.readCount(), 0)

        await model.authorizeAndSync()
        XCTAssertEqual(scheduler.submissions.count, 2)
        let resumedSession = FakeContinuedProcessingSession()
        await scheduler.launch(session: resumedSession)

        let state = await store.snapshot()
        let resumedSubmissions = await transport.submittedBatches()
        XCTAssertTrue(state.syncEnabled)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(resumedSubmissions.count, 1)
        XCTAssertEqual(health.readCount(), SyncLane.allCases.count + 1)
        XCTAssertEqual(resumedSession.completions, [true])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    @MainActor
    func testRejectedOrThrowingContinuedProcessingSubmissionFallsBackToForeground() async throws {
        for behavior in [
            FakeContinuedProcessingScheduler.SubmitBehavior.reject,
            .fail
        ] {
            let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
            let credentials = MemoryCredentialStore(credential: try credential())
            let health = ObserverPagingHealthData(pages: [CapturedPage(
                records: [.quantity(makeQuantityRecord())],
                candidateAnchor: Data([1]),
                healthKitChangeCount: 1
            )])
            let transport = ScriptedTransport(results: [
                .accepted(makeReceipt(revision: 1))
            ])
            let engine = HealthSyncEngine(
                stateStore: store,
                credentialStore: credentials,
                healthData: health,
                transport: transport,
                makeUUID: fixedUUIDFactory()
            )
            let scheduler = FakeContinuedProcessingScheduler(submitBehavior: behavior)
            let model = AppModel(
                credentialStore: credentials,
                engine: engine,
                continuedProcessingScheduler: scheduler,
                progressRefreshInterval: .zero
            )
            model.registerObserversAtLaunch()
            await model.load()

            await model.authorizeAndSync()

            let state = await store.snapshot()
            let submittedBatches = await transport.submittedBatches()
            XCTAssertEqual(scheduler.submissions.count, 1)
            XCTAssertEqual(submittedBatches.count, 1)
            XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
            XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
            XCTAssertFalse(model.isSyncActionRequested)
            XCTAssertFalse(model.isWorking)
        }
    }

    @MainActor
    func testQueuedContinuedProcessingFallsBackToForegroundAfterBoundedDelay() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = ObserverPagingHealthData(pages: [CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero,
            queuedSynchronizationFallbackDelay: .zero
        )
        model.registerObserversAtLaunch()
        await model.load()

        await model.authorizeAndSync()

        var uploaded = false
        for _ in 0..<10_000 {
            if await transport.submittedBatches().count == 1 {
                uploaded = true
                break
            }
            await Task.yield()
        }
        XCTAssertTrue(uploaded)
        for _ in 0..<10_000 {
            guard model.isSyncActionRequested || model.isWorking else { break }
            await Task.yield()
        }

        let state = await store.snapshot()
        XCTAssertEqual(scheduler.submissions.count, 1)
        XCTAssertEqual(scheduler.cancelCount, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    func testContinuedProcessingReportsMonotoneFixedQueueRecoveryProgress() {
        let initial = SyncStatusSnapshot(
            pendingBatchCount: 7,
            pendingRecordCount: 700,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: []
        )
        var progress = ContinuedProcessingProgressTracker(startingAt: initial)
        XCTAssertEqual(progress.fractionCompleted, 0.001)

        let drained = SyncStatusSnapshot(
            pendingBatchCount: 1,
            pendingRecordCount: 100,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: []
        )
        let drainedFraction = progress.update(with: drained)
        XCTAssertGreaterThan(drainedFraction, 0.001)
        XCTAssertEqual(drainedFraction, 6.0 / 7.0, accuracy: 0.000_001)

        let newlyDiscoveredQueue = SyncStatusSnapshot(
            pendingBatchCount: 2,
            pendingRecordCount: 200,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: []
        )
        XCTAssertEqual(
            progress.update(with: newlyDiscoveredQueue),
            drainedFraction,
            accuracy: 0.000_001
        )

        let drainedCompletely = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: []
        )
        XCTAssertEqual(progress.update(with: drainedCompletely), 0.9)
    }

    func testContinuedProcessingEmptyQueueDoesNotInventHealthKitDenominator() {
        let initial = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: []
        )
        var progress = ContinuedProcessingProgressTracker(startingAt: initial)

        let growingUnknownHistory = SyncStatusSnapshot(
            pendingBatchCount: 2,
            pendingRecordCount: 200,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: true,
            importCatchUpComplete: false,
            discoveredRecordCount: 200,
            serverConfirmedRecordCount: 0,
            knownOpenRecordCount: 200
        )
        XCTAssertEqual(progress.update(with: growingUnknownHistory), 0.001)

        let truthfulBaseline = SyncStatusSnapshot(
            pendingBatchCount: 1,
            pendingRecordCount: 50,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: true,
            importCatchUpComplete: true,
            discoveredRecordCount: 200,
            serverConfirmedRecordCount: 150,
            knownOpenRecordCount: 50
        )
        XCTAssertEqual(progress.update(with: truthfulBaseline), 0.75)

        let legacyWithoutBaseline = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importCatchUpComplete: true,
            discoveredRecordCount: 100,
            serverConfirmedRecordCount: 90,
            knownOpenRecordCount: 10
        )
        var legacyProgress = ContinuedProcessingProgressTracker(
            startingAt: legacyWithoutBaseline
        )
        XCTAssertEqual(legacyProgress.update(with: legacyWithoutBaseline), 0.001)
    }

    func testContinuedProcessingUsesDurableLaneOpportunityMilestonesForFreshHistory() {
        let initial = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importOpportunityCompletedUnitCount: 0,
            importOpportunityTotalUnitCount: 10
        )
        var progress = ContinuedProcessingProgressTracker(startingAt: initial)
        XCTAssertEqual(progress.fractionCompleted, 0.001)

        let firstLaneStarted = SyncStatusSnapshot(
            pendingBatchCount: 1,
            pendingRecordCount: 100,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importOpportunityCompletedUnitCount: 1,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: firstLaneStarted), 0.1)

        let newlyDiscoveredQueue = SyncStatusSnapshot(
            pendingBatchCount: 3,
            pendingRecordCount: 300,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importOpportunityCompletedUnitCount: 1,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: newlyDiscoveredQueue), 0.1)

        let firstLaneComplete = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importOpportunityCompletedUnitCount: 2,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: firstLaneComplete), 0.2)

        let secondLaneComplete = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importOpportunityCompletedUnitCount: 4,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: secondLaneComplete), 0.4)
    }

    func testContinuedProcessingUsesBatchDrainForDeletionOnlyStartQueue() {
        let initial = SyncStatusSnapshot(
            pendingBatchCount: 7,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: true,
            importCatchUpComplete: true
        )
        var progress = ContinuedProcessingProgressTracker(startingAt: initial)
        XCTAssertEqual(progress.fractionCompleted, 0.001)
        let drained = SyncStatusSnapshot(
            pendingBatchCount: 1,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: true,
            importCatchUpComplete: true
        )

        XCTAssertEqual(progress.update(with: drained), 6.0 / 7.0, accuracy: 0.000_001)
    }

    func testStartedQueueAndLaneOpportunityProgressConservativelyGateEachOther() {
        let nineOfTenLaneUnits = SyncStatusSnapshot(
            pendingBatchCount: 7,
            pendingRecordCount: 700,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 9,
            importOpportunityTotalUnitCount: 10
        )
        var progress = ContinuedProcessingProgressTracker(startingAt: nineOfTenLaneUnits)
        XCTAssertEqual(progress.fractionCompleted, 0.001)

        let originalQueueDrained = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 9,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: originalQueueDrained), 0.9)

        let newlyDiscoveredQueue = SyncStatusSnapshot(
            pendingBatchCount: 3,
            pendingRecordCount: 300,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 10,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: newlyDiscoveredQueue), 0.9)

        let newQueueDrained = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 10,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: newQueueDrained), 0.999)
    }

    func testLegacyQueueOnlyDrainReservesCompletionForLaterLaneEvidence() {
        let legacyQueue = SyncStatusSnapshot(
            pendingBatchCount: 7,
            pendingRecordCount: 700,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 0,
            importOpportunityTotalUnitCount: 10
        )
        var progress = ContinuedProcessingProgressTracker(startingAt: legacyQueue)

        let legacyQueueDrained = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 0,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: legacyQueueDrained), 0.9)

        let firstLaneEvidenceWithNewQueue = SyncStatusSnapshot(
            pendingBatchCount: 3,
            pendingRecordCount: 300,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 1,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: firstLaneEvidenceWithNewQueue), 0.9)
        XCTAssertLessThan(progress.fractionCompleted, 0.999)

        let completedLaneEvidenceAndQueue = SyncStatusSnapshot(
            pendingBatchCount: 0,
            pendingRecordCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            importOpportunityCompletedUnitCount: 10,
            importOpportunityTotalUnitCount: 10
        )
        XCTAssertEqual(progress.update(with: completedLaneEvidenceAndQueue), 0.999)
    }

    @MainActor
    func testContinuedProcessingSessionReportsLegacyQueueDrainFromSevenHundredToOneHundred() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        for lane in SyncLane.allCases {
            initial.lanes[lane]?.importProgress = nil
        }
        var heartRate = initial.lanes[.heartRate] ?? .empty
        let pageID = UUID()
        let anchor = Data([7])
        heartRate.capturedAnchor = anchor
        heartRate.outbox = (0..<7).map { batchIndex in
            PendingPage(
                pageID: pageID,
                partIndex: batchIndex,
                partCount: 7,
                batch: AppleHealthBatch(
                    batchID: "continued-recovery-\(batchIndex)",
                    records: (0..<100).map { _ in
                        .quantity(makeQuantityRecord(uuid: UUID()))
                    }
                ),
                candidateAnchor: anchor,
                attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: TimeInterval(batchIndex + 1)),
                retryNotBefore: nil,
                lastErrorCode: nil
            )
        }
        initial.lanes[.heartRate] = heartRate
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let transport = BlockingAfterScriptedResultsTransport(
            leadingResults: (0..<6).map { _ in
                .accepted(makeReceipt(revision: 1, recordCount: 100))
            },
            blockedResult: .retryable(code: "server_busy", retryAfter: nil)
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        let session = FakeContinuedProcessingSession()

        let launch = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        await transport.waitUntilBlockedSubmissionStarted()
        let progressPublished = await waitForModelStatus(model) {
            $0.pendingBatchCount == 1 && $0.pendingRecordCount == 100
        }

        XCTAssertTrue(progressPublished)
        XCTAssertEqual(model.status.pendingBatchCount, 1)
        XCTAssertEqual(model.status.pendingRecordCount, 100)
        XCTAssertEqual(session.progressFractions.first, 0.001)
        XCTAssertEqual(
            try XCTUnwrap(session.progressFractions.last),
            6.0 / 7.0,
            accuracy: 0.000_001
        )
        XCTAssertTrue(session.completions.isEmpty)

        await transport.finishBlockedSubmission()
        await launch.value

        XCTAssertEqual(session.completions, [false])
    }

    @MainActor
    func testContinuedProcessingReceivesDurableCheckpointBeforeBatchReceipt() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var heartRate = initial.lanes[.heartRate] ?? .empty
        heartRate.capturedAnchor = Data([19])
        heartRate.outbox = [makePendingPage(
            batchID: "continued-durable-checkpoint",
            records: [.quantity(makeQuantityRecord())],
            anchor: Data([19])
        )]
        initial.lanes[.heartRate] = heartRate
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let relay = DurableWorkProgressRelay()
        let transport = DurableProgressBlockingTransport(reporter: relay)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            durableWorkProgressReporter: relay,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            durableWorkProgressRelay: relay,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        let session = FakeContinuedProcessingSession()

        let launch = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        await transport.waitUntilCheckpointReported()
        var checkpointReachedSystemProgress = false
        for _ in 0..<10_000 {
            if session.completedDurableUnitCounts == [1] {
                checkpointReachedSystemProgress = true
                break
            }
            await Task.yield()
        }

        XCTAssertTrue(checkpointReachedSystemProgress)
        XCTAssertEqual(session.completedDurableUnitCounts, [1])
        XCTAssertTrue(session.completions.isEmpty)
        let stateWhileBlocked = await store.snapshot()
        XCTAssertEqual(stateWhileBlocked.lanes[.heartRate]?.outbox.count, 1)

        await transport.finish(with: .retryable(code: "server_busy", retryAfter: nil))
        await launch.value

        let finalState = await store.snapshot()
        XCTAssertEqual(finalState.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(
            session.completedDurableUnitCounts.count,
            SyncLane.allCases.count
        )
        XCTAssertTrue(session.completedDurableUnitCounts.allSatisfy { $0 == 1 })
        XCTAssertEqual(session.completions, [false])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    @MainActor
    func testContinuedProcessingExpirationStopsAfterDurableInFlightReceipt() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let credentials = MemoryCredentialStore(credential: try credential())
        let first = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        )
        let second = CapturedPage(
            records: [.quantity(makeQuantityRecord(
                uuid: UUID(uuidString: "73737373-7373-4373-8373-737373737373")!
            ))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )
        let health = ObserverPagingHealthData(pages: [first, second])
        let transport = ControlledTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        await model.load()
        await model.authorizeAndSync()
        let session = FakeContinuedProcessingSession()

        let launch = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        await transport.waitUntilFirstSubmission()
        session.expire()
        await transport.completeFirst(with: .accepted(makeReceipt(revision: 1)))
        await launch.value

        let state = await store.snapshot()
        let readCount = health.readCount()
        let submissionCount = await transport.numberOfSubmissions()
        XCTAssertTrue(state.syncEnabled)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(submissionCount, 1)
        XCTAssertEqual(session.completions, [false])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    @MainActor
    func testContinuedProcessingExpirationCompletesOnlyAfterAcceptedReceiptCommit() async throws {
        let store = BlockingAcceptedReceiptCommitStateStore(
            .empty(installationID: fixedInstallationID)
        )
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = ObserverPagingHealthData(pages: [CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        await model.load()
        await model.authorizeAndSync()
        let session = FakeContinuedProcessingSession()

        let launch = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        await store.waitUntilAcceptedReceiptCommitIsBlocked()

        XCTAssertTrue(session.completions.isEmpty)
        var state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)

        session.expire()

        XCTAssertTrue(session.completions.isEmpty)
        await store.allowAcceptedReceiptCommit()
        await launch.value

        state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(session.completions, [false])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    func testContinuedProcessingCompletionGateFailsClosedWhenAlreadyExpired() {
        let gate = ContinuedProcessingCompletionGate()

        XCTAssertTrue(gate.expire())
        XCTAssertEqual(gate.complete(requestedSuccess: true), false)
        XCTAssertTrue(gate.isExpired)
        XCTAssertTrue(gate.isCompleted)
        XCTAssertNil(gate.complete(requestedSuccess: true))
    }

    func testContinuedProcessingCompletionGateAtomicallyResolvesExpirationRace() async {
        for _ in 0..<1_000 {
            let gate = ContinuedProcessingCompletionGate()
            let expiration = Task.detached { gate.expire() }
            let completion = Task.detached { gate.complete(requestedSuccess: true) }

            let expirationWon = await expiration.value
            let completionResult = await completion.value

            if expirationWon {
                XCTAssertEqual(completionResult, false)
            } else {
                XCTAssertEqual(completionResult, true)
            }
            XCTAssertTrue(gate.isCompleted)
            XCTAssertEqual(gate.isExpired, expirationWon)
        }
    }

    @MainActor
    func testContinuedProcessingSuccessFailsClosedAcrossPauseGenerationChange() {
        let completeStatus = SyncStatusSnapshot(
            pendingBatchCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importCatchUpComplete: true
        )

        XCTAssertTrue(AppModel.continuedProcessingSucceeded(
            isExpired: false,
            outcome: .completedAllLanes,
            persistedSyncEnabled: true,
            controlGenerationAtStart: 7,
            currentControlGeneration: 7,
            isPauseActionRequested: false,
            status: completeStatus
        ))
        XCTAssertFalse(AppModel.continuedProcessingSucceeded(
            isExpired: false,
            outcome: .completedAllLanes,
            persistedSyncEnabled: true,
            controlGenerationAtStart: 7,
            currentControlGeneration: 8,
            isPauseActionRequested: false,
            status: completeStatus
        ))
        XCTAssertFalse(AppModel.continuedProcessingSucceeded(
            isExpired: false,
            outcome: .completedAllLanes,
            persistedSyncEnabled: true,
            controlGenerationAtStart: 7,
            currentControlGeneration: 7,
            isPauseActionRequested: true,
            status: completeStatus
        ))
    }

    @MainActor
    func testPreExpiredContinuedProcessingLaunchCompletesFalse() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        let session = FakeContinuedProcessingSession()
        session.expire()

        await scheduler.launch(session: session)

        XCTAssertEqual(session.completions, [false])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    @MainActor
    func testLoadAndContinuedProcessingLaunchShareOneSynchronizationFlight() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [makePendingPage(
            batchID: "single-flight",
            records: [.quantity(makeQuantityRecord())],
            anchor: Data([1])
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let transport = ControlledTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()

        let loading = Task { @MainActor in await model.load() }
        await transport.waitUntilFirstSubmission()
        let session = FakeContinuedProcessingSession()
        let continued = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        let joinedFlightPublished = await waitForModelStatus(model) {
            $0.pendingBatchCount == 1 && $0.isSynchronizing
        }

        XCTAssertTrue(joinedFlightPublished)
        let submissionsWhileJoined = await transport.numberOfSubmissions()
        XCTAssertEqual(submissionsWhileJoined, 1)
        await transport.completeFirst(with: .accepted(makeReceipt(revision: 1)))
        await loading.value
        await continued.value

        let state = await store.snapshot()
        let finalSubmissionCount = await transport.numberOfSubmissions()
        XCTAssertEqual(finalSubmissionCount, 1)
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertEqual(session.completions, [true])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    @MainActor
    func testCancellingLoadWaiterDoesNotCancelJoinedContinuedSynchronization() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([20])
        lane.outbox = [makePendingPage(
            batchID: "single-flight-cancelled-load",
            records: [.quantity(makeQuantityRecord())],
            anchor: Data([20])
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = FakeHealthData(pages: [])
        let transport = ControlledTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()

        let loading = Task { @MainActor in await model.load() }
        await transport.waitUntilFirstSubmission()
        let session = FakeContinuedProcessingSession()
        let continued = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        var bothWaitersJoined = false
        for _ in 0..<10_000 {
            if model.debugSynchronizationWaiterCount() == 2 {
                bothWaitersJoined = true
                break
            }
            await Task.yield()
        }
        XCTAssertTrue(bothWaitersJoined)

        loading.cancel()
        await loading.value
        XCTAssertEqual(model.debugSynchronizationWaiterCount(), 1)
        let stateBeforeReceipt = await store.snapshot()
        XCTAssertEqual(stateBeforeReceipt.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertTrue(session.completions.isEmpty)

        await transport.completeFirst(with: .accepted(makeReceipt(revision: 1)))
        await continued.value

        let state = await store.snapshot()
        let submissionCount = await transport.numberOfSubmissions()
        XCTAssertEqual(submissionCount, 1)
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        XCTAssertTrue(state.lanes.values.allSatisfy {
            $0.importProgress?.catchUpComplete == true
        })
        XCTAssertEqual(session.completions, [true])
        XCTAssertEqual(model.debugSynchronizationWaiterCount(), 0)
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    @MainActor
    func testNewLoadWaitsForCancelledClosingFlightThenStartsFreshPass() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [makePendingPage(
            batchID: "closing-flight-restart",
            records: [.quantity(makeQuantityRecord())],
            anchor: Data([1])
        )]
        initial.lanes[.heartRate] = lane
        let store = BlockingAcceptedReceiptCommitStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = ObserverPagingHealthData(pages: [])
        let transport = ScriptedTransport(results: [
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        let session = FakeContinuedProcessingSession()

        let continued = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        await store.waitUntilAcceptedReceiptCommitIsBlocked()
        session.expire()

        let loading = Task { @MainActor in await model.load() }
        await Task.yield()
        XCTAssertEqual(model.debugSynchronizationWaiterCount(), 1)

        await store.allowAcceptedReceiptCommit()
        await continued.value
        await loading.value

        let state = await store.snapshot()
        let submissionCount = await transport.submittedBatches().count
        XCTAssertEqual(session.completions, [false])
        XCTAssertEqual(submissionCount, 1)
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        XCTAssertTrue(state.lanes.values.allSatisfy {
            $0.importProgress?.catchUpComplete == true
        })
        XCTAssertEqual(health.readCount(), SyncLane.allCases.count)
        XCTAssertEqual(model.debugSynchronizationWaiterCount(), 0)
    }

    @MainActor
    func testPausingRunningContinuedProcessingCommitsOnlyInFlightReceipt() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([2])
        lane.outbox = [
            makePendingPage(
                batchID: "continued-in-flight",
                records: [.quantity(makeQuantityRecord())],
                anchor: Data([1]),
                stagedAt: 1
            ),
            makePendingPage(
                batchID: "continued-must-remain",
                records: [.quantity(makeQuantityRecord(
                    uuid: UUID(uuidString: "12121212-1212-4212-8212-121212121212")!
                ))],
                anchor: Data([2]),
                stagedAt: 2
            )
        ]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let transport = ControlledTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        let session = FakeContinuedProcessingSession()

        let launch = Task { @MainActor in
            await scheduler.launch(session: session)
        }
        await transport.waitUntilFirstSubmission()
        XCTAssertTrue(model.canPauseSynchronization)
        await model.disableSynchronization()
        await transport.completeFirst(with: .accepted(makeReceipt(revision: 1)))
        await launch.value

        let state = await store.snapshot()
        let submissionCount = await transport.numberOfSubmissions()
        XCTAssertFalse(state.syncEnabled)
        XCTAssertEqual(scheduler.cancelCount, 1)
        XCTAssertEqual(submissionCount, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(
            state.lanes[.heartRate]?.outbox.first?.batch.batchID,
            "continued-must-remain"
        )
        XCTAssertEqual(session.completions, [false])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    @MainActor
    func testDeletionOnlyPendingBatchCannotCompleteContinuedProcessingSuccessfully() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [makePendingPage(
            batchID: "deletion-only",
            records: [.deleted(DeletedRecord(uuid: UUID(), objectKind: .quantity))],
            anchor: Data([1])
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let transport = ScriptedTransport(results: [
            .retryable(code: "server_busy", retryAfter: nil)
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        let session = FakeContinuedProcessingSession()

        await scheduler.launch(session: session)

        let state = await store.snapshot()
        XCTAssertEqual(model.status.pendingBatchCount, 1)
        XCTAssertEqual(model.status.pendingRecordCount, 0)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(session.progressFractions.first, 0.001)
        XCTAssertEqual(session.completions, [false])
    }

    @MainActor
    func testEmptyQueueWithHealthReadErrorCannotCompleteContinuedProcessingSuccessfully() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FailingReadHealthData(error: .protectedDataUnavailable),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )
        let scheduler = FakeContinuedProcessingScheduler()
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            continuedProcessingScheduler: scheduler,
            progressRefreshInterval: .zero
        )
        model.registerObserversAtLaunch()
        let session = FakeContinuedProcessingSession()

        await scheduler.launch(session: session)

        XCTAssertEqual(model.status.pendingBatchCount, 0)
        XCTAssertFalse(model.status.errorCodes.isEmpty)
        XCTAssertEqual(session.completions, [false])
        XCTAssertFalse(model.isSyncActionRequested)
        XCTAssertFalse(model.isWorking)
    }

    func testObserverCompletesAfterAllDurableAnchorPagesButBeforeUploadStart() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = try credential().destinationID
        let store = BlockingCaptureCommitStateStore(initial)
        let first = makeQuantityRecord()
        let second = makeQuantityRecord(
            uuid: UUID(uuidString: "18181818-1818-4818-8818-181818181818")!
        )
        let health = ObserverPagingHealthData(pages: [
            CapturedPage(
                records: [.quantity(first)],
                candidateAnchor: Data([1]),
                healthKitChangeCount: 1
            ),
            CapturedPage(
                records: [.quantity(second)],
                candidateAnchor: Data([2]),
                healthKitChangeCount: 1
            )
        ])
        let probe = ObserverOrderingProbe()
        let transport = ObserverOrderingTransport(
            result: .accepted(makeReceipt(revision: 1)),
            probe: probe
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        engine.startObservers()

        let completion = expectation(description: "observer completion")
        health.trigger(.heartRate) {
            probe.recordCompletion(
                state: store.snapshot(),
                readCount: health.readCount()
            )
            completion.fulfill()
        }

        await store.waitUntilCaptureCommitIsBlocked()
        XCTAssertTrue(probe.snapshot().events.isEmpty)
        XCTAssertEqual(health.readCount(), 1)
        store.allowCaptureCommit()
        await fulfillment(of: [completion], timeout: 1)
        await transport.waitUntilFirstSubmission()

        let completionSnapshot = probe.snapshot()
        let capturedAtCompletion = try XCTUnwrap(completionSnapshot.stateAtCompletion)
        XCTAssertEqual(capturedAtCompletion.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertNil(capturedAtCompletion.lanes[.heartRate]?.acknowledgedAnchor)
        XCTAssertEqual(capturedAtCompletion.lanes[.heartRate]?.outbox.count, 2)
        XCTAssertEqual(completionSnapshot.readCountAtCompletion, 3)
        XCTAssertEqual(Array(completionSnapshot.events.prefix(2)), ["completion", "upload"])
    }

    func testObserverRetriesSupersededCaptureBeforeCompleting() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = try credential().destinationID
        let store = MemoryStateStore(initial)
        let first = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        )
        let second = CapturedPage(
            records: [.quantity(makeQuantityRecord(
                uuid: UUID(uuidString: "28282828-2828-4828-8828-282828282828")!
            ))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )
        let health = SupersededObserverHealthData(first: first, second: second)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: ScriptedTransport(results: [
                .accepted(makeReceipt(revision: 1)),
                .accepted(makeReceipt(revision: 2))
            ]),
            makeUUID: fixedUUIDFactory()
        )
        engine.startObservers()

        let completion = expectation(description: "observer completion after superseded capture")
        completion.assertForOverFulfill = true
        let probe = ObserverOrderingProbe()
        let completionPlaceholderState = initial
        health.trigger(.heartRate) {
            probe.recordCompletion(
                state: completionPlaceholderState,
                readCount: health.readCount()
            )
            completion.fulfill()
        }

        await health.waitUntilFirstReadStarted()
        let competingOutcome = await engine.capture(.heartRate)
        XCTAssertEqual(competingOutcome, .staged(recordCount: 1, batchCount: 1))
        var state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertTrue(probe.snapshot().events.isEmpty)

        health.releaseFirstRead()
        await fulfillment(of: [completion], timeout: 1)

        state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(probe.snapshot().readCountAtCompletion, 4)
        XCTAssertEqual(probe.snapshot().events, ["completion"])
    }

    func testObserverDoesNotCompleteAtPageWindowBeforeNextAnchorIsDurable() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = try credential().destinationID
        let store = MemoryStateStore(initial)
        let pages = (1...201).map { index in
            CapturedPage(
                records: [.quantity(makeQuantityRecord(uuid: UUID()))],
                candidateAnchor: Data(String(index).utf8),
                healthKitChangeCount: 1
            )
        }
        let health = ObserverPagingHealthData(pages: pages)
        let transport = ControlledTransport(
            subsequentResult: .accepted(makeReceipt(revision: 1))
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        engine.startObservers()

        let completion = expectation(description: "observer completion after page 201")
        let probe = ObserverOrderingProbe()
        let completionPlaceholderState = initial
        health.trigger(.heartRate) {
            probe.recordCompletion(
                state: completionPlaceholderState,
                readCount: health.readCount()
            )
            completion.fulfill()
        }

        await transport.waitUntilFirstSubmission()
        XCTAssertTrue(probe.snapshot().events.isEmpty)
        XCTAssertEqual(health.readCount(), 200)

        await transport.completeFirst(with: .accepted(makeReceipt(revision: 1)))
        await fulfillment(of: [completion], timeout: 2)

        let completionSnapshot = probe.snapshot()
        let stateAtCompletion = await store.snapshot()
        XCTAssertEqual(
            stateAtCompletion.lanes[.heartRate]?.capturedAnchor,
            Data("201".utf8)
        )
        XCTAssertEqual(completionSnapshot.readCountAtCompletion, 202)
    }

    @MainActor
    func testAppModelReceivesLiveObserverSynchronizationProgress() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let health = ObserverPagingHealthData(pages: [])
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([5]),
            healthKitChangeCount: 1
        )
        let transport = BlockingProgressTransport(
            result: .accepted(makeReceipt(revision: 1))
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            progressRefreshInterval: .zero
        )
        await model.load()
        model.registerObserversAtLaunch()
        health.append(page)

        health.trigger(.heartRate) {}
        await transport.waitUntilSubmissionStarted()

        let activeProgressVisible = await waitForModelStatus(model) {
            $0.isSynchronizing && $0.pendingBatchCount == 1
        }
        XCTAssertTrue(activeProgressVisible)
        XCTAssertEqual(model.status.acceptedBatchCountSinceLaunch, 0)
        XCTAssertTrue(model.canPauseSynchronization)
        XCTAssertTrue(model.configurationActionsBlocked)

        await transport.finishSubmission()

        let completedProgressVisible = await waitForModelStatus(model) {
            !$0.isSynchronizing
                && $0.pendingBatchCount == 0
                && $0.acceptedBatchCountSinceLaunch == 1
                && $0.acceptedRecordCountSinceLaunch == 1
        }
        XCTAssertTrue(completedProgressVisible)
    }

    @MainActor
    func testAppModelCanPauseBlockedExplicitSyncWithoutEnablingConfigurationActions() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([4])
        lane.acknowledgedAnchor = Data([3])
        initial.lanes[.heartRate] = lane
        let pending = PendingPage(
            pageID: UUID(uuidString: "47474747-4747-4747-8747-474747474747")!,
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "paused-before-request",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([4]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )
        let store = MemoryStateStore(initial)
        let credentials = MemoryCredentialStore(credential: try credential())
        let transport = BlockingPacedTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )
        let model = AppModel(
            credentialStore: credentials,
            engine: engine,
            progressRefreshInterval: .zero
        )
        await model.load()
        try await store.update { state in
            var lane = state.lanes[.heartRate] ?? .empty
            lane.outbox = [pending]
            state.lanes[.heartRate] = lane
        }

        let synchronization = Task { @MainActor in await model.synchronize() }
        await transport.waitUntilPermitWaitStarted()

        XCTAssertTrue(model.isWorking)
        XCTAssertTrue(model.isSyncActionRequested)
        XCTAssertTrue(model.canPauseSynchronization)
        XCTAssertTrue(model.configurationActionsBlocked)

        await model.disableSynchronization()

        XCTAssertFalse(model.syncEnabled)
        XCTAssertTrue(model.isWorking)
        XCTAssertFalse(model.canPauseSynchronization)
        XCTAssertTrue(model.configurationActionsBlocked)
        let replacementToken = String(repeating: "r", count: 32)
        model.replacementTokenText = replacementToken
        await model.rotateToken()
        XCTAssertEqual(model.replacementTokenText, replacementToken)

        await transport.releasePermit()
        await synchronization.value

        let state = await store.snapshot()
        let requestCount = await transport.requestCount()
        XCTAssertFalse(model.isWorking)
        XCTAssertFalse(state.syncEnabled)
        XCTAssertEqual(requestCount, 0)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([4]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([3]))
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
    }

    func testPausingSynchronizationPreservesAnchorsAndPendingBatches() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([4])
        lane.acknowledgedAnchor = Data([3])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(batchID: "paused", records: [.quantity(makeQuantityRecord())]),
            candidateAnchor: Data([4]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let engine = makeEngine(store: store, pages: [], results: [])

        try await engine.disableSynchronization()

        let state = await store.snapshot()
        XCTAssertFalse(state.syncEnabled)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([4]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([3]))
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
    }

    func testPauseDuringUploadCommitsInFlightReceiptButStartsNoNextRequest() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([2])
        lane.outbox = [
            PendingPage(
                pageID: UUID(), partIndex: 0, partCount: 1,
                batch: AppleHealthBatch(
                    batchID: "in-flight",
                    records: [.quantity(makeQuantityRecord())]
                ),
                candidateAnchor: Data([1]), attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 1), retryNotBefore: nil,
                lastErrorCode: nil
            ),
            PendingPage(
                pageID: UUID(), partIndex: 0, partCount: 1,
                batch: AppleHealthBatch(
                    batchID: "must-stay-pending",
                    records: [.quantity(makeQuantityRecord(
                        uuid: UUID(uuidString: "12121212-1212-4212-8212-121212121212")!
                    ))]
                ),
                candidateAnchor: Data([2]), attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 2), retryNotBefore: nil,
                lastErrorCode: nil
            )
        ]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = ControlledTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        async let synchronizing: Void = engine.synchronize(.heartRate)
        await transport.waitUntilFirstSubmission()
        try await engine.disableSynchronization()
        await transport.completeFirst(with: .accepted(makeReceipt(revision: 1)))
        await synchronizing

        let state = await store.snapshot()
        XCTAssertFalse(state.syncEnabled)
        let submissionCount = await transport.numberOfSubmissions()
        XCTAssertEqual(submissionCount, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(
            state.lanes[.heartRate]?.outbox.first?.batch.batchID,
            "must-stay-pending"
        )
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
    }

    func testPauseDuringSeriesUploadStartsNoSecondChunkOrParentRequest() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        let series = makeQuantityRecord(
            uuid: UUID(uuidString: "34343434-3434-4434-8434-343434343434")!,
            count: 4_001,
            seriesRef: QuantitySeriesReference()
        )
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "pause-series-mid-upload",
                records: [.quantity(series)]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = PauseAwareSeriesTransport()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        async let flushing: Void = engine.flushPendingUploads()
        await transport.waitUntilFirstChunkStarted()
        try await engine.disableSynchronization()
        await transport.finishFirstChunk()
        await flushing

        let state = await store.snapshot()
        let requestEvents = await transport.requestEvents()
        XCTAssertFalse(state.syncEnabled)
        XCTAssertEqual(requestEvents, ["chunk-0"])
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.attemptCount, 0)
        XCTAssertNil(state.lanes[.heartRate]?.outbox.first?.retryNotBefore)
        XCTAssertNil(state.lanes[.heartRate]?.outbox.first?.lastErrorCode)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
        XCTAssertNil(state.lanes[.heartRate]?.acknowledgedAnchor)
    }

    func testPauseWhileCredentialLoadIsSuspendedStartsNoReadOrUpload() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let credentialStore = BlockingCredentialStore(credential: try credential())
        let health = ObservableHealthData(page: CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        ))
        let transport = ScriptedTransport(results: [])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        async let synchronizing: Void = engine.synchronize(.heartRate)
        await credentialStore.waitUntilLoadStarted()
        try await engine.disableSynchronization()
        await credentialStore.releaseLoad()
        await synchronizing

        let reads = await health.readCount()
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(submissions.isEmpty)
    }

    func testSynchronizationYieldsAndContinuesBeyondTwoHundredPages() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        let store = MemoryStateStore(initial)
        let pages = (1...201).map { index in
            let suffix = String(format: "%012x", index)
            let uuid = UUID(uuidString: "00000000-0000-4000-8000-\(suffix)")!
            return CapturedPage(
                records: [.quantity(makeQuantityRecord(uuid: uuid))],
                candidateAnchor: withUnsafeBytes(of: UInt32(index).bigEndian) { Data($0) },
                healthKitChangeCount: 1
            )
        }
        let transport = ScriptedTransport(
            results: Array(repeating: .accepted(makeReceipt(revision: 1)), count: pages.count)
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: pages),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let submissions = await transport.submittedBatches()
        let state = await store.snapshot()
        XCTAssertEqual(submissions.count, 201)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, pages.last?.candidateAnchor)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
    }

    func testOutboxByteBudgetStopsBeforeAdvancingAnchor() async throws {
        let points = Array(repeating: QuantitySeriesPoint(
            value: 72,
            startAt: "2026-08-02T08:00:00.000Z",
            endAt: "2026-08-02T08:00:01.000Z"
        ), count: 100)
        let page = CapturedPage(
            records: [.quantity(makeQuantityRecord(count: points.count, series: points))],
            candidateAnchor: Data([4]),
            healthKitChangeCount: 1
        )
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [page]),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory(),
            maximumPersistedOutboxBytes: 1_000
        )

        let outcome = await engine.capture(.heartRate)

        let state = await store.snapshot()
        XCTAssertEqual(outcome, .blocked(code: "outbox_byte_capacity_reached"))
        XCTAssertNil(state.lanes[.heartRate]?.capturedAnchor)
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.discoveredRecordCount, 0)
        XCTAssertEqual(state.lanes[.heartRate]?.importProgress?.knownOpenRecordCount, 0)
    }

    func testOversizedIndividualRecordStopsBeforeAdvancingAnchor() async throws {
        let oversized = quantityRecordWithSyncIdentifier(
            String(repeating: "x", count: AppleHealthContract.maximumIndividualRecordBytes)
        )
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let engine = makeEngine(
            store: store,
            pages: [CapturedPage(
                records: [.quantity(oversized)],
                candidateAnchor: Data([8]),
                healthKitChangeCount: 1
            )],
            results: []
        )

        let outcome = await engine.capture(.heartRate)

        let state = await store.snapshot()
        XCTAssertEqual(outcome, .blocked(code: "record_exceeds_transport_limit"))
        XCTAssertNil(state.lanes[.heartRate]?.capturedAnchor)
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
    }

    func testImmutableReceiptsDoNotGrowRevisionOrTerminalState() async throws {
        let quantity = makeQuantityRecord()
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let transport = ScriptedTransport(results: [
            .accepted(makeReceipt(revision: 1)),
            .accepted(makeReceipt(revision: 2))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [
                CapturedPage(
                    records: [.quantity(quantity)],
                    candidateAnchor: Data([1]),
                    healthKitChangeCount: 1
                ),
                CapturedPage(
                    records: [.deleted(DeletedRecord(uuid: quantity.uuid, objectKind: .quantity))],
                    candidateAnchor: Data([2]),
                    healthKitChangeCount: 1
                )
            ]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        _ = await engine.capture(.heartRate)
        await engine.flush(.heartRate)
        _ = await engine.capture(.heartRate)
        await engine.flush(.heartRate)

        let state = await store.snapshot()
        XCTAssertTrue(state.serverRevisions.isEmpty)
        XCTAssertTrue(state.terminalObjects.isEmpty)
    }

    func testDeletedQuantityCleansOrphanedSeriesEvidenceWithoutPointCount() async throws {
        let sampleUUID = UUID(uuidString: "45454545-4545-4545-8545-454545454545")!
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let transport = CleanupScriptedTransport(
            result: .accepted(makeReceipt(revision: 1)),
            cleanupFailures: [[]]
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [CapturedPage(
                records: [.deleted(DeletedRecord(
                    uuid: sampleUUID,
                    objectKind: .quantity
                ))],
                candidateAnchor: Data([1]),
                healthKitChangeCount: 1
            )]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        let captureOutcome = await engine.capture(.heartRate)
        XCTAssertEqual(captureOutcome, .staged(recordCount: 1, batchCount: 1))

        let cleanupReferences = await transport.cleanupReferences()
        XCTAssertEqual(cleanupReferences, [[SeriesCleanupReference(
            sampleUUID: sampleUUID,
            expectedPointCount: nil
        )]])
        let state = await store.snapshot()
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
    }

    func testDeletedQuantityDefersCleanupWhileItsSeriesParentIsStillPending() async throws {
        let sampleUUID = UUID(uuidString: "56565656-5656-4656-8656-565656565656")!
        let series = makeQuantityRecord(
            uuid: sampleUUID,
            count: 2,
            seriesRef: QuantitySeriesReference()
        )
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(), partIndex: 0, partCount: 1,
            batch: AppleHealthBatch(batchID: "series-before-delete", records: [.quantity(series)]),
            candidateAnchor: Data([1]), attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1), retryNotBefore: nil,
            lastErrorCode: nil
        )]
        lane.capturedAnchor = Data([1])
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = CleanupScriptedTransport(
            result: .accepted(makeReceipt(revision: 1)),
            cleanupFailures: [[]]
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: [CapturedPage(
                records: [.deleted(DeletedRecord(
                    uuid: sampleUUID,
                    objectKind: .quantity
                ))],
                candidateAnchor: Data([2]),
                healthKitChangeCount: 1
            )]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        _ = await engine.capture(.heartRate)
        let cleanupBeforeAcceptance = await transport.cleanupReferences()
        XCTAssertTrue(cleanupBeforeAcceptance.isEmpty)

        await engine.flush(.heartRate)

        let cleanupReferences = await transport.cleanupReferences()
        XCTAssertEqual(cleanupReferences, [[SeriesCleanupReference(
            sampleUUID: sampleUUID,
            expectedPointCount: 2
        )]])
        let finalState = await store.snapshot()
        XCTAssertTrue(finalState.pendingSeriesCleanup.isEmpty)
        XCTAssertTrue(finalState.lanes[.heartRate]?.outbox.isEmpty == true)
    }

    func testPartialStaleRereadKeepsRefreshedRecordAndDropsOnlyExplicitDeletion() async throws {
        let kept = makeWorkoutRecord(
            uuid: UUID(uuidString: "13131313-1313-4313-8313-131313131313")!
        )
        let missing = makeWorkoutRecord(
            uuid: UUID(uuidString: "14141414-1414-4414-8414-141414141414")!
        )
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        var lane = initial.lanes[.workouts] ?? .empty
        lane.capturedAnchor = Data([2])
        lane.outbox = [
            PendingPage(
                pageID: UUID(), partIndex: 0, partCount: 1,
                batch: AppleHealthBatch(batchID: "stale-pair", records: [
                    .workout(kept), .workout(missing)
                ]),
                candidateAnchor: Data([1]), attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 1), retryNotBefore: nil,
                lastErrorCode: nil
            ),
            PendingPage(
                pageID: UUID(), partIndex: 0, partCount: 1,
                batch: AppleHealthBatch(batchID: "later-delete", records: [
                    .deleted(DeletedRecord(uuid: missing.uuid, objectKind: .workout))
                ]),
                candidateAnchor: Data([2]), attemptCount: 0,
                stagedAt: Date(timeIntervalSince1970: 2), retryNotBefore: nil,
                lastErrorCode: nil
            )
        ]
        initial.lanes[.workouts] = lane
        let store = MemoryStateStore(initial)
        let transport = ScriptedTransport(results: [
            .stale([
                RevisionHint(ordinal: 0, expectedBaseRevision: 2, disposition: "reread_and_retry"),
                RevisionHint(ordinal: 1, expectedBaseRevision: 3, disposition: "reread_and_retry")
            ]),
            .accepted(makeReceipt(revision: 3)),
            .accepted(makeReceipt(revision: 4))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: SelectiveRefreshHealthData(missingUUID: missing.uuid),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.flush(.workouts)

        let submissions = await transport.submittedBatches()
        XCTAssertEqual(submissions.count, 3)
        guard case .workout(let retried) = submissions[1].records.first else {
            return XCTFail("expected retained refreshed workout")
        }
        XCTAssertEqual(submissions[1].records.count, 1)
        XCTAssertEqual(retried.uuid, kept.uuid)
        XCTAssertEqual(retried.baseRevision, 2)
        let state = await store.snapshot()
        XCTAssertTrue(state.lanes[.workouts]?.outbox.isEmpty == true)
    }

    func testDestinationMismatchPreventsHealthReadAndTransport() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = try credential().destinationID
        let store = MemoryStateStore(initial, bindDestination: false)
        let other = try CompanionCredential(
            endpoint: URL(string: "https://other.invalid")!,
            bearerToken: String(repeating: "z", count: 32)
        )
        let health = ObservableHealthData(page: CapturedPage(
            records: [.quantity(makeQuantityRecord())],
            candidateAnchor: Data([1]),
            healthKitChangeCount: 1
        ))
        let transport = ScriptedTransport(results: [])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: other),
            healthData: health,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let reads = await health.readCount()
        let submissions = await transport.submittedBatches()
        let state = await store.snapshot()
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(submissions.isEmpty)
        XCTAssertEqual(state.lanes[.heartRate]?.lastErrorCode, "destination_binding_mismatch")
    }

    func testConfigureRotateAndResetKeepDestinationRulesExplicit() async throws {
        let store = MemoryStateStore(
            .empty(installationID: fixedInstallationID),
            bindDestination: false
        )
        let credentialStore = MemoryCredentialStore(credential: nil)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )
        let original = try credential()

        try await engine.configureInitial(original)
        var state = await store.snapshot()
        var storedCredential = try await credentialStore.load()
        XCTAssertEqual(state.destinationID, original.destinationID)
        XCTAssertEqual(storedCredential?.endpoint, original.endpoint)

        let replacementToken = String(repeating: "r", count: 32)
        try await engine.rotateBearerToken(replacementToken)
        storedCredential = try await credentialStore.load()
        XCTAssertEqual(storedCredential?.bearerToken, replacementToken)
        XCTAssertEqual(storedCredential?.endpoint, original.endpoint)

        try await engine.resetConfigurationForNewDestination()
        state = await store.snapshot()
        XCTAssertNotEqual(state.installationID, fixedInstallationID)
        XCTAssertNil(state.destinationID)
        XCTAssertTrue(state.isDestinationPristine)
        storedCredential = try await credentialStore.load()
        XCTAssertNil(storedCredential)
    }

    func testPersistedRateLimitWakeWaitsUntilDueThenFlushesAndResumesCapture() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 1_000))
        let deadline = Date(timeIntervalSince1970: 1_010)
        let sleeper = RetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.acknowledgedAnchor = Data([0])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "rate-limited-before-relaunch",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 900),
            retryNotBefore: deadline,
            lastErrorCode: "rate_limited"
        )]
        lane.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let health = FakeHealthData(pages: [CapturedPage(
            records: [.quantity(makeQuantityRecord(uuid: UUID()))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [
            .accepted(makeReceipt(revision: 1)),
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        let wakeWasArmed = await waitUntil { sleeper.pendingCount() == 1 }
        XCTAssertTrue(wakeWasArmed)
        XCTAssertEqual(sleeper.recordedDelays(), [10])
        let submissionsBeforeWake = await transport.submittedBatches()
        let readsBeforeWake = await health.readCount()
        XCTAssertTrue(submissionsBeforeWake.isEmpty)
        XCTAssertEqual(readsBeforeWake, 0)

        clock.set(deadline)
        sleeper.fireNext()
        let wakeCompleted = await waitUntil {
            let state = await store.snapshot()
            return await transport.submittedBatches().count == 2
                && state.lanes[.heartRate]?.capturedAnchor == Data([2])
                && state.lanes[.heartRate]?.acknowledgedAnchor == Data([2])
                && state.lanes[.heartRate]?.outbox.isEmpty == true
        }
        XCTAssertTrue(wakeCompleted)

        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
    }

    func testRelaunchImmediatelyRetriesOverduePersistedBackoff() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "overdue-at-relaunch",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 900),
            retryNotBefore: Date(timeIntervalSince1970: 990),
            lastErrorCode: "rate_limited",
            serverAcceptanceRecorded: false
        )]
        lane.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            now: { Date(timeIntervalSince1970: 1_000) },
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let state = await store.snapshot()
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(submissions.map(\.batchID), ["overdue-at-relaunch"])
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
    }

    func testSupersededRetryWakeCannotExecuteNewerDeadlineEarly() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 4_000))
        let firstDeadline = Date(timeIntervalSince1970: 4_010)
        let secondDeadline = Date(timeIntervalSince1970: 4_020)
        let sleeper = UncancellableRetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "rescheduled-rate-limit",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 3_900),
            retryNotBefore: firstDeadline,
            lastErrorCode: "rate_limited",
            serverAcceptanceRecorded: false
        )]
        lane.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        let firstWakeArmed = await waitUntil { sleeper.pendingCount() == 1 }
        XCTAssertTrue(firstWakeArmed)
        try await store.update { state in
            var lane = state.lanes[.heartRate] ?? .empty
            lane.outbox[0].retryNotBefore = secondDeadline
            state.lanes[.heartRate] = lane
        }
        await engine.synchronize(.heartRate)
        let replacementWakeArmed = await waitUntil { sleeper.pendingCount() == 2 }
        XCTAssertTrue(replacementWakeArmed)

        clock.set(firstDeadline)
        sleeper.fireNext()
        for _ in 0..<100 { await Task.yield() }
        let submissionsAfterStaleWake = await transport.submittedBatches()
        XCTAssertTrue(submissionsAfterStaleWake.isEmpty)

        clock.set(secondDeadline)
        sleeper.fireNext()
        let retriedAtNewDeadline = await waitUntil {
            await store.snapshot().lanes[.heartRate]?.outbox.isEmpty == true
        }
        XCTAssertTrue(retriedAtNewDeadline)
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(submissions.count, 1)
        let state = await store.snapshot()
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
    }

    func testDueRetryRearmsAfterOneOffLocalStateFailure() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 5_000))
        let deadline = Date(timeIntervalSince1970: 5_010)
        let sleeper = RetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "retry-survives-local-store-failure",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 4_900),
            retryNotBefore: deadline,
            lastErrorCode: "rate_limited",
            serverAcceptanceRecorded: false
        )]
        lane.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = lane
        let store = FailOnceStateStore(initial)
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        let initialWakeArmed = await waitUntil { sleeper.pendingCount() == 1 }
        XCTAssertTrue(initialWakeArmed)
        await store.failOnce(afterSuccessfulLoads: 1)
        clock.set(deadline)
        sleeper.fireNext()

        let fallbackWakeArmed = await waitUntil {
            sleeper.pendingCount() == 1 && sleeper.recordedDelays() == [10, 1]
        }
        XCTAssertTrue(fallbackWakeArmed)
        let submissionsAfterFailure = await transport.submittedBatches()
        XCTAssertTrue(submissionsAfterFailure.isEmpty)

        sleeper.fireNext()
        let eventuallySubmitted = await waitUntil {
            await store.snapshot().lanes[.heartRate]?.outbox.isEmpty == true
        }
        XCTAssertTrue(eventuallySubmitted)
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(submissions.count, 1)
        let state = await store.snapshot()
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
    }

    func testAcceptedResultRetriesLocalCommitWithoutResendingSensitiveBatch() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 6_000))
        let sleeper = RetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "accepted-local-commit-replay",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 5_900),
            retryNotBefore: nil,
            lastErrorCode: nil,
            serverAcceptanceRecorded: false
        )]
        initial.lanes[.heartRate] = lane
        let store = AcceptedCommitFailingStateStore(initial, failures: 1)
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let reporter = RecordingDurableWorkProgressReporter()
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            durableWorkProgressReporter: reporter,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        let localRetryArmed = await waitUntil {
            sleeper.pendingCount() == 1 && sleeper.recordedDelays() == [1]
        }
        XCTAssertTrue(localRetryArmed)
        let initialSubmissionCount = await transport.submittedBatches().count
        let progressBeforeDurableCommit = reporter.completedUnitCount()
        XCTAssertEqual(initialSubmissionCount, 1)
        XCTAssertEqual(progressBeforeDurableCommit, 0)

        sleeper.fireNext()
        let locallyCommitted = await waitUntil {
            await store.snapshot().lanes[.heartRate]?.outbox.isEmpty == true
                && reporter.completedUnitCount() == 1
        }
        XCTAssertTrue(locallyCommitted)
        let finalSubmissionCount = await transport.submittedBatches().count
        let commitAttemptCount = await store.acceptedCommitAttemptCount()
        let progressAfterDurableCommit = reporter.completedUnitCount()
        XCTAssertEqual(finalSubmissionCount, 1)
        XCTAssertEqual(commitAttemptCount, 2)
        XCTAssertEqual(progressAfterDurableCommit, 1)
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
    }

    func testPersistentAcceptedCommitFailureStopsAutomaticRetryLoop() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 7_000))
        let sleeper = RetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "accepted-persistent-local-failure",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 6_900),
            retryNotBefore: nil,
            lastErrorCode: nil,
            serverAcceptanceRecorded: false
        )]
        initial.lanes[.heartRate] = lane
        let store = AcceptedCommitFailingStateStore(initial, failures: nil)
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        let initialWakeArmed = await waitUntil {
            sleeper.pendingCount() == 1 && sleeper.recordedDelays() == [1]
        }
        XCTAssertTrue(initialWakeArmed)
        sleeper.fireNext()
        let retriesStopped = await waitUntil {
            await store.acceptedCommitAttemptCount() == 2
                && sleeper.pendingCount() == 0
        }
        XCTAssertTrue(retriesStopped)
        let submissionCount = await transport.submittedBatches().count
        XCTAssertEqual(submissionCount, 1)
        let state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, nil)
    }

    func testCancellationPreservesFutureRetryWakeForAnotherLane() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 8_000))
        let deadline = Date(timeIntervalSince1970: 8_010)
        let sleeper = RetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "future-heart-rate-retry",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 7_900),
            retryNotBefore: deadline,
            lastErrorCode: "rate_limited",
            serverAcceptanceRecorded: false
        )]
        lane.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = lane
        let store = FailOnceStateStore(initial)
        let health = CancellationStagingHealthData(page: CapturedPage(
            records: [.quantity(makeQuantityRecord(uuid: UUID()))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        ))
        let transport = ScriptedTransport(results: [
            .accepted(makeReceipt(revision: 1)),
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        let operation = Task { await engine.synchronizeAll() }
        await health.waitUntilReadStarted()
        let futureWakeArmed = await waitUntil { sleeper.pendingCount() == 1 }
        XCTAssertTrue(futureWakeArmed)
        await store.failOnce(afterSuccessfulLoads: 1)
        operation.cancel()
        await health.releaseRead()
        _ = await operation.value

        XCTAssertEqual(sleeper.pendingCount(), 1)
        XCTAssertEqual(sleeper.recordedDelays(), [10])
        clock.set(deadline)
        sleeper.fireNext()
        let futureRetryCompleted = await waitUntil {
            await store.snapshot().lanes[.heartRate]?.outbox.isEmpty == true
        }
        XCTAssertTrue(futureRetryCompleted)
        let submittedFutureRetry = await transport.submittedBatches().contains {
            $0.batchID == "future-heart-rate-retry"
        }
        XCTAssertTrue(submittedFutureRetry)
    }

    func testExhaustedDueLaneDoesNotMaskLaterLaneRetryWake() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 9_000))
        let sleeper = RetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var heartRate = initial.lanes[.heartRate] ?? .empty
        heartRate.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "exhausted-heart-rate-retry",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 8_900),
            retryNotBefore: Date(timeIntervalSince1970: 9_000),
            lastErrorCode: "rate_limited",
            serverAcceptanceRecorded: false
        )]
        heartRate.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = heartRate
        var bodyMass = initial.lanes[.bodyMass] ?? .empty
        bodyMass.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "later-body-mass-retry",
                records: [.quantity(makeQuantityRecord(uuid: UUID()))]
            ),
            candidateAnchor: Data([2]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 8_900),
            retryNotBefore: Date(timeIntervalSince1970: 9_010),
            lastErrorCode: "rate_limited",
            serverAcceptanceRecorded: false
        )]
        bodyMass.lastErrorCode = "rate_limited"
        initial.lanes[.bodyMass] = bodyMass
        let store = LanePendingMutationFailingStateStore(
            initial,
            failingLane: .heartRate
        )
        let transport = ScriptedTransport(results: [
            .retryable(code: "server_busy", retryAfter: nil),
            .retryable(code: "server_busy", retryAfter: nil),
            .retryable(code: "server_busy", retryAfter: nil),
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        let immediateWakeArmed = await waitUntil { sleeper.recordedDelays() == [0] }
        XCTAssertTrue(immediateWakeArmed)
        sleeper.fireNext()
        let boundedWakeArmed = await waitUntil { sleeper.recordedDelays() == [0, 1] }
        XCTAssertTrue(boundedWakeArmed)
        sleeper.fireNext()
        let laterLaneArmed = await waitUntil {
            sleeper.pendingCount() == 1
                && sleeper.recordedDelays() == [0, 1, 10]
        }
        XCTAssertTrue(laterLaneArmed)

        clock.set(Date(timeIntervalSince1970: 9_010))
        sleeper.fireNext()
        let laterLaneCompleted = await waitUntil {
            await store.snapshot().lanes[.bodyMass]?.outbox.isEmpty == true
        }
        XCTAssertTrue(laterLaneCompleted)
        let submittedBatchIDs = await transport.submittedBatches().map(\.batchID)
        XCTAssertEqual(
            submittedBatchIDs,
            [
                "exhausted-heart-rate-retry",
                "exhausted-heart-rate-retry",
                "exhausted-heart-rate-retry",
                "later-body-mass-retry"
            ]
        )
    }

    func testUnauthorizedPersistFailureDoesNotSurviveTokenRotation() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "unauthorized-before-token-rotation",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil,
            serverAcceptanceRecorded: false
        )]
        initial.lanes[.heartRate] = lane
        let store = UnauthorizedPersistFailOnceStateStore(initial)
        let originalCredential = try credential()
        let credentials = MemoryCredentialStore(credential: originalCredential)
        let transport = ScriptedTransport(results: [
            .unauthorized,
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentials,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)
        var state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)

        let replacementToken = String(repeating: "r", count: 32)
        try await engine.rotateBearerToken(replacementToken)
        await engine.synchronize(.heartRate)

        state = await store.snapshot()
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        let submittedTokens = await transport.submittedTokens()
        XCTAssertEqual(
            submittedTokens,
            [originalCredential.bearerToken, replacementToken]
        )
    }

    func testPauseCancelsPersistedRateLimitWakeWithoutUploadOrCapture() async throws {
        let clock = LockedDateClock(Date(timeIntervalSince1970: 2_000))
        let deadline = Date(timeIntervalSince1970: 2_010)
        let sleeper = RetrySleepProbe()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "pause-before-rate-limit-wake",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 1_900),
            retryNotBefore: deadline,
            lastErrorCode: "rate_limited"
        )]
        lane.lastErrorCode = "rate_limited"
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial)
        let health = FakeHealthData(pages: [CapturedPage(
            records: [.quantity(makeQuantityRecord(uuid: UUID()))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )])
        let transport = ScriptedTransport(results: [.accepted(makeReceipt(revision: 1))])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: health,
            transport: transport,
            now: { clock.now() },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        let wakeWasArmed = await waitUntil { sleeper.pendingCount() == 1 }
        XCTAssertTrue(wakeWasArmed)
        try await engine.disableSynchronization()
        clock.set(deadline)
        sleeper.fireNext()
        for _ in 0..<100 { await Task.yield() }

        let state = await store.snapshot()
        let submissions = await transport.submittedBatches()
        let reads = await health.readCount()
        XCTAssertFalse(state.syncEnabled)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.count, 1)
        XCTAssertTrue(submissions.isEmpty)
        XCTAssertEqual(reads, 0)
    }

    func testAuthenticationFailureDoesNotArmAutomaticRetryWake() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "authentication-needs-owner-action",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: Date(timeIntervalSince1970: 3_010),
            lastErrorCode: "authentication_failed"
        )]
        lane.lastErrorCode = "authentication_failed"
        initial.lanes[.heartRate] = lane
        let sleeper = RetrySleepProbe()
        let transport = ScriptedTransport(results: [])
        let engine = HealthSyncEngine(
            stateStore: MemoryStateStore(initial),
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: transport,
            now: { Date(timeIntervalSince1970: 3_000) },
            makeUUID: fixedUUIDFactory(),
            retrySleep: { delay in try await sleeper.sleep(delay) }
        )

        await engine.synchronize(.heartRate)
        for _ in 0..<100 { await Task.yield() }
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(sleeper.pendingCount(), 0)
        XCTAssertTrue(submissions.isEmpty)
    }

    func testTokenRotationClearsOnlyAuthenticationBackoffForImmediateRetry() async throws {
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let credentialStore = MemoryCredentialStore(credential: try credential())
        let transport = ScriptedTransport(results: [
            .unauthorized,
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: FakeHealthData(pages: [CapturedPage(
                records: [.quantity(makeQuantityRecord())],
                candidateAnchor: Data([8]),
                healthKitChangeCount: 1
            )]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        _ = await engine.capture(.heartRate)
        await engine.flush(.heartRate)
        var state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.lastErrorCode, "authentication_failed")
        XCTAssertNotNil(state.lanes[.heartRate]?.outbox.first?.retryNotBefore)

        try await engine.rotateBearerToken(String(repeating: "r", count: 32))
        state = await store.snapshot()
        XCTAssertNil(state.lanes[.heartRate]?.outbox.first?.lastErrorCode)
        XCTAssertNil(state.lanes[.heartRate]?.outbox.first?.retryNotBefore)
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.attemptCount, 0)

        await engine.flush(.heartRate)
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(submissions.count, 2)
        state = await store.snapshot()
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
    }

    func testLateUnauthorizedFromOldCredentialRetriesImmediatelyWithRotatedToken() async throws {
        let original = try credential()
        let replacementToken = String(repeating: "r", count: 32)
        let store = MemoryStateStore(.empty(installationID: fixedInstallationID))
        let credentialStore = MemoryCredentialStore(credential: original)
        let transport = BlockingUnauthorizedTransport(
            acceptedResult: .accepted(makeReceipt(revision: 1))
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: FakeHealthData(pages: [CapturedPage(
                records: [.quantity(makeQuantityRecord())],
                candidateAnchor: Data([8]),
                healthKitChangeCount: 1
            )]),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        _ = await engine.capture(.heartRate)
        async let flushing: Void = engine.flush(.heartRate)
        await transport.waitUntilFirstSubmission()

        try await engine.rotateBearerToken(replacementToken)
        await transport.completeFirstAsUnauthorized()
        await flushing

        let submittedTokens = await transport.submittedTokens()
        XCTAssertEqual(
            submittedTokens,
            [original.bearerToken, replacementToken]
        )
        let state = await store.snapshot()
        XCTAssertTrue(state.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([8]))
    }

    func testDestinationResetWithPendingOutboxPreservesCredentialAndState() async throws {
        let original = try credential()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = original.destinationID
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([2])
        lane.acknowledgedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(uuidString: "19191919-1919-4919-8919-191919191919")!,
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "pending-reset-guard",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([2]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial, bindDestination: false)
        let credentialStore = MemoryCredentialStore(credential: original)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )

        do {
            try await engine.resetConfigurationForNewDestination()
            XCTFail("pending outbox must prevent destination reset")
        } catch SyncEngineError.pendingDataPreventsReset {
            // Expected fail-closed behavior.
        }

        let finalState = await store.snapshot()
        let finalCredential = try await credentialStore.load()
        XCTAssertEqual(finalState, initial)
        XCTAssertEqual(finalCredential, original)
    }

    @MainActor
    func testAppModelResetFailureReloadsDurableActiveState() async throws {
        let original = try credential()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = original.destinationID
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.outbox = [PendingPage(
            pageID: UUID(uuidString: "39393939-3939-4939-8939-393939393939")!,
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "pending-app-model-reset",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([3]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: "manual_review",
            retryDisposition: "permanent"
        )]
        lane.lastErrorCode = "manual_review"
        initial.lanes[.heartRate] = lane
        let store = MemoryStateStore(initial, bindDestination: false)
        let credentialStore = MemoryCredentialStore(credential: original)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )
        let model = AppModel(credentialStore: credentialStore, engine: engine)

        await model.load()
        XCTAssertTrue(model.isConfigured)
        XCTAssertTrue(model.hasDestinationBinding)
        XCTAssertTrue(model.hasLocalSyncState)
        XCTAssertTrue(model.syncEnabled)

        await model.resetConfiguration()

        XCTAssertTrue(model.isConfigured)
        XCTAssertTrue(model.hasDestinationBinding)
        XCTAssertTrue(model.hasLocalSyncState)
        XCTAssertTrue(model.syncEnabled)
        XCTAssertEqual(model.status.pendingBatchCount, 1)
        let durableState = await store.snapshot()
        let durableCredential = try await credentialStore.load()
        XCTAssertTrue(durableState.syncEnabled)
        XCTAssertEqual(durableCredential, original)
    }

    func testDestinationResetRemovesOrphanedSeriesSpoolBeforeClearingState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("reset-series-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let spool = try FileQuantitySeriesSpool(rootURL: root)
        let sampleUUID = UUID()
        let writer = try spool.makeWriter(sampleUUID: sampleUUID, expectedPointCount: 2)
        try writer.append(QuantitySeriesPoint(
            value: 72,
            startAt: "2026-08-02T08:00:00.000Z",
            endAt: "2026-08-02T08:00:00.500Z"
        ))
        try writer.append(QuantitySeriesPoint(
            value: 73,
            startAt: "2026-08-02T08:00:01.000Z",
            endAt: "2026-08-02T08:00:01.500Z"
        ))
        _ = try writer.finish()
        let originalCredential = try credential()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.destinationID = originalCredential.destinationID
        let store = MemoryStateStore(initial, bindDestination: false)
        let credentialStore = MemoryCredentialStore(credential: originalCredential)
        let transport = HTTPBatchTransport(
            session: URLSession(configuration: .ephemeral),
            quantitySeriesSpool: spool
        )
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: FakeHealthData(pages: []),
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        try await engine.resetConfigurationForNewDestination()

        XCTAssertNil(try spool.existingReference(
            sampleUUID: sampleUUID,
            expectedPointCount: 2
        ))
        let state = await store.snapshot()
        XCTAssertEqual(
            state.installationID,
            UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        )
        let clearedCredential = try await credentialStore.load()
        XCTAssertNil(clearedCredential)
    }

    func testDestinationResetDrainsInFlightCaptureBeforeFinalSeriesPurge() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("reset-capture-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let spool = try FileQuantitySeriesSpool(rootURL: root)
        let sampleUUID = UUID(uuidString: "48484848-4848-4848-8848-484848484848")!
        let originalCredential = try credential()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = originalCredential.destinationID
        let store = MemoryStateStore(initial, bindDestination: false)
        let credentialStore = MemoryCredentialStore(credential: originalCredential)
        let healthData = BlockingSeriesHealthData(spool: spool, sampleUUID: sampleUUID)
        let transport = FencedSeriesCleanupTransport(spool: spool)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: healthData,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        let captureTask = Task { await engine.capture(.heartRate) }
        await healthData.waitUntilReadStarted()
        let resetTask = Task { try await engine.resetConfigurationForNewDestination() }
        while !(await engine.configurationResetIsInProgress()) {
            await Task.yield()
        }

        try await healthData.finishReadByPersistingSeries()
        let captureOutcome = await captureTask.value
        XCTAssertEqual(captureOutcome, .blocked(code: "configuration_reset_in_progress"))

        await transport.waitUntilCleanupPerformed()
        await transport.allowCleanupToReturn()
        try await resetTask.value

        XCTAssertNil(try spool.existingReference(
            sampleUUID: sampleUUID,
            expectedPointCount: 2
        ))
        let state = await store.snapshot()
        XCTAssertTrue(state.isDestinationPristine)
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        let credentialAfterReset = try await credentialStore.load()
        XCTAssertNil(credentialAfterReset)
    }

    func testDestinationResetCleanupFailurePreservesCredentialAndState() async throws {
        let originalCredential = try credential()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        initial.destinationID = originalCredential.destinationID
        let store = MemoryStateStore(initial, bindDestination: false)
        let credentialStore = MemoryCredentialStore(credential: originalCredential)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: credentialStore,
            healthData: FakeHealthData(pages: []),
            transport: ResetCleanupTransport(cleanupSucceeds: false),
            makeUUID: fixedUUIDFactory()
        )

        do {
            try await engine.resetConfigurationForNewDestination()
            XCTFail("failed spool cleanup must block destination reset")
        } catch SyncEngineError.seriesSpoolCleanupFailed {
            // Expected fail-closed behavior.
        }

        let state = await store.snapshot()
        XCTAssertEqual(state, initial)
        let preservedCredential = try await credentialStore.load()
        XCTAssertEqual(preservedCredential, originalCredential)
    }

    func testLegacyNonPristineStateCannotInferDestinationFromCredential() async throws {
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.lanes[.heartRate]?.capturedAnchor = Data([1])
        let store = MemoryStateStore(initial, bindDestination: false)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: FakeHealthData(pages: []),
            transport: ScriptedTransport(results: []),
            makeUUID: fixedUUIDFactory()
        )

        do {
            try await engine.configureInitial(try credential())
            XCTFail("non-pristine legacy state must require explicit reset")
        } catch SyncEngineError.destinationBindingMissing {
            // Expected fail-closed migration behavior.
        }
    }

    private var fixedInstallationID: UUID {
        UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
    }

    private func assertSeriesCapacityRecovery(capacityOwnerLane: SyncLane) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("series-capacity-recovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let limits = QuantitySeriesSpoolLimits(
            maximumSeriesBytes: 1_000_000,
            maximumTotalBytes: 2_000_000,
            maximumSeriesCount: 1,
            maximumSeriesChunks: 100
        )
        let spool = try FileQuantitySeriesSpool(rootURL: root, limits: limits)
        let occupyingUUID = UUID(uuidString: "56565656-5656-4656-8656-565656565656")!
        let nextUUID = UUID(uuidString: "57575757-5757-4757-8757-575757575757")!
        let writer = try spool.makeWriter(sampleUUID: occupyingUUID, expectedPointCount: 2)
        try writer.append(QuantitySeriesPoint(
            value: 70,
            startAt: "2026-08-02T07:59:58.000Z",
            endAt: "2026-08-02T07:59:58.500Z"
        ))
        try writer.append(QuantitySeriesPoint(
            value: 71,
            startAt: "2026-08-02T07:59:59.000Z",
            endAt: "2026-08-02T07:59:59.500Z"
        ))
        let occupyingReference = try writer.finish()

        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var ownerState = initial.lanes[capacityOwnerLane] ?? .empty
        ownerState.capturedAnchor = Data([1])
        ownerState.outbox = [PendingPage(
            pageID: UUID(uuidString: "58585858-5858-4858-8858-585858585858")!,
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "capacity-owner-\(capacityOwnerLane.rawValue)",
                records: [.quantity(makeQuantityRecord(
                    uuid: occupyingUUID,
                    count: 2,
                    seriesRef: occupyingReference
                ))]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[capacityOwnerLane] = ownerState
        let store = MemoryStateStore(initial)
        let healthData = CapacityRecoveringSeriesHealthData(
            spool: spool,
            sampleUUID: nextUUID
        )
        let transport = SpoolCleaningAcceptedTransport(spool: spool)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: healthData,
            transport: transport,
            makeUUID: fixedUUIDFactory()
        )

        await engine.synchronize(.heartRate)

        let readCount = await healthData.readCount()
        let submissionCount = await transport.submissionCount()
        let state = await store.snapshot()
        XCTAssertEqual(readCount, capacityOwnerLane == .heartRate ? 2 : 3)
        XCTAssertEqual(submissionCount, 2)
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        XCTAssertTrue(state.pendingSeriesCleanup.isEmpty)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
        XCTAssertNil(try spool.existingReference(
            sampleUUID: occupyingUUID,
            expectedPointCount: 2
        ))
        XCTAssertNil(try spool.existingReference(
            sampleUUID: nextUUID,
            expectedPointCount: 2
        ))
    }

    private func persistTwoPointSeries(
        sampleUUID: UUID,
        in spool: any QuantitySeriesSpooling
    ) throws -> QuantitySeriesReference {
        let writer = try spool.makeWriter(sampleUUID: sampleUUID, expectedPointCount: 2)
        try writer.append(QuantitySeriesPoint(
            value: 70,
            startAt: "2026-08-02T07:59:58.000Z",
            endAt: "2026-08-02T07:59:58.500Z"
        ))
        try writer.append(QuantitySeriesPoint(
            value: 71,
            startAt: "2026-08-02T07:59:59.000Z",
            endAt: "2026-08-02T07:59:59.500Z"
        ))
        return try writer.finish()
    }

    private func assertOutboxByteCapacityRecovery(capacityOwnerLane: SyncLane) async throws {
        let existingRecord = quantityRecordWithSyncIdentifier(String(repeating: "x", count: 10_000))
        let nextRecord = makeQuantityRecord(
            uuid: UUID(uuidString: "59595959-5959-4959-8959-595959595959")!
        )
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var heartRate = initial.lanes[.heartRate] ?? .empty
        heartRate.capturedAnchor = Data([1])
        heartRate.acknowledgedAnchor = Data([1])
        initial.lanes[.heartRate] = heartRate
        var owner = initial.lanes[capacityOwnerLane] ?? .empty
        owner.capturedAnchor = Data([1])
        owner.acknowledgedAnchor = Data([1])
        owner.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "byte-capacity-owner-\(capacityOwnerLane.rawValue)",
                records: [.quantity(existingRecord)]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[capacityOwnerLane] = owner
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let existingOutboxBytes = try initial.lanes.values.reduce(into: 0) { total, lane in
            total += try encoder.encode(lane.outbox).count
        }
        let page = CapturedPage(
            records: [.quantity(nextRecord)],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )
        let store = MemoryStateStore(initial)
        let transport = ScriptedTransport(results: [
            .accepted(makeReceipt(revision: 1)),
            .accepted(makeReceipt(revision: 1))
        ])
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try credential()),
            healthData: AnchorReplayHealthData(page: page),
            transport: transport,
            makeUUID: fixedUUIDFactory(),
            maximumPersistedOutboxBytes: existingOutboxBytes + 100
        )

        await engine.synchronize(.heartRate)

        let state = await store.snapshot()
        let submissions = await transport.submittedBatches()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([2]))
        XCTAssertEqual(state.lanes[.heartRate]?.acknowledgedAnchor, Data([2]))
        XCTAssertTrue(state.lanes.values.allSatisfy { $0.outbox.isEmpty })
        XCTAssertEqual(submissions.count, 2)
        XCTAssertNil(state.lanes[.heartRate]?.lastErrorCode)
    }

    private func makeConcurrentSeriesCapacityFixture() throws -> (
        root: URL,
        spool: FileQuantitySeriesSpool,
        initial: CompanionState,
        healthData: CapacityRecoveringSeriesHealthData
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("concurrent-capacity-recovery-\(UUID().uuidString)", isDirectory: true)
        let spool = try FileQuantitySeriesSpool(
            rootURL: root,
            limits: QuantitySeriesSpoolLimits(
                maximumSeriesBytes: 1_000_000,
                maximumTotalBytes: 2_000_000,
                maximumSeriesCount: 1,
                maximumSeriesChunks: 100
            )
        )
        let occupyingUUID = UUID(uuidString: "60606060-6060-4060-8060-606060606060")!
        let nextUUID = UUID(uuidString: "61616161-6161-4161-8161-616161616161")!
        let writer = try spool.makeWriter(sampleUUID: occupyingUUID, expectedPointCount: 2)
        try writer.append(QuantitySeriesPoint(
            value: 70,
            startAt: "2026-08-02T07:59:58.000Z",
            endAt: "2026-08-02T07:59:58.500Z"
        ))
        try writer.append(QuantitySeriesPoint(
            value: 71,
            startAt: "2026-08-02T07:59:59.000Z",
            endAt: "2026-08-02T07:59:59.500Z"
        ))
        let reference = try writer.finish()
        var initial = CompanionState.empty(installationID: fixedInstallationID)
        initial.syncEnabled = true
        var owner = initial.lanes[.bodyMass] ?? .empty
        owner.capturedAnchor = Data([1])
        owner.acknowledgedAnchor = Data([1])
        owner.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "concurrent-capacity-owner",
                records: [.quantity(makeQuantityRecord(
                    uuid: occupyingUUID,
                    count: 2,
                    seriesRef: reference
                ))]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.bodyMass] = owner
        return (
            root,
            spool,
            initial,
            CapacityRecoveringSeriesHealthData(spool: spool, sampleUUID: nextUUID)
        )
    }

    private func waitForSeriesCleanupWaiter(_ engine: HealthSyncEngine) async -> Bool {
        for _ in 0..<10_000 {
            if await engine.debugSeriesCleanupWaiterCount() > 0 { return true }
            await Task.yield()
        }
        return false
    }

    private func waitForFlushWaiter(_ engine: HealthSyncEngine, lane: SyncLane) async -> Bool {
        for _ in 0..<10_000 {
            if await engine.debugFlushWaiterCount(for: lane) > 0 { return true }
            await Task.yield()
        }
        return false
    }

    private func makeEngine(
        store: MemoryStateStore,
        pages: [CapturedPage],
        results: [SubmissionResult]
    ) -> HealthSyncEngine {
        HealthSyncEngine(
            stateStore: store,
            credentialStore: MemoryCredentialStore(credential: try! credential()),
            healthData: FakeHealthData(pages: pages),
            transport: ScriptedTransport(results: results),
            makeUUID: fixedUUIDFactory()
        )
    }

    private func credential() throws -> CompanionCredential {
        try CompanionCredential(
            endpoint: URL(string: "https://example.invalid")!,
            bearerToken: String(repeating: "t", count: 32)
        )
    }

    private func makeReceipt(
        revision: Int,
        recordCount: Int = 1,
        operation: String = "accepted"
    ) -> IntakeReceipt {
        IntakeReceipt(
            accepted: true,
            receiptID: 1,
            status: "accepted",
            operation: operation,
            queueState: "queued",
            objectCount: recordCount,
            projectedCount: 0,
            unmappedCount: 0,
            objectRevisions: (0..<recordCount).map {
                ObjectRevision(ordinal: $0, revision: revision, disposition: "head")
            }
        )
    }

    private func makePendingPage(
        batchID: String,
        records: [AppleHealthRecord],
        anchor: Data,
        stagedAt: TimeInterval = 1
    ) -> PendingPage {
        PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(batchID: batchID, records: records),
            candidateAnchor: anchor,
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: stagedAt),
            retryNotBefore: nil,
            lastErrorCode: nil
        )
    }

    @MainActor
    private func waitForModelStatus(
        _ model: AppModel,
        matching predicate: (SyncStatusSnapshot) -> Bool
    ) async -> Bool {
        for _ in 0..<10_000 {
            if predicate(model.status) { return true }
            await Task.yield()
        }
        return false
    }

    private func waitUntil(
        _ predicate: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        for _ in 0..<10_000 {
            if await predicate() { return true }
            await Task.yield()
        }
        return false
    }

    private func fixedUUIDFactory() -> @Sendable () -> UUID {
        { UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")! }
    }

    private func quantityRecordWithSyncIdentifier(_ value: String) -> QuantityRecord {
        QuantityRecord(
            uuid: UUID(uuidString: "15151515-1515-4515-8515-151515151515")!,
            type: "HKQuantityTypeIdentifierHeartRate",
            value: 72,
            unit: "count/min",
            count: 1,
            startAt: "2026-08-02T08:00:00.000Z",
            endAt: "2026-08-02T08:00:00.000Z",
            source: makeSource(),
            device: nil,
            metadata: MetadataRecord(
                syncIdentifier: value,
                syncVersion: nil,
                externalUUID: nil,
                wasUserEntered: false,
                timeZone: "Europe/Berlin"
            ),
            series: nil
        )
    }
}

private extension WorkoutRecord {
    var uuidKey: String { RecordIdentity(kind: .workout, uuid: uuid).storageKey }
}

private actor MemoryStateStore: CompanionStateStoring {
    private var state: CompanionState
    private var loadCount = 0
    init(_ state: CompanionState, bindDestination: Bool = true) {
        var state = state
        if bindDestination, state.destinationID == nil {
            state.destinationID = try! CompanionCredential(
                endpoint: URL(string: "https://example.invalid")!,
                bearerToken: String(repeating: "t", count: 32)
            ).destinationID
        }
        self.state = state
    }
    func load() async throws -> CompanionState {
        loadCount += 1
        return state
    }
    func save(_ state: CompanionState) async throws { self.state = state }
    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        try mutation(&state)
    }
    func snapshot() -> CompanionState { state }
    func loadInvocationCount() -> Int { loadCount }
}

private actor BlockingAcceptedReceiptCommitStateStore: CompanionStateStoring {
    private var state: CompanionState
    private var didBlockAcceptedReceiptCommit = false
    private var acceptedReceiptCommitIsBlocked = false
    private var acceptedReceiptCommitWaiters: [CheckedContinuation<Void, Never>] = []
    private var acceptedReceiptCommitMayFinish = false
    private var acceptedReceiptCommitContinuation: CheckedContinuation<Void, Never>?

    init(_ state: CompanionState) {
        var state = state
        if state.destinationID == nil {
            state.destinationID = try! CompanionCredential(
                endpoint: URL(string: "https://example.invalid")!,
                bearerToken: String(repeating: "t", count: 32)
            ).destinationID
        }
        self.state = state
    }

    func load() async throws -> CompanionState { state }

    func save(_ state: CompanionState) async throws {
        self.state = state
    }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        var candidate = state
        let pendingBefore = Self.pendingBatchCount(in: state)
        try mutation(&candidate)
        let pendingAfter = Self.pendingBatchCount(in: candidate)

        if !didBlockAcceptedReceiptCommit, pendingAfter < pendingBefore {
            didBlockAcceptedReceiptCommit = true
            acceptedReceiptCommitIsBlocked = true
            let waiters = acceptedReceiptCommitWaiters
            acceptedReceiptCommitWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !acceptedReceiptCommitMayFinish {
                await withCheckedContinuation { continuation in
                    acceptedReceiptCommitContinuation = continuation
                }
            }
        }
        state = candidate
    }

    func waitUntilAcceptedReceiptCommitIsBlocked() async {
        if acceptedReceiptCommitIsBlocked { return }
        await withCheckedContinuation { continuation in
            acceptedReceiptCommitWaiters.append(continuation)
        }
    }

    func allowAcceptedReceiptCommit() {
        acceptedReceiptCommitMayFinish = true
        let continuation = acceptedReceiptCommitContinuation
        acceptedReceiptCommitContinuation = nil
        continuation?.resume()
    }

    func snapshot() -> CompanionState { state }

    private static func pendingBatchCount(in state: CompanionState) -> Int {
        state.lanes.values.reduce(0) { $0 + $1.outbox.count }
    }
}

private actor FailOnceStateStore: CompanionStateStoring {
    private var state: CompanionState
    private var successfulLoadsBeforeFailure: Int?

    init(_ state: CompanionState) {
        var state = state
        if state.destinationID == nil {
            state.destinationID = try! CompanionCredential(
                endpoint: URL(string: "https://example.invalid")!,
                bearerToken: String(repeating: "t", count: 32)
            ).destinationID
        }
        self.state = state
    }

    func load() async throws -> CompanionState {
        if let remaining = successfulLoadsBeforeFailure {
            if remaining == 0 {
                successfulLoadsBeforeFailure = nil
                throw StateStoreError.corruptState
            }
            successfulLoadsBeforeFailure = remaining - 1
        }
        return state
    }

    func save(_ state: CompanionState) async throws {
        self.state = state
    }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        try mutation(&state)
    }

    func failOnce(afterSuccessfulLoads count: Int) {
        successfulLoadsBeforeFailure = count
    }

    func snapshot() -> CompanionState { state }
}

private actor AcceptedCommitFailingStateStore: CompanionStateStoring {
    private var state: CompanionState
    private var remainingFailures: Int?
    private let failsForever: Bool
    private var commitAttempts = 0

    init(_ state: CompanionState, failures: Int?) {
        var state = state
        if state.destinationID == nil {
            state.destinationID = try! CompanionCredential(
                endpoint: URL(string: "https://example.invalid")!,
                bearerToken: String(repeating: "t", count: 32)
            ).destinationID
        }
        self.state = state
        self.remainingFailures = failures
        self.failsForever = failures == nil
    }

    func load() async throws -> CompanionState { state }

    func save(_ state: CompanionState) async throws {
        self.state = state
    }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        var candidate = state
        try mutation(&candidate)
        let completedPending = SyncLane.allCases.contains { lane in
            guard let previous = state.lanes[lane]?.outbox.first else { return false }
            return candidate.lanes[lane]?.outbox.first != previous
        }
        if completedPending {
            commitAttempts += 1
            if failsForever {
                throw StateStoreError.corruptState
            }
            if let remainingFailures, remainingFailures > 0 {
                self.remainingFailures = remainingFailures - 1
                throw StateStoreError.corruptState
            }
        }
        state = candidate
    }

    func snapshot() -> CompanionState { state }
    func acceptedCommitAttemptCount() -> Int { commitAttempts }
}

private actor LanePendingMutationFailingStateStore: CompanionStateStoring {
    private var state: CompanionState
    private let failingLane: SyncLane

    init(_ state: CompanionState, failingLane: SyncLane) {
        var state = state
        if state.destinationID == nil {
            state.destinationID = try! CompanionCredential(
                endpoint: URL(string: "https://example.invalid")!,
                bearerToken: String(repeating: "t", count: 32)
            ).destinationID
        }
        self.state = state
        self.failingLane = failingLane
    }

    func load() async throws -> CompanionState { state }
    func save(_ state: CompanionState) async throws { self.state = state }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        var candidate = state
        try mutation(&candidate)
        if candidate.lanes[failingLane]?.outbox.first
            != state.lanes[failingLane]?.outbox.first {
            throw StateStoreError.corruptState
        }
        state = candidate
    }

    func snapshot() -> CompanionState { state }
}

private actor UnauthorizedPersistFailOnceStateStore: CompanionStateStoring {
    private var state: CompanionState
    private var didFail = false

    init(_ state: CompanionState) {
        var state = state
        if state.destinationID == nil {
            state.destinationID = try! CompanionCredential(
                endpoint: URL(string: "https://example.invalid")!,
                bearerToken: String(repeating: "t", count: 32)
            ).destinationID
        }
        self.state = state
    }

    func load() async throws -> CompanionState { state }
    func save(_ state: CompanionState) async throws { self.state = state }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        var candidate = state
        try mutation(&candidate)
        let persistsUnauthorized = SyncLane.allCases.contains { lane in
            candidate.lanes[lane]?.outbox.first?.lastErrorCode == "authentication_failed"
                && state.lanes[lane]?.outbox.first?.lastErrorCode != "authentication_failed"
        }
        if persistsUnauthorized, !didFail {
            didFail = true
            throw StateStoreError.corruptState
        }
        state = candidate
    }

    func snapshot() -> CompanionState { state }
}

private actor FencedCapacityStateStore: CompanionStateStoring {
    private var state: CompanionState
    private var capacityUpdateSuspended = false
    private var didFenceCapacityUpdate = false
    private var capacityUpdateWaiters: [CheckedContinuation<Void, Never>] = []
    private var capacityUpdateReturn: CheckedContinuation<Void, Never>?

    init(_ state: CompanionState) {
        var state = state
        if state.destinationID == nil {
            state.destinationID = try! CompanionCredential(
                endpoint: URL(string: "https://example.invalid")!,
                bearerToken: String(repeating: "t", count: 32)
            ).destinationID
        }
        self.state = state
    }

    func load() async throws -> CompanionState { state }
    func save(_ state: CompanionState) async throws { self.state = state }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        try mutation(&state)
        let capacityCodes = Set([
            "quantity_series_spool_capacity_reached",
            "outbox_capacity_reached",
            "outbox_byte_capacity_reached"
        ])
        guard !didFenceCapacityUpdate,
              state.lanes.values.contains(where: {
                  $0.lastErrorCode.map(capacityCodes.contains) == true
              }) else { return }
        didFenceCapacityUpdate = true
        capacityUpdateSuspended = true
        let waiters = capacityUpdateWaiters
        capacityUpdateWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { capacityUpdateReturn = $0 }
    }

    func waitUntilCapacityErrorUpdateIsSuspended() async {
        if capacityUpdateSuspended { return }
        await withCheckedContinuation { capacityUpdateWaiters.append($0) }
    }

    func allowCapacityErrorUpdateToReturn() {
        let continuation = capacityUpdateReturn
        capacityUpdateReturn = nil
        continuation?.resume()
    }

    func snapshot() -> CompanionState { state }
}

private actor MemoryCredentialStore: CredentialStoring {
    private var credential: CompanionCredential?
    init(credential: CompanionCredential?) { self.credential = credential }
    func load() async throws -> CompanionCredential? { credential }
    func save(_ credential: CompanionCredential) async throws { self.credential = credential }
    func remove() async throws { credential = nil }
}

private final class RecordingDurableWorkProgressReporter:
    DurableWorkProgressReporting,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var units: Int64 = 0

    func reportDurableWorkCompleted() {
        lock.withLock { units += 1 }
    }

    func completedUnitCount() -> Int64 { lock.withLock { units } }
}

@MainActor
private final class FakeContinuedProcessingScheduler: ContinuedProcessingScheduling {
    enum SubmitBehavior {
        case accept
        case reject
        case fail
    }

    struct Submission: Equatable {
        let title: String
        let subtitle: String
    }

    private var handler: (@MainActor (any ContinuedProcessingSession) async -> Void)?
    private let submitBehavior: SubmitBehavior
    private(set) var submissions: [Submission] = []
    private(set) var cancelCount = 0

    init(submitBehavior: SubmitBehavior = .accept) {
        self.submitBehavior = submitBehavior
    }

    @discardableResult
    func register(
        handler: @escaping @MainActor (any ContinuedProcessingSession) async -> Void
    ) -> Bool {
        self.handler = handler
        return true
    }

    func submit(title: String, subtitle: String) throws -> Bool {
        submissions.append(Submission(title: title, subtitle: subtitle))
        switch submitBehavior {
        case .accept: return true
        case .reject: return false
        case .fail: throw StateStoreError.corruptState
        }
    }

    func cancelPending() {
        cancelCount += 1
    }

    func launch(session: any ContinuedProcessingSession) async {
        await handler?(session)
    }
}

@MainActor
private final class FakeContinuedProcessingSession: ContinuedProcessingSession {
    private let completionGate = ContinuedProcessingCompletionGate()
    private var expirationHandler: (@MainActor () -> Void)?
    var isExpired: Bool { completionGate.isExpired }
    private(set) var progressFractions: [Double] = []
    private(set) var completedDurableUnitCounts: [Int64] = []
    private(set) var completions: [Bool] = []

    func setExpirationHandler(_ handler: @escaping @MainActor () -> Void) {
        expirationHandler = handler
        if isExpired { handler() }
    }

    func update(fractionCompleted: Double) {
        progressFractions.append(fractionCompleted)
    }

    func advance(completedUnitCount: Int64) {
        completedDurableUnitCounts.append(completedUnitCount)
    }

    func complete(success: Bool) {
        guard let effectiveSuccess = completionGate.complete(requestedSuccess: success) else {
            return
        }
        completions.append(effectiveSuccess)
    }

    func expire() {
        guard completionGate.expire() else { return }
        expirationHandler?()
    }
}

private final class InspectableStateStore: CompanionStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CompanionState

    init(_ state: CompanionState) { self.state = state }

    func load() async throws -> CompanionState { snapshot() }

    func save(_ state: CompanionState) async throws {
        lock.withLock { self.state = state }
    }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        try lock.withLock { try mutation(&state) }
    }

    func snapshot() -> CompanionState {
        lock.withLock { state }
    }
}

private final class BlockingCaptureCommitStateStore: CompanionStateStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CompanionState
    private var shouldBlockCaptureCommit = true
    private var captureCommitBlocked = false
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var commitContinuation: CheckedContinuation<Void, Never>?

    init(_ state: CompanionState) { self.state = state }

    func load() async throws -> CompanionState { snapshot() }

    func save(_ state: CompanionState) async throws {
        lock.withLock { self.state = state }
    }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        let candidate = try lock.withLock { () -> CompanionState in
            var candidate = state
            try mutation(&candidate)
            return candidate
        }
        let blocksCaptureCommit = lock.withLock {
            shouldBlockCaptureCommit
                && state.lanes[.heartRate]?.outbox.isEmpty == true
                && candidate.lanes[.heartRate]?.outbox.isEmpty == false
        }
        if blocksCaptureCommit {
            await withCheckedContinuation { continuation in
                let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    captureCommitBlocked = true
                    commitContinuation = continuation
                    let waiters = blockedWaiters
                    blockedWaiters.removeAll()
                    return waiters
                }
                waiters.forEach { $0.resume() }
            }
        }
        lock.withLock { state = candidate }
    }

    func snapshot() -> CompanionState {
        lock.withLock { state }
    }

    func waitUntilCaptureCommitIsBlocked() async {
        if lock.withLock({ captureCommitBlocked }) { return }
        await withCheckedContinuation { continuation in
            let alreadyBlocked = lock.withLock { () -> Bool in
                guard !captureCommitBlocked else { return true }
                blockedWaiters.append(continuation)
                return false
            }
            if alreadyBlocked { continuation.resume() }
        }
    }

    func allowCaptureCommit() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            shouldBlockCaptureCommit = false
            let continuation = commitContinuation
            commitContinuation = nil
            return continuation
        }
        continuation?.resume()
    }
}

private actor BlockingCredentialStore: CredentialStoring {
    private var credential: CompanionCredential?
    private var loadStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(credential: CompanionCredential?) { self.credential = credential }

    func load() async throws -> CompanionCredential? {
        loadStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
        return credential
    }

    func save(_ credential: CompanionCredential) async throws { self.credential = credential }
    func remove() async throws { credential = nil }

    func waitUntilLoadStarted() async {
        if loadStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseLoad() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor FakeHealthData: HealthDataReading {
    private var pages: [CapturedPage]
    private var refreshes = 0
    private var reads = 0
    private let refreshError: HealthReadError?
    init(pages: [CapturedPage], refreshError: HealthReadError? = nil) {
        self.pages = pages
        self.refreshError = refreshError
    }
    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}
    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        reads += 1
        guard !pages.isEmpty else {
            return CapturedPage(records: [], candidateAnchor: anchorData ?? Data(), healthKitChangeCount: 0)
        }
        return pages.removeFirst()
    }
    func refreshComposite(_ record: AppleHealthRecord, baseRevision: Int) async throws -> AppleHealthRecord {
        refreshes += 1
        if let refreshError { throw refreshError }
        var refreshed = record
        refreshed.setBaseRevision(baseRevision)
        return refreshed
    }
    func refreshCount() -> Int { refreshes }
    func readCount() -> Int { reads }
}

private actor AnchorReplayHealthData: HealthDataReading {
    private let page: CapturedPage

    init(page: CapturedPage) {
        self.page = page
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        guard anchorData != page.candidateAnchor else {
            return CapturedPage(
                records: [],
                candidateAnchor: anchorData ?? Data(),
                healthKitChangeCount: 0
            )
        }
        return page
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }
}

private actor BlockingSeriesHealthData: HealthDataReading {
    private let spool: any QuantitySeriesSpooling
    private let sampleUUID: UUID
    private var readStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var readContinuation: CheckedContinuation<CapturedPage, Error>?

    init(spool: any QuantitySeriesSpooling, sampleUUID: UUID) {
        self.spool = spool
        self.sampleUUID = sampleUUID
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        readStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return try await withCheckedThrowingContinuation { readContinuation = $0 }
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func waitUntilReadStarted() async {
        if readStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finishReadByPersistingSeries() throws {
        let writer = try spool.makeWriter(sampleUUID: sampleUUID, expectedPointCount: 2)
        try writer.append(QuantitySeriesPoint(
            value: 72,
            startAt: "2026-08-02T08:00:00.000Z",
            endAt: "2026-08-02T08:00:00.500Z"
        ))
        try writer.append(QuantitySeriesPoint(
            value: 73,
            startAt: "2026-08-02T08:00:01.000Z",
            endAt: "2026-08-02T08:00:01.500Z"
        ))
        let reference = try writer.finish()
        let continuation = readContinuation
        readContinuation = nil
        continuation?.resume(returning: CapturedPage(
            records: [.quantity(makeQuantityRecord(
                uuid: sampleUUID,
                count: 2,
                seriesRef: reference
            ))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        ))
    }
}

private actor FullSpoolReplayHealthData: HealthDataReading {
    private let spool: any QuantitySeriesSpooling
    private let stateStore: MemoryStateStore
    private let previouslyReferencedUUID: UUID
    private let replayUUIDs: [UUID]
    private let newSeriesUUID: UUID
    private let newScalarUUIDs: [UUID]
    private var reads = 0
    private var reused = 0
    private var created = 0
    private var flushFirstStateObserved = false

    init(
        spool: any QuantitySeriesSpooling,
        stateStore: MemoryStateStore,
        previouslyReferencedUUID: UUID,
        replayUUIDs: [UUID],
        newSeriesUUID: UUID,
        newScalarUUIDs: [UUID]
    ) {
        self.spool = spool
        self.stateStore = stateStore
        self.previouslyReferencedUUID = previouslyReferencedUUID
        self.replayUUIDs = replayUUIDs
        self.newSeriesUUID = newSeriesUUID
        self.newScalarUUIDs = newScalarUUIDs
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        reads += 1
        guard anchorData != Data([8]) else {
            return CapturedPage(
                records: [],
                candidateAnchor: anchorData ?? Data(),
                healthKitChangeCount: 0
            )
        }

        let state = await stateStore.snapshot()
        let durableEvidenceWasReleased = try spool.existingReference(
            sampleUUID: previouslyReferencedUUID,
            expectedPointCount: 2
        ) == nil
        flushFirstStateObserved = durableEvidenceWasReleased
            && state.lanes[.heartRate]?.outbox.isEmpty == true
            && state.lanes[.heartRate]?.capturedAnchor == Data([7])
            && state.lanes[.heartRate]?.acknowledgedAnchor == Data([7])
        var records = try replayUUIDs.map { sampleUUID -> AppleHealthRecord in
            guard let reference = try spool.existingReference(
                sampleUUID: sampleUUID,
                expectedPointCount: 2
            ) else {
                throw HealthReadError.quantitySeriesSpoolUnavailable
            }
            reused += 1
            return .quantity(makeQuantityRecord(
                uuid: sampleUUID,
                count: 2,
                seriesRef: reference
            ))
        }
        let writer = try spool.makeWriter(sampleUUID: newSeriesUUID, expectedPointCount: 2)
        try writer.append(QuantitySeriesPoint(
            value: 72,
            startAt: "2026-08-02T08:00:00.000Z",
            endAt: "2026-08-02T08:00:00.500Z"
        ))
        try writer.append(QuantitySeriesPoint(
            value: 73,
            startAt: "2026-08-02T08:00:01.000Z",
            endAt: "2026-08-02T08:00:01.500Z"
        ))
        let newReference = try writer.finish()
        created += 1
        records.append(.quantity(makeQuantityRecord(
            uuid: newSeriesUUID,
            count: 2,
            seriesRef: newReference
        )))
        records.append(contentsOf: newScalarUUIDs.map {
            .quantity(makeQuantityRecord(uuid: $0))
        })
        return CapturedPage(
            records: records,
            candidateAnchor: Data([8]),
            healthKitChangeCount: records.count
        )
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func observedFlushFirstState() -> Bool { flushFirstStateObserved }

    func reusedSeriesCount() -> Int { reused }
    func createdSeriesCount() -> Int { created }
    func readCount() -> Int { reads }
}

private actor CapacityRecoveringSeriesHealthData: HealthDataReading {
    private let spool: any QuantitySeriesSpooling
    private let sampleUUID: UUID
    private var reads = 0
    private var capacityFailureObserved = false
    private var capacityFailureWaiters: [CheckedContinuation<Void, Never>] = []

    init(spool: any QuantitySeriesSpooling, sampleUUID: UUID) {
        self.spool = spool
        self.sampleUUID = sampleUUID
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        reads += 1
        guard anchorData != Data([2]) else {
            return CapturedPage(
                records: [],
                candidateAnchor: anchorData ?? Data(),
                healthKitChangeCount: 0
            )
        }

        let writer: any QuantitySeriesWriting
        do {
            writer = try spool.makeWriter(sampleUUID: sampleUUID, expectedPointCount: 2)
        } catch QuantitySeriesSpoolError.spoolCapacityReached {
            capacityFailureObserved = true
            let waiters = capacityFailureWaiters
            capacityFailureWaiters.removeAll()
            waiters.forEach { $0.resume() }
            throw HealthReadError.quantitySeriesSpoolCapacityReached
        }
        try writer.append(QuantitySeriesPoint(
            value: 72,
            startAt: "2026-08-02T08:00:00.000Z",
            endAt: "2026-08-02T08:00:00.500Z"
        ))
        try writer.append(QuantitySeriesPoint(
            value: 73,
            startAt: "2026-08-02T08:00:01.000Z",
            endAt: "2026-08-02T08:00:01.500Z"
        ))
        let reference = try writer.finish()
        return CapturedPage(
            records: [.quantity(makeQuantityRecord(
                uuid: sampleUUID,
                count: 2,
                seriesRef: reference
            ))],
            candidateAnchor: Data([2]),
            healthKitChangeCount: 1
        )
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func readCount() -> Int { reads }

    func waitUntilCapacityFailure() async {
        if capacityFailureObserved { return }
        await withCheckedContinuation { capacityFailureWaiters.append($0) }
    }
}

private actor FailingReadHealthData: HealthDataReading {
    private let error: HealthReadError
    private var reads = 0

    init(error: HealthReadError) {
        self.error = error
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        reads += 1
        throw error
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func readCount() -> Int { reads }
}

private enum ScriptedRefreshOutcome: Sendable {
    case unchanged
    case changed
    case missing
}

private actor ScriptedRefreshHealthData: HealthDataReading {
    private var pages: [CapturedPage]
    private var refreshOutcomes: [ScriptedRefreshOutcome]

    init(pages: [CapturedPage], refreshOutcomes: [ScriptedRefreshOutcome]) {
        self.pages = pages
        self.refreshOutcomes = refreshOutcomes
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        guard !pages.isEmpty else {
            return CapturedPage(
                records: [],
                candidateAnchor: anchorData ?? Data(),
                healthKitChangeCount: 0
            )
        }
        return pages.removeFirst()
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        guard !refreshOutcomes.isEmpty else { throw HealthReadError.unsupportedComposite }
        switch refreshOutcomes.removeFirst() {
        case .unchanged:
            var refreshed = record
            refreshed.setBaseRevision(baseRevision)
            return refreshed
        case .changed:
            return changedComposite(record, baseRevision: baseRevision)
        case .missing:
            throw HealthReadError.objectNotFound
        }
    }
}

private actor SelectiveRefreshHealthData: HealthDataReading {
    private let missingUUID: UUID

    init(missingUUID: UUID) { self.missingUUID = missingUUID }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}
    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        CapturedPage(records: [], candidateAnchor: anchorData ?? Data(), healthKitChangeCount: 0)
    }
    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        if record.identity.uuid == missingUUID { throw HealthReadError.objectNotFound }
        return changedComposite(record, baseRevision: baseRevision)
    }
}

private actor MutatingRefreshHealthData: HealthDataReading {
    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}
    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        CapturedPage(records: [], candidateAnchor: anchorData ?? Data(), healthKitChangeCount: 0)
    }
    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        changedComposite(record, baseRevision: baseRevision)
    }
}

private func changedComposite(
    _ record: AppleHealthRecord,
    baseRevision: Int
) -> AppleHealthRecord {
    guard case .workout(let workout) = record else { return record }
    return .workout(WorkoutRecord(
        uuid: workout.uuid,
        baseRevision: baseRevision,
        activityType: workout.activityType,
        startAt: workout.startAt,
        endAt: workout.endAt,
        source: workout.source,
        device: workout.device,
        metadata: workout.metadata,
        statisticsSource: workout.statisticsSource,
        activities: workout.activities,
        totalEnergy: QuantityTotal(value: 421, unit: "kcal"),
        totalDistance: workout.totalDistance
    ))
}

private actor BarrierHealthData: HealthDataReading {
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            if waiters.count == 2 {
                let ready = waiters
                waiters.removeAll()
                ready.forEach { $0.resume() }
            }
        }
        let isHeartRate = lane == .heartRate
        let uuid = UUID(uuidString: isHeartRate
            ? "66666666-6666-4666-8666-666666666666"
            : "77777777-7777-4777-8777-777777777777")!
        return CapturedPage(
            records: [.quantity(makeQuantityRecord(uuid: uuid))],
            candidateAnchor: Data([isHeartRate ? 1 : 2]),
            healthKitChangeCount: 1
        )
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }
}

private actor CancellationStagingHealthData: HealthDataReading {
    private let page: CapturedPage
    private var didStage = false
    private var readStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var readContinuation: CheckedContinuation<Void, Never>?

    init(page: CapturedPage) {
        self.page = page
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}
    nonisolated func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {}

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        guard !didStage else {
            return CapturedPage(
                records: [],
                candidateAnchor: anchorData ?? Data(),
                healthKitChangeCount: 0
            )
        }
        readStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { readContinuation = $0 }
        didStage = true
        return page
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func waitUntilReadStarted() async {
        if readStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseRead() {
        let continuation = readContinuation
        readContinuation = nil
        continuation?.resume()
    }
}

private actor ScriptedTransport: BatchSubmitting {
    private var results: [SubmissionResult]
    private var batches: [AppleHealthBatch] = []
    private var tokens: [String] = []
    init(results: [SubmissionResult]) { self.results = results }
    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        batches.append(batch)
        tokens.append(credential.bearerToken)
        guard !results.isEmpty else { return .retryable(code: "no_script", retryAfter: nil) }
        return results.removeFirst()
    }
    func submittedBatches() -> [AppleHealthBatch] { batches }
    func submittedTokens() -> [String] { tokens }
}

private actor BlockingAfterScriptedResultsTransport: BatchSubmitting {
    private var leadingResults: [SubmissionResult]
    private let blockedResult: SubmissionResult
    private var blockedSubmissionStarted = false
    private var blockedSubmissionStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var blockedSubmissionContinuation: CheckedContinuation<SubmissionResult, Never>?

    init(leadingResults: [SubmissionResult], blockedResult: SubmissionResult) {
        self.leadingResults = leadingResults
        self.blockedResult = blockedResult
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        if !leadingResults.isEmpty {
            return leadingResults.removeFirst()
        }
        blockedSubmissionStarted = true
        let waiters = blockedSubmissionStartWaiters
        blockedSubmissionStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { blockedSubmissionContinuation = $0 }
    }

    func waitUntilBlockedSubmissionStarted() async {
        if blockedSubmissionStarted { return }
        await withCheckedContinuation { blockedSubmissionStartWaiters.append($0) }
    }

    func finishBlockedSubmission() {
        let continuation = blockedSubmissionContinuation
        blockedSubmissionContinuation = nil
        continuation?.resume(returning: blockedResult)
    }
}

private actor DurableProgressBlockingTransport: BatchSubmitting {
    private let reporter: any DurableWorkProgressReporting
    private var checkpointReported = false
    private var checkpointWaiters: [CheckedContinuation<Void, Never>] = []
    private var resultContinuation: CheckedContinuation<SubmissionResult, Never>?

    init(reporter: any DurableWorkProgressReporting) {
        self.reporter = reporter
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        reporter.reportDurableWorkCompleted()
        checkpointReported = true
        let waiters = checkpointWaiters
        checkpointWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { resultContinuation = $0 }
    }

    func waitUntilCheckpointReported() async {
        if checkpointReported { return }
        await withCheckedContinuation { checkpointWaiters.append($0) }
    }

    func finish(with result: SubmissionResult) {
        let continuation = resultContinuation
        resultContinuation = nil
        continuation?.resume(returning: result)
    }
}

private actor CleanupScriptedTransport: BatchSubmitting {
    private let result: SubmissionResult
    private var cleanupFailures: [Set<SeriesCleanupReference>]
    private var cleanupCalls = 0
    private var cleanupReferenceCalls: [Set<SeriesCleanupReference>] = []

    init(
        result: SubmissionResult,
        cleanupFailures: [Set<SeriesCleanupReference>]
    ) {
        self.result = result
        self.cleanupFailures = cleanupFailures
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        result
    }

    func releaseAcceptedSeriesEvidence(
        _ references: Set<SeriesCleanupReference>
    ) async -> Set<SeriesCleanupReference> {
        cleanupCalls += 1
        cleanupReferenceCalls.append(references)
        guard !cleanupFailures.isEmpty else { return [] }
        return cleanupFailures.removeFirst()
    }

    func cleanupCallCount() -> Int { cleanupCalls }
    func cleanupReferences() -> [Set<SeriesCleanupReference>] { cleanupReferenceCalls }
}

private actor ControlledTransport: BatchSubmitting {
    private let subsequentResult: SubmissionResult
    private var firstStarted = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstResult: CheckedContinuation<SubmissionResult, Never>?
    private var submissionCount = 0

    init(
        subsequentResult: SubmissionResult = .retryable(
            code: "test_stop",
            retryAfter: nil
        )
    ) {
        self.subsequentResult = subsequentResult
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        submissionCount += 1
        guard submissionCount == 1 else {
            return subsequentResult
        }
        firstStarted = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { firstResult = $0 }
    }

    func waitUntilFirstSubmission() async {
        if firstStarted { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func completeFirst(with result: SubmissionResult) {
        let continuation = firstResult
        firstResult = nil
        continuation?.resume(returning: result)
    }

    func numberOfSubmissions() -> Int { submissionCount }
}

private actor PauseAwareSeriesTransport: BatchSubmitting {
    private var events: [String] = []
    private var firstChunkStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishWaiter: CheckedContinuation<Void, Never>?

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        .retryable(code: "ungated_submit_unexpected", retryAfter: nil)
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential,
        continuation: SubmissionContinuation
    ) async -> SubmissionResult {
        guard continuation.isActive else { return .cancelled }
        events.append("chunk-0")
        firstChunkStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { finishWaiter = $0 }
        guard continuation.isActive else { return .cancelled }
        events.append("chunk-1")
        guard continuation.isActive else { return .cancelled }
        events.append("parent")
        return .retryable(code: "unexpected_parent", retryAfter: nil)
    }

    func waitUntilFirstChunkStarted() async {
        if firstChunkStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finishFirstChunk() {
        let waiter = finishWaiter
        finishWaiter = nil
        waiter?.resume()
    }

    func requestEvents() -> [String] { events }
}

private actor ResetCleanupTransport: BatchSubmitting {
    private let cleanupSucceeds: Bool

    init(cleanupSucceeds: Bool) {
        self.cleanupSucceeds = cleanupSucceeds
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        .retryable(code: "unused", retryAfter: nil)
    }

    func releaseAllSeriesEvidence() async -> Bool { cleanupSucceeds }
}

private actor FencedSeriesCleanupTransport: BatchSubmitting {
    private let spool: any QuantitySeriesSpooling
    private var cleanupPerformed = false
    private var cleanupWaiters: [CheckedContinuation<Void, Never>] = []
    private var cleanupMayReturn = false
    private var cleanupReturnWaiter: CheckedContinuation<Void, Never>?

    init(spool: any QuantitySeriesSpooling) {
        self.spool = spool
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        .retryable(code: "unused", retryAfter: nil)
    }

    func releaseAllSeriesEvidence() async -> Bool {
        let succeeded: Bool
        do {
            try spool.removeAllEvidence()
            succeeded = true
        } catch {
            succeeded = false
        }
        cleanupPerformed = true
        let waiters = cleanupWaiters
        cleanupWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !cleanupMayReturn {
            await withCheckedContinuation { cleanupReturnWaiter = $0 }
        }
        return succeeded
    }

    func waitUntilCleanupPerformed() async {
        if cleanupPerformed { return }
        await withCheckedContinuation { cleanupWaiters.append($0) }
    }

    func allowCleanupToReturn() {
        cleanupMayReturn = true
        let waiter = cleanupReturnWaiter
        cleanupReturnWaiter = nil
        waiter?.resume()
    }
}

private actor SpoolCleaningAcceptedTransport: BatchSubmitting {
    private let spool: any QuantitySeriesSpooling
    private var submissions = 0

    init(spool: any QuantitySeriesSpooling) {
        self.spool = spool
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        submissions += 1
        return .accepted(IntakeReceipt(
            accepted: true,
            receiptID: submissions,
            status: "accepted",
            operation: "accepted",
            queueState: "queued",
            objectCount: batch.records.count,
            projectedCount: 0,
            unmappedCount: 0,
            objectRevisions: batch.records.indices.map {
                ObjectRevision(ordinal: $0, revision: 1, disposition: "head")
            }
        ))
    }

    func releaseAcceptedSeriesEvidence(
        _ references: Set<SeriesCleanupReference>
    ) async -> Set<SeriesCleanupReference> {
        var failures: Set<SeriesCleanupReference> = []
        for reference in references {
            do {
                try spool.removeAcceptedEvidence(sampleUUID: reference.sampleUUID)
            } catch {
                failures.insert(reference)
            }
        }
        return failures
    }

    func submissionCount() -> Int { submissions }
}

private actor BlockingCleanupAcceptedTransport: BatchSubmitting {
    private let spool: any QuantitySeriesSpooling
    private var submissions = 0
    private var cleanupCalls = 0
    private var cleanupStarted = false
    private var cleanupStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var cleanupMayFinish = false
    private var cleanupFinishWaiter: CheckedContinuation<Void, Never>?

    init(spool: any QuantitySeriesSpooling) {
        self.spool = spool
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        submissions += 1
        return .accepted(acceptedReceipt(for: batch, receiptID: submissions))
    }

    func releaseAcceptedSeriesEvidence(
        _ references: Set<SeriesCleanupReference>
    ) async -> Set<SeriesCleanupReference> {
        cleanupCalls += 1
        if cleanupCalls == 1 {
            cleanupStarted = true
            let waiters = cleanupStartWaiters
            cleanupStartWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !cleanupMayFinish {
                await withCheckedContinuation { cleanupFinishWaiter = $0 }
            }
        }
        return removeSeriesEvidence(references, from: spool)
    }

    func waitUntilCleanupStarted() async {
        if cleanupStarted { return }
        await withCheckedContinuation { cleanupStartWaiters.append($0) }
    }

    func allowCleanupToFinish() {
        cleanupMayFinish = true
        let waiter = cleanupFinishWaiter
        cleanupFinishWaiter = nil
        waiter?.resume()
    }
}

private actor BlockingSubmissionSpoolTransport: BatchSubmitting {
    private let spool: any QuantitySeriesSpooling
    private var submissions = 0
    private var submissionStarted = false
    private var submissionStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var submissionMayFinish = false
    private var submissionFinishWaiter: CheckedContinuation<Void, Never>?

    init(spool: any QuantitySeriesSpooling) {
        self.spool = spool
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        submissions += 1
        if submissions == 1 {
            submissionStarted = true
            let waiters = submissionStartWaiters
            submissionStartWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !submissionMayFinish {
                await withCheckedContinuation { submissionFinishWaiter = $0 }
            }
        }
        return .accepted(acceptedReceipt(for: batch, receiptID: submissions))
    }

    func releaseAcceptedSeriesEvidence(
        _ references: Set<SeriesCleanupReference>
    ) async -> Set<SeriesCleanupReference> {
        removeSeriesEvidence(references, from: spool)
    }

    func waitUntilSubmissionStarted() async {
        if submissionStarted { return }
        await withCheckedContinuation { submissionStartWaiters.append($0) }
    }

    func allowSubmissionToFinish() {
        submissionMayFinish = true
        let waiter = submissionFinishWaiter
        submissionFinishWaiter = nil
        waiter?.resume()
    }
}

private func acceptedReceipt(for batch: AppleHealthBatch, receiptID: Int) -> IntakeReceipt {
    IntakeReceipt(
        accepted: true,
        receiptID: receiptID,
        status: "accepted",
        operation: "accepted",
        queueState: "queued",
        objectCount: batch.records.count,
        projectedCount: 0,
        unmappedCount: 0,
        objectRevisions: batch.records.indices.map {
            ObjectRevision(ordinal: $0, revision: 1, disposition: "head")
        }
    )
}

private func removeSeriesEvidence(
    _ references: Set<SeriesCleanupReference>,
    from spool: any QuantitySeriesSpooling
) -> Set<SeriesCleanupReference> {
    var failures: Set<SeriesCleanupReference> = []
    for reference in references {
        do {
            try spool.removeAcceptedEvidence(sampleUUID: reference.sampleUUID)
        } catch {
            failures.insert(reference)
        }
    }
    return failures
}

private actor BlockingUnauthorizedTransport: BatchSubmitting {
    private let acceptedResult: SubmissionResult
    private var tokens: [String] = []
    private var firstStarted = false
    private var firstStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstResult: CheckedContinuation<SubmissionResult, Never>?

    init(acceptedResult: SubmissionResult) {
        self.acceptedResult = acceptedResult
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        tokens.append(credential.bearerToken)
        guard tokens.count == 1 else { return acceptedResult }

        firstStarted = true
        let waiters = firstStartedWaiters
        firstStartedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { firstResult = $0 }
    }

    func waitUntilFirstSubmission() async {
        if firstStarted { return }
        await withCheckedContinuation { firstStartedWaiters.append($0) }
    }

    func completeFirstAsUnauthorized() {
        let continuation = firstResult
        firstResult = nil
        continuation?.resume(returning: .unauthorized)
    }

    func submittedTokens() -> [String] { tokens }
}

private actor BlockingProgressTransport: BatchSubmitting {
    private let result: SubmissionResult
    private var submissionStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var resultContinuation: CheckedContinuation<SubmissionResult, Never>?

    init(result: SubmissionResult) {
        self.result = result
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        submissionStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        return await withCheckedContinuation { resultContinuation = $0 }
    }

    func waitUntilSubmissionStarted() async {
        if submissionStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func finishSubmission() {
        let continuation = resultContinuation
        resultContinuation = nil
        continuation?.resume(returning: result)
    }
}

private actor BlockingPacedTransport: BatchSubmitting {
    private var permitWaitStarted = false
    private var permitStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var permitContinuation: CheckedContinuation<Void, Never>?
    private var requests = 0

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        .permanent(code: "unexpected_unpaced_submission")
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential,
        continuation: SubmissionContinuation
    ) async -> SubmissionResult {
        permitWaitStarted = true
        let waiters = permitStartWaiters
        permitStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { permitContinuation = $0 }
        guard continuation.isActive else { return .cancelled }
        requests += 1
        return .permanent(code: "unexpected_request_after_pause")
    }

    func waitUntilPermitWaitStarted() async {
        if permitWaitStarted { return }
        await withCheckedContinuation { permitStartWaiters.append($0) }
    }

    func releasePermit() {
        let continuation = permitContinuation
        permitContinuation = nil
        continuation?.resume()
    }

    func requestCount() -> Int { requests }
}

private final class ObservableHealthData: HealthDataReading, @unchecked Sendable {
    private let lock = NSLock()
    private var observer: (@Sendable (SyncLane, ObserverCompletion) -> Void)?
    private let page: CapturedPage
    private let counter = AsyncCounter()

    init(page: CapturedPage) { self.page = page }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}

    func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        lock.withLock { observer = handler }
    }

    func trigger(_ lane: SyncLane, completion: @escaping () -> Void) {
        let handler = lock.withLock { observer }
        handler?(lane, ObserverCompletion(completion))
    }

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        await counter.increment()
        return page
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func readCount() async -> Int { await counter.value() }
}

private final class ObserverPagingHealthData: HealthDataReading, @unchecked Sendable {
    private let lock = NSLock()
    private var pages: [CapturedPage]
    private var observer: (@Sendable (SyncLane, ObserverCompletion) -> Void)?
    private var reads = 0

    init(pages: [CapturedPage]) { self.pages = pages }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}

    func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        lock.withLock { observer = handler }
    }

    func trigger(_ lane: SyncLane, completion: @escaping @Sendable () -> Void) {
        let handler = lock.withLock { observer }
        handler?(lane, ObserverCompletion(completion))
    }

    func append(_ page: CapturedPage) {
        lock.withLock { pages.append(page) }
    }

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        lock.withLock {
            reads += 1
            guard !pages.isEmpty else {
                return CapturedPage(
                    records: [],
                    candidateAnchor: anchorData ?? Data(),
                    healthKitChangeCount: 0
                )
            }
            return pages.removeFirst()
        }
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func readCount() -> Int { lock.withLock { reads } }
}

private final class SupersededObserverHealthData: HealthDataReading, @unchecked Sendable {
    private let lock = NSLock()
    private let first: CapturedPage
    private let second: CapturedPage
    private var observer: (@Sendable (SyncLane, ObserverCompletion) -> Void)?
    private var reads = 0
    private var firstReadStarted = false
    private var firstReadReleaseRequested = false
    private var firstReadStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var firstReadContinuation: CheckedContinuation<Void, Never>?

    init(first: CapturedPage, second: CapturedPage) {
        self.first = first
        self.second = second
    }

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}

    func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        lock.withLock { observer = handler }
    }

    func trigger(_ lane: SyncLane, completion: @escaping @Sendable () -> Void) {
        let handler = lock.withLock { observer }
        handler?(lane, ObserverCompletion(completion))
    }

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        let read = lock.withLock { () -> (number: Int, waiters: [CheckedContinuation<Void, Never>]) in
            reads += 1
            guard reads == 1 else { return (reads, []) }
            firstReadStarted = true
            let waiters = firstReadStartWaiters
            firstReadStartWaiters.removeAll()
            return (reads, waiters)
        }
        read.waiters.forEach { $0.resume() }

        if read.number == 1 {
            await withCheckedContinuation { continuation in
                let releaseImmediately = lock.withLock { () -> Bool in
                    guard !firstReadReleaseRequested else { return true }
                    firstReadContinuation = continuation
                    return false
                }
                if releaseImmediately { continuation.resume() }
            }
        }

        switch anchorData {
        case nil:
            return first
        case first.candidateAnchor:
            return second
        default:
            return CapturedPage(
                records: [],
                candidateAnchor: anchorData ?? Data(),
                healthKitChangeCount: 0
            )
        }
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func waitUntilFirstReadStarted() async {
        if lock.withLock({ firstReadStarted }) { return }
        await withCheckedContinuation { continuation in
            let alreadyStarted = lock.withLock { () -> Bool in
                guard !firstReadStarted else { return true }
                firstReadStartWaiters.append(continuation)
                return false
            }
            if alreadyStarted { continuation.resume() }
        }
    }

    func releaseFirstRead() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            firstReadReleaseRequested = true
            let continuation = firstReadContinuation
            firstReadContinuation = nil
            return continuation
        }
        continuation?.resume()
    }

    func readCount() -> Int { lock.withLock { reads } }
}

private final class ObserverOrderingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    private var stateAtCompletion: CompanionState?
    private var readCountAtCompletion: Int?

    func recordCompletion(state: CompanionState, readCount: Int) {
        lock.withLock {
            stateAtCompletion = state
            readCountAtCompletion = readCount
            events.append("completion")
        }
    }

    func recordUpload() {
        lock.withLock { events.append("upload") }
    }

    func snapshot() -> (
        events: [String],
        stateAtCompletion: CompanionState?,
        readCountAtCompletion: Int?
    ) {
        lock.withLock { (events, stateAtCompletion, readCountAtCompletion) }
    }
}

private actor ObserverOrderingTransport: BatchSubmitting {
    private let result: SubmissionResult
    private let probe: ObserverOrderingProbe
    private var submissionCount = 0
    private var firstSubmissionWaiters: [CheckedContinuation<Void, Never>] = []

    init(result: SubmissionResult, probe: ObserverOrderingProbe) {
        self.result = result
        self.probe = probe
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        submissionCount += 1
        probe.recordUpload()
        if submissionCount == 1 {
            let waiters = firstSubmissionWaiters
            firstSubmissionWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        return result
    }

    func waitUntilFirstSubmission() async {
        if submissionCount > 0 { return }
        await withCheckedContinuation { firstSubmissionWaiters.append($0) }
    }
}

private final class LockedDateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    func now() -> Date {
        lock.withLock { value }
    }

    func set(_ value: Date) {
        lock.withLock { self.value = value }
    }
}

private final class RetrySleepProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var delays: [TimeInterval] = []
    private var order: [UUID] = []
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var cancelledBeforeRegistration: Set<UUID> = []

    func sleep(_ delay: TimeInterval) async throws {
        let id = UUID()
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let wasCancelled = lock.withLock { () -> Bool in
                    if cancelledBeforeRegistration.remove(id) != nil { return true }
                    delays.append(delay)
                    order.append(id)
                    waiters[id] = continuation
                    return false
                }
                if wasCancelled {
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let continuation = self.lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let continuation = self.waiters.removeValue(forKey: id) else {
                    self.cancelledBeforeRegistration.insert(id)
                    return nil
                }
                self.order.removeAll { $0 == id }
                return continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func pendingCount() -> Int {
        lock.withLock { waiters.count }
    }

    func recordedDelays() -> [TimeInterval] {
        lock.withLock { delays }
    }

    func fireNext() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let id = order.first else { return nil }
            order.removeFirst()
            return waiters.removeValue(forKey: id)
        }
        continuation?.resume()
    }
}

private final class UncancellableRetrySleepProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func sleep(_ delay: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { waiters.append(continuation) }
        }
    }

    func pendingCount() -> Int {
        lock.withLock { waiters.count }
    }

    func fireNext() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard !waiters.isEmpty else { return nil }
            return waiters.removeFirst()
        }
        continuation?.resume()
    }
}

private actor AsyncCounter {
    private var count = 0
    func increment() { count += 1 }
    func value() -> Int { count }
}

private final class AuthorizationHealthData: HealthDataReading, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [String] = []

    func requestAuthorization() async throws {
        lock.withLock { recordedEvents.append("authorization") }
    }

    func enableBackgroundDelivery() async throws {
        lock.withLock { recordedEvents.append("background") }
    }

    func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        lock.withLock { recordedEvents.append("observers") }
    }

    func replaceObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        lock.withLock { recordedEvents.append("replace_observers") }
    }

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        CapturedPage(records: [], candidateAnchor: anchorData ?? Data(), healthKitChangeCount: 0)
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func events() -> [String] { lock.withLock { recordedEvents } }
}

private final class LifecycleHealthData: HealthDataReading, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [String] = []

    func requestAuthorization() async throws {}
    func enableBackgroundDelivery() async throws {}

    func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        lock.withLock { recordedEvents.append("observers") }
    }

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        lock.withLock { recordedEvents.append("read:\(lane.rawValue)") }
        return CapturedPage(
            records: [],
            candidateAnchor: anchorData ?? Data(),
            healthKitChangeCount: 0
        )
    }

    func refreshComposite(
        _ record: AppleHealthRecord,
        baseRevision: Int
    ) async throws -> AppleHealthRecord {
        throw HealthReadError.unsupportedComposite
    }

    func events() -> [String] { lock.withLock { recordedEvents } }
    func resetEvents() { lock.withLock { recordedEvents.removeAll() } }
}
