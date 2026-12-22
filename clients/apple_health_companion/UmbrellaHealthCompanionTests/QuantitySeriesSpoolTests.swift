import XCTest
@testable import UmbrellaHealthCompanion

final class QuantitySeriesSpoolTests: XCTestCase {
    func testProductionSpoolLimitsStayInsideServerHardCeilings() {
        let limits = QuantitySeriesSpoolLimits.production
        XCTAssertLessThanOrEqual(limits.maximumSeriesBytes, 256_000_000)
        XCTAssertLessThanOrEqual(limits.maximumTotalBytes, 512_000_000)
        XCTAssertLessThanOrEqual(limits.maximumSeriesCount, 100)
        XCTAssertLessThanOrEqual(limits.maximumSeriesChunks, 20_000)
    }

    func testChunkBoundariesPreserveEveryPointExactlyOnce() throws {
        for count in [1_999, 2_000, 2_001] {
            let fixture = try makeSpool()
            defer { fixture.cleanup() }
            let sampleUUID = UUID()
            let writer = try fixture.spool.makeWriter(
                sampleUUID: sampleUUID,
                expectedPointCount: count
            )
            for index in 0..<count {
                try writer.append(point(index))
            }
            XCTAssertEqual(try writer.finish(), QuantitySeriesReference())
            XCTAssertEqual(
                try fixture.spool.chunkCount(
                    sampleUUID: sampleUUID,
                    expectedPointCount: count
                ),
                (count + 1_999) / 2_000
            )

            var recovered: [QuantitySeriesPoint] = []
            for index in 0..<((count + 1_999) / 2_000) {
                let chunk = try fixture.spool.loadChunk(
                    sampleUUID: sampleUUID,
                    expectedPointCount: count,
                    index: index
                )
                XCTAssertEqual(chunk.pointOffset, recovered.count)
                recovered.append(contentsOf: chunk.points)
            }
            XCTAssertEqual(recovered, (0..<count).map(point))
        }
    }

    func testVeryLargeSeriesIsChunkedWithoutAContractPointCap() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let count = 100_001
        let writer = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )

        for index in 0..<count {
            try writer.append(point(index))
        }
        _ = try writer.finish()

        let chunks = try fixture.spool.chunkCount(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        XCTAssertEqual(chunks, 51)
        var recoveredCount = 0
        for index in 0..<chunks {
            let chunk = try fixture.spool.loadChunk(
                sampleUUID: sampleUUID,
                expectedPointCount: count,
                index: index
            )
            XCTAssertEqual(chunk.pointOffset, recoveredCount)
            recoveredCount += chunk.points.count
        }
        XCTAssertEqual(recoveredCount, count)
    }

    func testCrashAfterDurableChunksResumesFromHealthKitReplay() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let count = 5_001

        var interrupted: (any QuantitySeriesWriting)? = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<4_000 {
            try interrupted?.append(point(index))
        }
        interrupted?.cancel()
        interrupted = nil

        XCTAssertNil(try fixture.spool.existingReference(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        ))

        let resumed = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<count {
            try resumed.append(point(index))
        }
        _ = try resumed.finish()

        XCTAssertNotNil(try fixture.spool.existingReference(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        ))
        XCTAssertEqual(try fixture.spool.chunkCount(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        ), 3)
    }

    func testCaptureProgressReportsOnlyNewlyPersistedChunksAcrossResume() throws {
        let relay = DurableWorkProgressRelay()
        let session = relay.beginSession { _ in }
        let fixture = try makeSpool(durableWorkProgressReporter: relay)
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let count = 4_001

        var interrupted: (any QuantitySeriesWriting)? = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<2_000 {
            try interrupted?.append(point(index))
        }
        XCTAssertEqual(relay.completedUnitCount(for: session), 1)
        interrupted?.cancel()
        interrupted = nil

        let resumed = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<2_000 {
            try resumed.append(point(index))
        }
        XCTAssertEqual(relay.completedUnitCount(for: session), 1)
        for index in 2_000..<4_000 {
            try resumed.append(point(index))
        }
        XCTAssertEqual(relay.completedUnitCount(for: session), 2)
        try resumed.append(point(4_000))
        XCTAssertEqual(relay.completedUnitCount(for: session), 2)

        _ = try resumed.finish()

        XCTAssertEqual(relay.completedUnitCount(for: session), 3)
        XCTAssertEqual(relay.endSession(session), 3)
    }

    func testResumeRejectsAChangedDurablePrefix() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let count = 2_001
        var interrupted: (any QuantitySeriesWriting)? = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<2_000 { try interrupted?.append(point(index)) }
        interrupted?.cancel()
        interrupted = nil

        let resumed = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        XCTAssertThrowsError(try resumed.append(point(9_999))) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .seriesConflict)
        }
        resumed.cancel()
    }

    func testCorruptCompletedChunkFailsClosedAndIsNotRemoved() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let count = 2_001
        let writer = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<count { try writer.append(point(index)) }
        _ = try writer.finish()

        let chunkURL = fixture.root
            .appendingPathComponent(sampleUUID.uuidString.lowercased())
            .appendingPathComponent("chunk-00000000.json")
        try Data("corrupt".utf8).write(to: chunkURL, options: .atomic)

        XCTAssertThrowsError(try fixture.spool.existingReference(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .corruptSpool)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: chunkURL.path))
    }

    func testCompleteStagingManifestIsPromotedAfterCommitCrashWindow() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let writer = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: 2
        )
        try writer.append(point(0))
        try writer.append(point(1))
        _ = try writer.finish()

        let final = fixture.root.appendingPathComponent(sampleUUID.uuidString.lowercased())
        let staging = fixture.root.appendingPathComponent(
            ".staging-\(sampleUUID.uuidString.lowercased())"
        )
        try FileManager.default.moveItem(at: final, to: staging)

        XCTAssertEqual(
            try fixture.spool.existingReference(
                sampleUUID: sampleUUID,
                expectedPointCount: 2
            ),
            QuantitySeriesReference()
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testAcceptedCleanupRemovesCorruptFinalAndDuplicateStagingIdempotently() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let writer = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: 2
        )
        try writer.append(point(0))
        try writer.append(point(1))
        _ = try writer.finish()

        let final = fixture.root.appendingPathComponent(sampleUUID.uuidString.lowercased())
        let staging = fixture.root.appendingPathComponent(
            ".staging-\(sampleUUID.uuidString.lowercased())"
        )
        try FileManager.default.copyItem(at: final, to: staging)
        try Data("corrupt accepted evidence".utf8).write(
            to: final.appendingPathComponent("chunk-00000000.json"),
            options: .atomic
        )

        try fixture.spool.removeAcceptedEvidence(sampleUUID: sampleUUID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        XCTAssertNoThrow(try fixture.spool.removeAcceptedEvidence(sampleUUID: sampleUUID))
    }

    func testUploadCursorPersistsAcrossRestartAndCanBeResetForPrefixReplay() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let count = 4_001
        let writer = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<count { try writer.append(point(index)) }
        _ = try writer.finish()

        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        ), 0)
        try fixture.spool.markChunkUploaded(
            sampleUUID: sampleUUID,
            expectedPointCount: count,
            index: 0
        )
        try fixture.spool.markChunkUploaded(
            sampleUUID: sampleUUID,
            expectedPointCount: count,
            index: 1
        )

        let restarted = try FileQuantitySeriesSpool(rootURL: fixture.root)
        XCTAssertEqual(try restarted.nextUploadChunkIndex(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        ), 2)
        XCTAssertNoThrow(try restarted.markChunkUploaded(
            sampleUUID: sampleUUID,
            expectedPointCount: count,
            index: 1
        ))
        XCTAssertNoThrow(try restarted.markChunkUploaded(
            sampleUUID: sampleUUID,
            expectedPointCount: count,
            index: 0
        ))
        XCTAssertThrowsError(try restarted.markChunkUploaded(
            sampleUUID: sampleUUID,
            expectedPointCount: count,
            index: 3
        )) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .invalidChunkIndex)
        }
        try restarted.resetUploadProgress(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        XCTAssertEqual(try restarted.nextUploadChunkIndex(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        ), 0)
    }

    func testDestinationResetCleanupRemovesCompletedAndStagingEvidence() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let completedUUID = UUID()
        let completed = try fixture.spool.makeWriter(
            sampleUUID: completedUUID,
            expectedPointCount: 2
        )
        try completed.append(point(0))
        try completed.append(point(1))
        _ = try completed.finish()

        let stagingUUID = UUID()
        var staging: (any QuantitySeriesWriting)? = try fixture.spool.makeWriter(
            sampleUUID: stagingUUID,
            expectedPointCount: 2_001
        )
        for index in 0..<2_000 { try staging?.append(point(index)) }
        staging?.cancel()
        staging = nil

        try fixture.spool.removeAllEvidence()

        XCTAssertNil(try fixture.spool.existingReference(
            sampleUUID: completedUUID,
            expectedPointCount: 2
        ))
        XCTAssertNil(try fixture.spool.existingReference(
            sampleUUID: stagingUUID,
            expectedPointCount: 2_001
        ))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(
            at: fixture.root,
            includingPropertiesForKeys: nil
        ).isEmpty)
    }

    func testDestinationResetCleanupFailsClosedWhileWriterIsActive() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let writer = try fixture.spool.makeWriter(
            sampleUUID: UUID(),
            expectedPointCount: 2
        )

        XCTAssertThrowsError(try fixture.spool.removeAllEvidence()) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .writerAlreadyActive)
        }
        writer.cancel()
    }

    func testSeriesChunkAndByteLimitsFailBeforeCreatingAnUnsyncableOutboxRecord() throws {
        let chunkLimited = try makeSpool(limits: QuantitySeriesSpoolLimits(
            maximumSeriesBytes: 10_000,
            maximumTotalBytes: 20_000,
            maximumSeriesCount: 10,
            maximumSeriesChunks: 1
        ))
        defer { chunkLimited.cleanup() }
        XCTAssertThrowsError(try chunkLimited.spool.makeWriter(
            sampleUUID: UUID(),
            expectedPointCount: 2_001
        )) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .seriesCapacityReached)
        }

        let byteLimited = try makeSpool(limits: QuantitySeriesSpoolLimits(
            maximumSeriesBytes: 1,
            maximumTotalBytes: 10_000,
            maximumSeriesCount: 10,
            maximumSeriesChunks: 10
        ))
        defer { byteLimited.cleanup() }
        let writer = try byteLimited.spool.makeWriter(
            sampleUUID: UUID(),
            expectedPointCount: 2
        )
        try writer.append(point(0))
        try writer.append(point(1))
        XCTAssertThrowsError(try writer.finish()) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .seriesCapacityReached)
        }
        writer.cancel()
    }

    func testGlobalSeriesLimitBackpressuresUntilAcceptedEvidenceIsReleased() throws {
        let fixture = try makeSpool(limits: QuantitySeriesSpoolLimits(
            maximumSeriesBytes: 10_000,
            maximumTotalBytes: 20_000,
            maximumSeriesCount: 1,
            maximumSeriesChunks: 10
        ))
        defer { fixture.cleanup() }
        let firstUUID = UUID()
        let first = try fixture.spool.makeWriter(
            sampleUUID: firstUUID,
            expectedPointCount: 2
        )
        try first.append(point(0))
        try first.append(point(1))
        _ = try first.finish()

        let secondUUID = UUID()
        XCTAssertThrowsError(try fixture.spool.makeWriter(
            sampleUUID: secondUUID,
            expectedPointCount: 2
        )) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .spoolCapacityReached)
        }

        try fixture.spool.removeAcceptedEvidence(sampleUUID: firstUUID)
        let second = try fixture.spool.makeWriter(
            sampleUUID: secondUUID,
            expectedPointCount: 2
        )
        try second.append(point(0))
        try second.append(point(1))
        XCTAssertEqual(try second.finish(), QuantitySeriesReference())
    }

    func testGlobalByteLimitCountsEveryFileInDedicatedSpoolRoot() throws {
        let fixture = try makeSpool(limits: QuantitySeriesSpoolLimits(
            maximumSeriesBytes: 1_000,
            maximumTotalBytes: 1_000,
            maximumSeriesCount: 10,
            maximumSeriesChunks: 10
        ))
        defer { fixture.cleanup() }
        try Data(repeating: 1, count: 950).write(
            to: fixture.root.appendingPathComponent("unexpected-retained-bytes"),
            options: .atomic
        )

        XCTAssertThrowsError(try fixture.spool.makeWriter(
            sampleUUID: UUID(),
            expectedPointCount: 2
        )) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .spoolCapacityReached)
        }
    }

    func testIncompleteAndOverflowSeriesNeverBecomeComplete() throws {
        let fixture = try makeSpool()
        defer { fixture.cleanup() }
        let sampleUUID = UUID()
        let writer = try fixture.spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: 2
        )
        try writer.append(point(0))
        XCTAssertThrowsError(try writer.finish()) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .incompleteSeries)
        }
        try writer.append(point(1))
        XCTAssertThrowsError(try writer.append(point(2))) { error in
            XCTAssertEqual(error as? QuantitySeriesSpoolError, .pointCountExceeded)
        }
        _ = try writer.finish()
    }

    private func makeSpool(
        limits: QuantitySeriesSpoolLimits = .production,
        durableWorkProgressReporter: any DurableWorkProgressReporting =
            NoopDurableWorkProgressReporter.shared
    ) throws -> SpoolFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("quantity-series-spool-\(UUID().uuidString)", isDirectory: true)
        return SpoolFixture(
            root: root,
            spool: try FileQuantitySeriesSpool(
                rootURL: root,
                limits: limits,
                durableWorkProgressReporter: durableWorkProgressReporter
            )
        )
    }

    private func point(_ index: Int) -> QuantitySeriesPoint {
        QuantitySeriesPoint(
            value: Double(index) + 0.5,
            startAt: String(format: "2026-08-02T08:%02d:%02d.000Z", (index / 60) % 60, index % 60),
            endAt: String(format: "2026-08-02T08:%02d:%02d.500Z", (index / 60) % 60, index % 60)
        )
    }
}

private struct SpoolFixture {
    let root: URL
    let spool: FileQuantitySeriesSpool

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}
