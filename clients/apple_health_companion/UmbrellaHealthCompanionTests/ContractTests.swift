import XCTest
import HealthKit
@testable import UmbrellaHealthCompanion

final class ContractTests: XCTestCase {
    func testScanStatusReportEncodesTheClosedServerFieldSet() throws {
        let report = ScanStatusReport(
            reportedAt: "2026-08-01T09:00:00Z",
            lanes: [
                ScanStatusLane(
                    lane: SyncLane.heartRate.rawValue,
                    scanState: "scanning",
                    baselineAvailable: true,
                    discoveredRecordCount: 12,
                    confirmedRecordCount: 4,
                    openRecordCount: 8,
                    resolvedWithoutConfirmationCount: 0,
                    catchUpComplete: false
                )
            ]
        )

        let data = try JSONEncoder().encode(report)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(Set(json.keys), ["schema_version", "reported_at", "lanes"])
        XCTAssertEqual(json["schema_version"] as? Int, 1)

        let lanes = try XCTUnwrap(json["lanes"] as? [[String: Any]])
        XCTAssertEqual(Set(lanes[0].keys), [
            "lane", "scan_state", "baseline_available", "discovered_record_count",
            "confirmed_record_count", "open_record_count",
            "resolved_without_confirmation_count", "catch_up_complete"
        ])
        XCTAssertEqual(lanes[0]["lane"] as? String, "v2.quantity.heart-rate")

        // The report carries progress counters only, never a health value.
        let encoded = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(encoded.contains("value"))
        XCTAssertFalse(encoded.contains("uuid"))
        XCTAssertLessThanOrEqual(data.count, AppleHealthContract.maximumScanStatusBytes)
    }

    func testScanStatusFingerprintIgnoresTheTimestampButNotTheCounters() {
        let lane = ScanStatusLane(
            lane: "v2.workouts",
            scanState: "caught_up",
            baselineAvailable: true,
            discoveredRecordCount: 5,
            confirmedRecordCount: 5,
            openRecordCount: 0,
            resolvedWithoutConfirmationCount: 0,
            catchUpComplete: true
        )
        let first = ScanStatusReport(reportedAt: "2026-08-01T09:00:00Z", lanes: [lane])
        let later = ScanStatusReport(reportedAt: "2026-08-01T10:00:00Z", lanes: [lane])

        XCTAssertEqual(first.contentFingerprint, later.contentFingerprint)

        let advanced = ScanStatusReport(
            reportedAt: "2026-08-01T10:00:00Z",
            lanes: [
                ScanStatusLane(
                    lane: lane.lane,
                    scanState: lane.scanState,
                    baselineAvailable: lane.baselineAvailable,
                    discoveredRecordCount: 6,
                    confirmedRecordCount: lane.confirmedRecordCount,
                    openRecordCount: lane.openRecordCount,
                    resolvedWithoutConfirmationCount: lane.resolvedWithoutConfirmationCount,
                    catchUpComplete: lane.catchUpComplete
                )
            ]
        )

        XCTAssertNotEqual(first.contentFingerprint, advanced.contentFingerprint)
    }

    func testVersionThreeQuantitySeriesUsesAClosedChunkReference() throws {
        let record = makeQuantityRecord(
            count: 100_001,
            seriesRef: QuantitySeriesReference()
        )
        let batch = AppleHealthBatch(batchID: "batch-v3", records: [.quantity(record)])
        let data = try JSONEncoder().encode(batch)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["schema_version"] as? Int, 3)
        XCTAssertEqual(json["batch_id"] as? String, "batch-v3")
        let records = try XCTUnwrap(json["records"] as? [[String: Any]])
        XCTAssertEqual(records[0]["kind"] as? String, "quantity")
        XCTAssertEqual(records[0]["count"] as? Int, 100_001)
        XCTAssertEqual(
            (records[0]["series_ref"] as? [String: Any])?["protocol"] as? String,
            "chunked-v1"
        )
        XCTAssertNil(records[0]["series"])
        XCTAssertNil(records[0]["future"])
    }

    func testPersistedVersionTwoInlineSeriesStillDecodes() throws {
        let data = Data(#"{"schema_version":2,"batch_id":"persisted-v2","records":[{"kind":"quantity","uuid":"11111111-1111-4111-8111-111111111111","type":"HKQuantityTypeIdentifierHeartRate","value":72,"unit":"count/min","count":2,"start_at":"2026-08-02T08:00:00.000Z","end_at":"2026-08-02T08:01:00.000Z","source":{"bundle_id":"com.apple.health"},"device":null,"metadata":null,"series":[{"value":70,"start_at":"2026-08-02T08:00:00.000Z","end_at":"2026-08-02T08:00:00.000Z"},{"value":72,"start_at":"2026-08-02T08:01:00.000Z","end_at":"2026-08-02T08:01:00.000Z"}]}]}"#.utf8)
        let batch = try JSONDecoder().decode(AppleHealthBatch.self, from: data)

        XCTAssertEqual(batch.schemaVersion, 2)
        guard case .quantity(let quantity) = batch.records.first else {
            return XCTFail("expected persisted quantity")
        }
        XCTAssertEqual(quantity.series?.count, 2)
        XCTAssertNil(quantity.seriesRef)
    }

    func testRawSleepSampleDoesNotInventSessionOrTimezone() throws {
        let record = SleepSampleRecord(
            uuid: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!,
            value: "HKCategoryValueSleepAnalysisAsleepCore",
            startAt: "2026-08-02T00:00:00.000Z",
            endAt: "2026-08-02T00:30:00.000Z",
            source: makeSource(),
            device: nil,
            metadata: nil
        )
        let data = try JSONEncoder().encode(AppleHealthRecord.sleepSample(record))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["kind"] as? String, "sleep_sample")
        XCTAssertNil(json["timezone"])
        XCTAssertNil(json["segments"])
        XCTAssertNil(json["anchor_value"])
    }

    func testRecordIdentitiesKeepRawSleepSeparateFromDerivedSession() {
        let uuid = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        XCTAssertNotEqual(
            RecordIdentity(kind: .sleepSample, uuid: uuid).storageKey,
            RecordIdentity(kind: .sleepSession, uuid: uuid).storageKey
        )
    }

    func testCredentialValidationMatchesServerBearerAndRejectsUnsafeURLs() throws {
        let token = String(repeating: "a", count: 32) + ".-_~+/="
        XCTAssertNoThrow(try CompanionCredential(
            endpoint: URL(string: "https://example.invalid")!,
            bearerToken: token
        ))
        XCTAssertThrowsError(try CompanionCredential(
            endpoint: URL(string: "http://example.invalid")!,
            bearerToken: token
        ))
        XCTAssertThrowsError(try CompanionCredential(
            endpoint: URL(string: "https://user:secret@invalid")!,
            bearerToken: token
        ))
        XCTAssertThrowsError(try CompanionCredential(
            endpoint: URL(string: "https://example.invalid?token=bad")!,
            bearerToken: token
        ))
        XCTAssertThrowsError(try CompanionCredential(
            endpoint: URL(string: "https://example.invalid")!,
            bearerToken: String(repeating: "a", count: 31)
        ))
        XCTAssertThrowsError(try CompanionCredential(
            endpoint: URL(string: "https://example.invalid")!,
            bearerToken: String(repeating: "a", count: 32) + " "
        ))
    }

    func testCredentialDecodingCannotBypassValidation() throws {
        let invalidEndpoint = Data(#"{"endpoint":"http://example.invalid","bearerToken":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#.utf8)
        let invalidToken = Data(#"{"endpoint":"https://example.invalid","bearerToken":"short"}"#.utf8)

        XCTAssertThrowsError(try JSONDecoder().decode(CompanionCredential.self, from: invalidEndpoint))
        XCTAssertThrowsError(try JSONDecoder().decode(CompanionCredential.self, from: invalidToken))
    }

    func testCredentialDestinationBindingCanonicalizesEquivalentEndpoints() throws {
        let token = String(repeating: "a", count: 32)
        let plain = try CompanionCredential(
            endpoint: XCTUnwrap(URL(string: "https://EXAMPLE.invalid")),
            bearerToken: token
        )
        let normalized = try CompanionCredential(
            endpoint: XCTUnwrap(URL(string: "https://example.invalid:443/")),
            bearerToken: token
        )
        let otherPort = try CompanionCredential(
            endpoint: XCTUnwrap(URL(string: "https://example.invalid:444/")),
            bearerToken: token
        )
        let otherPath = try CompanionCredential(
            endpoint: XCTUnwrap(URL(string: "https://example.invalid/api")),
            bearerToken: token
        )

        XCTAssertEqual(plain.destinationID, normalized.destinationID)
        XCTAssertEqual(plain.intakeEndpoint.absoluteString, "https://example.invalid/health/apple/batches")
        XCTAssertNotEqual(plain.destinationID, otherPort.destinationID)
        XCTAssertNotEqual(plain.destinationID, otherPath.destinationID)
    }

    func testSeriesManifestRecordSizeDoesNotGrowWithPointCount() throws {
        let record = makeQuantityRecord(
            count: 100_000_000,
            seriesRef: QuantitySeriesReference()
        )

        XCTAssertLessThanOrEqual(
            try JSONEncoder().encode(AppleHealthRecord.quantity(record)).count,
            AppleHealthContract.maximumIndividualRecordBytes
        )
    }

    func testMaximumWorkoutActivitiesStayInsideIndividualEnvelope() throws {
        let activities = (1...AppleHealthContract.maximumWorkoutActivities).map { index in
            let suffix = String(format: "%012x", index)
            return WorkoutActivityRecord(
                uuid: UUID(uuidString: "00000000-0000-4000-8000-\(suffix)")!,
                activityType: "HKWorkoutActivityTypeRunning",
                startAt: "2026-08-02T08:00:00+02:00",
                endAt: "2026-08-02T08:00:00+02:00"
            )
        }
        let record = makeWorkoutRecord(activities: activities)

        XCTAssertEqual(record.activities.count, 3_000)
        XCTAssertLessThanOrEqual(
            try JSONEncoder().encode(AppleHealthRecord.workout(record)).count,
            AppleHealthContract.maximumIndividualRecordBytes
        )
    }

    func testMetadataTimezoneKeepsCanonicalIANAAndPreservesFoundationRawValue() throws {
        XCTAssertEqual(
            HealthKitDataSource.canonicalMetadataTimeZone("Europe/Berlin"),
            "Europe/Berlin"
        )
        XCTAssertEqual(HealthKitDataSource.canonicalMetadataTimeZone("UTC"), "Etc/UTC")
        XCTAssertNil(HealthKitDataSource.canonicalMetadataTimeZone("GMT-0700"))
        XCTAssertNil(HealthKitDataSource.canonicalMetadataTimeZone("GMT+0200"))
        XCTAssertNil(HealthKitDataSource.canonicalMetadataTimeZone("PST"))

        let metadata = try XCTUnwrap(HealthKitDataSource.normalizedMetadataRecord(
            syncIdentifier: nil,
            syncVersion: nil,
            externalUUID: nil,
            timeZone: "GMT-0700",
            wasUserEntered: nil
        ))
        XCTAssertNil(metadata.timeZone)
        XCTAssertEqual(metadata.rawTimeZone, "GMT-0700")
        XCTAssertEqual(HealthKitDataSource.wireTimeZone(metadata)?.secondsFromGMT(), -7 * 60 * 60)

        let encoded = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(metadata)
        ) as? [String: Any]
        XCTAssertEqual(encoded?["raw_time_zone"] as? String, "GMT-0700")
        XCTAssertNil(encoded?["time_zone"])
    }

    func testRequestedReadTypesExcludeUnreconciledWorkoutStatisticDependencies() {
        let identifiers = Set(HealthKitDataSource.requestedReadTypes.map(\.identifier))
        XCTAssertFalse(identifiers.contains(HKQuantityTypeIdentifier.activeEnergyBurned.rawValue))
        XCTAssertFalse(identifiers.contains(HKQuantityTypeIdentifier.distanceWalkingRunning.rawValue))
        XCTAssertFalse(identifiers.contains(HKQuantityTypeIdentifier.distanceCycling.rawValue))
        XCTAssertFalse(identifiers.contains(HKQuantityTypeIdentifier.distanceSwimming.rawValue))
        XCTAssertTrue(identifiers.contains(HKObjectType.workoutType().identifier))
    }

    func testWorkoutActivitiesCanonicalizeIndependentOfFrameworkOrder() {
        let first = WorkoutActivityRecord(
            uuid: UUID(uuidString: "10101010-1010-4010-8010-101010101010")!,
            activityType: "HKWorkoutActivityTypeRunning",
            startAt: "2026-08-02T08:00:00+02:00",
            endAt: "2026-08-02T08:30:00+02:00"
        )
        let second = WorkoutActivityRecord(
            uuid: UUID(uuidString: "20202020-2020-4020-8020-202020202020")!,
            activityType: "HKWorkoutActivityTypeCycling",
            startAt: "2026-08-02T08:30:00+02:00",
            endAt: "2026-08-02T09:00:00+02:00"
        )

        XCTAssertEqual(
            HealthKitDataSource.canonicalWorkoutActivities([second, first]),
            HealthKitDataSource.canonicalWorkoutActivities([first, second])
        )
    }

    func testWireDateUsesExplicitRequestedOffsetAcrossDST() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        let formatter = ISO8601DateFormatter()
        let winter = try XCTUnwrap(formatter.date(from: "2026-01-15T12:00:00Z"))
        let summer = try XCTUnwrap(formatter.date(from: "2026-07-15T12:00:00Z"))
        XCTAssertTrue(WireDate.string(winter, timeZone: zone).contains("+01:00"))
        XCTAssertTrue(WireDate.string(summer, timeZone: zone).contains("+02:00"))
    }
}

func makeSource() -> SourceRecord {
    SourceRecord(bundleID: "com.apple.health", version: "26.0", productType: "Watch9,1", osVersion: "26.0")
}

func makeQuantityRecord(
    uuid: UUID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
    count: Int = 1,
    series: [QuantitySeriesPoint]? = nil,
    seriesRef: QuantitySeriesReference? = nil
) -> QuantityRecord {
    QuantityRecord(
        uuid: uuid,
        type: "HKQuantityTypeIdentifierHeartRate",
        value: 72,
        unit: "count/min",
        count: count,
        startAt: "2026-08-02T08:00:00.000Z",
        endAt: "2026-08-02T08:00:00.000Z",
        source: makeSource(),
        device: DeviceRecord(
            localIdentifier: nil,
            udiDeviceIdentifier: nil,
            manufacturer: "Apple Inc.",
            model: "Apple Watch",
            hardwareVersion: nil,
            firmwareVersion: nil,
            softwareVersion: nil
        ),
        metadata: MetadataRecord(
            syncIdentifier: nil,
            syncVersion: nil,
            externalUUID: nil,
            wasUserEntered: false,
            timeZone: "Europe/Berlin"
        ),
        series: series,
        seriesRef: seriesRef
    )
}

func makeWorkoutRecord(
    uuid: UUID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
    baseRevision: Int = 0,
    activities: [WorkoutActivityRecord]? = nil
) -> WorkoutRecord {
    let defaultActivities = [
        WorkoutActivityRecord(
            uuid: UUID(uuidString: "99999999-9999-4999-8999-999999999999")!,
            activityType: "HKWorkoutActivityTypeRunning",
            startAt: "2026-08-02T08:00:00+02:00",
            endAt: "2026-08-02T09:00:00+02:00"
        )
    ]

    return WorkoutRecord(
        uuid: uuid,
        baseRevision: baseRevision,
        activityType: "HKWorkoutActivityTypeRunning",
        startAt: "2026-08-02T08:00:00+02:00",
        endAt: "2026-08-02T09:00:00+02:00",
        source: makeSource(),
        device: nil,
        metadata: MetadataRecord(
            syncIdentifier: nil,
            syncVersion: nil,
            externalUUID: nil,
            wasUserEntered: nil,
            timeZone: "Europe/Berlin"
        ),
        statisticsSource: "statistics_for_quantity_type",
        activities: activities ?? defaultActivities,
        totalEnergy: QuantityTotal(value: 420, unit: "kcal"),
        totalDistance: QuantityTotal(value: 5_000, unit: "m")
    )
}
