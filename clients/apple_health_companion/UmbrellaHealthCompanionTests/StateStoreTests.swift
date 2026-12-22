import XCTest
@testable import UmbrellaHealthCompanion

final class StateStoreTests: XCTestCase {
    func testScanStatusEndpointIsDerivedFromTheCanonicalIntakeEndpoint() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://example.invalid:443/api/"))
        let credential = try CompanionCredential(
            endpoint: endpoint,
            bearerToken: String(repeating: "t", count: 32)
        )

        XCTAssertEqual(
            credential.intakeEndpoint.absoluteString,
            "https://example.invalid/api/health/apple/batches"
        )
        XCTAssertEqual(
            credential.scanStatusEndpoint?.absoluteString,
            "https://example.invalid/api/health/apple/scan-status"
        )
        // The side channel can never point at a different host than the intake.
        XCTAssertEqual(credential.scanStatusEndpoint?.host, credential.intakeEndpoint.host)
        XCTAssertEqual(credential.scanStatusEndpoint?.scheme, "https")
    }

    func testProtectedStateRoundTripsCapturedAndAcknowledgedAnchorsSeparately() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("state.json")
        let store = FileCompanionStateStore(fileURL: file)
        var state = CompanionState.empty(
            installationID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        )
        state.destinationID = String(repeating: "a", count: 64)
        state.pendingSeriesCleanup = [SeriesCleanupReference(
            sampleUUID: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
            expectedPointCount: 2_001
        )]
        state.seriesCleanupErrorCode = "series_spool_cleanup_failed"
        var lane = state.lanes[.heartRate]!
        lane.capturedAnchor = Data([2])
        lane.acknowledgedAnchor = Data([1])
        lane.importProgress = LaneImportProgress(
            baselineAvailable: true,
            discoveredRecordCount: 3,
            serverConfirmedRecordCount: 1,
            knownOpenRecordCount: 2,
            resolvedWithoutConfirmationRecordCount: 0,
            catchUpComplete: false
        )
        lane.outbox = [PendingPage(
            pageID: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(batchID: "persisted", records: [.quantity(makeQuantityRecord())]),
            candidateAnchor: Data([2]),
            attemptCount: 1,
            stagedAt: Date(timeIntervalSince1970: 100),
            retryNotBefore: Date(timeIntervalSince1970: 200),
            lastErrorCode: "transport_unavailable",
            serverAcceptanceRecorded: false
        )]
        state.lanes[.heartRate] = lane
        try await store.save(state)

        let loaded = try await store.load()
        XCTAssertEqual(loaded, state)
        let values = try file.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testCorruptStateFailsClosedWithoutRegeneratingInstallationIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("state.json")
        try Data("not-json".utf8).write(to: file)
        let store = FileCompanionStateStore(fileURL: file)

        do {
            _ = try await store.load()
            XCTFail("corrupt state must not be reset")
        } catch {
            XCTAssertEqual(error as? StateStoreError, .corruptState)
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("not-json".utf8))
    }

    func testMissingStateCreatesOneStableInstallationIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileCompanionStateStore(fileURL: root.appendingPathComponent("state.json"))
        let first = try await store.load()
        let second = try await store.load()
        XCTAssertEqual(first.installationID, second.installationID)
        XCTAssertEqual(first.lanes.count, SyncLane.allCases.count)
    }

    func testAtomicUpdatesPreserveConcurrentLaneMutations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FileCompanionStateStore(fileURL: root.appendingPathComponent("state.json"))
        _ = try await store.load()

        async let heartRate: Void = store.update { state in
            var lane = state.lanes[.heartRate] ?? .empty
            lane.capturedAnchor = Data([1])
            state.lanes[.heartRate] = lane
        }
        async let bodyMass: Void = store.update { state in
            var lane = state.lanes[.bodyMass] ?? .empty
            lane.capturedAnchor = Data([2])
            state.lanes[.bodyMass] = lane
        }
        _ = try await (heartRate, bodyMass)

        let state = try await store.load()
        XCTAssertEqual(state.lanes[.heartRate]?.capturedAnchor, Data([1]))
        XCTAssertEqual(state.lanes[.bodyMass]?.capturedAnchor, Data([2]))
    }

    func testLegacyStateWithoutActivationFlagDecodesFailClosed() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(CompanionState.empty())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "syncEnabled")
        object.removeValue(forKey: "destinationID")
        object.removeValue(forKey: "pendingSeriesCleanup")
        object.removeValue(forKey: "seriesCleanupErrorCode")
        let legacy = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(CompanionState.self, from: legacy)

        XCTAssertFalse(decoded.syncEnabled)
        XCTAssertNil(decoded.destinationID)
        XCTAssertTrue(decoded.pendingSeriesCleanup.isEmpty)
        XCTAssertNil(decoded.seriesCleanupErrorCode)
    }

    func testLegacyPendingPageWithoutDispositionDecodesAsRetryable() throws {
        let pending = PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(batchID: "legacy", records: [.quantity(makeQuantityRecord())]),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil
        )
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(pending)) as? [String: Any]
        )
        object.removeValue(forKey: "retryDisposition")

        let decoded = try JSONDecoder().decode(
            PendingPage.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertNil(decoded.retryDisposition)
    }

    func testLegacyLaneWithoutImportProgressKeepsBaselineUnavailable() throws {
        var lane = LaneState.empty
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "legacy-progress",
                records: [.quantity(makeQuantityRecord())]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: Date(timeIntervalSince1970: 1),
            retryNotBefore: nil,
            lastErrorCode: nil,
            serverAcceptanceRecorded: false
        )]
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(lane)) as? [String: Any]
        )
        object.removeValue(forKey: "importProgress")
        var outbox = try XCTUnwrap(object["outbox"] as? [[String: Any]])
        outbox[0].removeValue(forKey: "serverAcceptanceRecorded")
        object["outbox"] = outbox

        let decoded = try JSONDecoder().decode(
            LaneState.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertNil(decoded.importProgress)
        XCTAssertNil(decoded.outbox.first?.serverAcceptanceRecorded)
    }

    func testImportProgressDecodeRejectsInconsistentCounters() throws {
        let invalid: [String: Any] = [
            "baselineAvailable": true,
            "discoveredRecordCount": 1,
            "serverConfirmedRecordCount": 1,
            "knownOpenRecordCount": 1,
            "resolvedWithoutConfirmationRecordCount": 0,
            "catchUpComplete": false
        ]

        XCTAssertThrowsError(
            try JSONDecoder().decode(
                LaneImportProgress.self,
                from: JSONSerialization.data(withJSONObject: invalid)
            )
        )
    }

    func testImportProgressWithoutResolvedCounterDecodesAdditively() throws {
        let previous: [String: Any] = [
            "baselineAvailable": true,
            "discoveredRecordCount": 2,
            "serverConfirmedRecordCount": 1,
            "knownOpenRecordCount": 1,
            "catchUpComplete": false
        ]

        let decoded = try JSONDecoder().decode(
            LaneImportProgress.self,
            from: JSONSerialization.data(withJSONObject: previous)
        )

        XCTAssertEqual(decoded.resolvedWithoutConfirmationRecordCount, 0)
    }

    func testDecodeCompactsLegacyImmutableRevisionAndTerminalMaps() throws {
        var state = CompanionState.empty()
        let quantityKey = RecordIdentity(
            kind: .quantity,
            uuid: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        ).storageKey
        let sleepKey = RecordIdentity(
            kind: .sleepSample,
            uuid: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        ).storageKey
        let workoutKey = RecordIdentity(
            kind: .workout,
            uuid: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        ).storageKey
        state.serverRevisions = [quantityKey: 1, workoutKey: 2]
        state.terminalObjects = [sleepKey, workoutKey]

        let decoded = try JSONDecoder().decode(
            CompanionState.self,
            from: JSONEncoder().encode(state)
        )

        XCTAssertEqual(decoded.serverRevisions, [workoutKey: 2])
        XCTAssertEqual(decoded.terminalObjects, [workoutKey])
    }
}
