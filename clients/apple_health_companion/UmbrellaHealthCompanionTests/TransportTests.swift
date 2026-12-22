import XCTest
@testable import UmbrellaHealthCompanion

final class TransportTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.setHandler(nil)
        super.tearDown()
    }

    func testDurableProgressRelayIsSessionSafeAndDoesNotEmitSyntheticCallbacks() async {
        let relay = DurableWorkProgressRelay()
        let firstUpdates = LockedProgressUpdates()
        let firstSession = relay.beginSession { update in
            firstUpdates.append(update)
        }

        XCTAssertTrue(firstUpdates.values.isEmpty)
        relay.reportDurableWorkCompleted()
        relay.reportDurableWorkCompleted()
        XCTAssertEqual(firstUpdates.values.map(\.completedUnitCount), [1, 2])
        XCTAssertTrue(firstUpdates.values.allSatisfy { $0.session == firstSession })
        let firstCompletedUnitCount = relay.completedUnitCount(for: firstSession)
        XCTAssertEqual(firstCompletedUnitCount, 2)

        let endedFirstSessionCount = relay.endSession(firstSession)
        XCTAssertEqual(endedFirstSessionCount, 2)
        relay.reportDurableWorkCompleted()
        XCTAssertEqual(firstUpdates.values.map(\.completedUnitCount), [1, 2])
        let endedFirstCompletedUnitCount = relay.completedUnitCount(for: firstSession)
        XCTAssertNil(endedFirstCompletedUnitCount)

        let secondUpdates = LockedProgressUpdates()
        let secondSession = relay.beginSession { update in
            secondUpdates.append(update)
        }
        let staleEndCount = relay.endSession(firstSession)
        XCTAssertNil(staleEndCount)
        relay.reportDurableWorkCompleted()

        XCTAssertEqual(secondUpdates.values.map(\.completedUnitCount), [1])
        XCTAssertEqual(secondUpdates.values.first?.session, secondSession)
        let secondCompletedUnitCount = relay.completedUnitCount(for: secondSession)
        XCTAssertEqual(secondCompletedUnitCount, 1)
        XCTAssertEqual(firstUpdates.values.map(\.completedUnitCount), [1, 2])

        let endedSecondSessionCount = relay.endSession(secondSession)
        XCTAssertEqual(endedSecondSessionCount, 1)
        relay.reportDurableWorkCompleted()
        XCTAssertEqual(secondUpdates.values.map(\.completedUnitCount), [1])
    }

    func testDurableProgressRelaySerializesConcurrentReportsIntoOneExactCounter() async {
        let relay = DurableWorkProgressRelay()
        let updates = LockedProgressUpdates()
        let session = relay.beginSession { update in
            updates.append(update)
        }

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<250 {
                group.addTask {
                    relay.reportDurableWorkCompleted()
                }
            }
        }

        XCTAssertEqual(updates.values.map(\.completedUnitCount), Array(1...250).map(Int64.init))
        XCTAssertTrue(updates.values.allSatisfy { $0.session == session })
        let completedUnitCount = relay.completedUnitCount(for: session)
        XCTAssertEqual(completedUnitCount, 250)
    }

    func testAcceptedReceiptUsesExactHeadersAndCurrentVersionBody() async throws {
        let receipt = receiptJSON(queueState: "queued")
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://example.invalid/base/health/apple/batches")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(String(repeating: "t", count: 32))")
            XCTAssertEqual(
                request.value(forHTTPHeaderField: "X-Apple-Health-Installation-ID"),
                "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
            )
            let body = try requestBodyData(request)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["schema_version"] as? Int, 3)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, receipt)
        }

        let result = await makeTransport().submit(
            batch: AppleHealthBatch(batchID: "transport-test", records: [.quantity(makeQuantityRecord())]),
            installationID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            credential: try makeCredential(path: "/base")
        )
        guard case .accepted(let receipt) = result else { return XCTFail("expected accepted") }
        XCTAssertEqual(receipt.queueState, "queued")
    }

    func testPersistedVersionOneBatchRemainsTransportableAfterVersionTwoUpgrade() async throws {
        let encoded = try JSONEncoder().encode(
            AppleHealthBatch(batchID: "persisted-v1", records: [.quantity(makeQuantityRecord())])
        )
        var persistedJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        persistedJSON["schema_version"] = 1
        let persisted = try JSONSerialization.data(withJSONObject: persistedJSON)
        let batch = try JSONDecoder().decode(AppleHealthBatch.self, from: persisted)
        XCTAssertEqual(batch.schemaVersion, 1)

        MockURLProtocol.setHandler { request in
            let body = try requestBodyData(request)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["schema_version"] as? Int, 1)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }

        let result = await makeTransport().submit(
            batch: batch,
            installationID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            credential: try makeCredential()
        )
        guard case .accepted = result else {
            return XCTFail("persisted schema-v1 outbox batch must remain transportable")
        }
    }

    func testDeferredReceiptIsDurableButRetryable() async throws {
        MockURLProtocol.setHandler { request in
            (HTTPURLResponse(
                url: request.url!, statusCode: 503, httpVersion: nil,
                headerFields: ["Retry-After": "120"]
            )!, self.receiptJSON(queueState: "deferred"))
        }
        let now = Date(timeIntervalSince1970: 1_000)
        let result = await makeTransport(now: { now }).submit(
            batch: AppleHealthBatch(batchID: "deferred", records: [.quantity(makeQuantityRecord())]),
            installationID: UUID(),
            credential: try makeCredential()
        )
        guard case .deferred(let receipt, let retryAfter) = result else {
            return XCTFail("expected deferred")
        }
        XCTAssertEqual(receipt.queueState, "deferred")
        XCTAssertEqual(retryAfter, now.addingTimeInterval(120))
    }

    func testStaleAndTombstonedHintsStayOrdinalOnly() async throws {
        let stale = #"{"error":"stale_base_revision","revision_hints":[{"ordinal":0,"expected_base_revision":3,"disposition":"reread_and_retry"}]}"#
        MockURLProtocol.setHandler { request in
            (HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!, Data(stale.utf8))
        }
        let batch = AppleHealthBatch(batchID: "stale", records: [.workout(makeWorkoutRecord())])
        let result = await makeTransport().submit(
            batch: batch, installationID: UUID(), credential: try makeCredential()
        )
        XCTAssertEqual(result, .stale([
            RevisionHint(ordinal: 0, expectedBaseRevision: 3, disposition: "reread_and_retry")
        ]))
    }

    func testMalformedOrOversizedResponsesFailClosed() async throws {
        MockURLProtocol.setHandler { request in
            (HTTPURLResponse(url: request.url!, statusCode: 202, httpVersion: nil, headerFields: nil)!, Data(repeating: 1, count: AppleHealthContract.maximumReceiptBytes + 1))
        }
        let result = await makeTransport().submit(
            batch: AppleHealthBatch(batchID: "oversized", records: [.quantity(makeQuantityRecord())]),
            installationID: UUID(),
            credential: try makeCredential()
        )
        XCTAssertEqual(result, .retryable(code: "oversized_server_response", retryAfter: nil))
    }

    func testGlobalRequestPacerSpacesReentrantWaitersAfterSimultaneousOversleep() async throws {
        let clock = LockedMonotonicClock(1_000)
        let sleeper = AsyncGateSleeper()
        let pacer = AppleHealthRequestPacer(
            requestsPerMinute: 100,
            monotonicNow: {
                clock.read(callID: PacerCallContext.id)
            },
            sleep: { interval in
                await sleeper.sleep(for: interval)
            }
        )

        try await PacerCallContext.$id.withValue(0) {
            try await pacer.waitForPermit()
        }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in 1..<4 {
                group.addTask {
                    try await PacerCallContext.$id.withValue(id) {
                        try await pacer.waitForPermit()
                    }
                }
            }

            await sleeper.waitUntilPendingCount(3)
            var pendingIntervals = await sleeper.pendingIntervals
            XCTAssertEqual(pendingIntervals.count, 3)
            assertIntervals(pendingIntervals, equalTo: 0.6)

            clock.advance(by: 10)
            await sleeper.releaseAll()

            await sleeper.waitUntilPendingCount(2)
            pendingIntervals = await sleeper.pendingIntervals
            XCTAssertEqual(pendingIntervals.count, 2)
            assertIntervals(pendingIntervals, equalTo: 0.6)

            clock.advance(by: 0.600_001)
            await sleeper.releaseAll()

            await sleeper.waitUntilPendingCount(1)
            pendingIntervals = await sleeper.pendingIntervals
            XCTAssertEqual(pendingIntervals.count, 1)
            assertIntervals(pendingIntervals, equalTo: 0.6)

            clock.advance(by: 0.600_001)
            await sleeper.releaseAll()
            try await group.waitForAll()
        }

        let permitTimes = try (0..<4).map { id in
            try XCTUnwrap(clock.lastRead(callID: id))
        }
        assertPermitSpacing(permitTimes, minimumInterval: 0.6)
        let sortedPermitTimes = permitTimes.sorted()
        XCTAssertEqual(sortedPermitTimes[0], 1_000)
        XCTAssertEqual(sortedPermitTimes[1], 1_010)
    }

    func testTwoHTTPTransportsShareOneRequestPacer() async throws {
        let clock = LockedMonotonicClock(2_000)
        let sleeper = AsyncGateSleeper()
        let pacer = AppleHealthRequestPacer(
            requestsPerMinute: 100,
            monotonicNow: {
                clock.read(callID: PacerCallContext.id)
            },
            sleep: { interval in
                await sleeper.sleep(for: interval)
            }
        )
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            _ = requests.append(request)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }
        let firstTransport = makeTransport(requestPacer: pacer)
        let secondTransport = makeTransport(requestPacer: pacer)
        let credential = try makeCredential()

        async let firstResult = PacerCallContext.$id.withValue(0) {
            await firstTransport.submit(
                batch: AppleHealthBatch(
                    batchID: "shared-pacer-first",
                    records: [.quantity(makeQuantityRecord())]
                ),
                installationID: UUID(),
                credential: credential
            )
        }
        async let secondResult = PacerCallContext.$id.withValue(1) {
            await secondTransport.submit(
                batch: AppleHealthBatch(
                    batchID: "shared-pacer-second",
                    records: [.quantity(makeQuantityRecord())]
                ),
                installationID: UUID(),
                credential: credential
            )
        }

        await sleeper.waitUntilPendingCount(1)
        let pendingIntervals = await sleeper.pendingIntervals
        XCTAssertEqual(pendingIntervals.count, 1)
        assertIntervals(pendingIntervals, equalTo: 0.6)
        clock.advance(by: 0.600_001)
        await sleeper.releaseAll()

        let results = await (firstResult, secondResult)
        for result in [results.0, results.1] {
            guard case .accepted = result else {
                return XCTFail("expected both transports to submit after shared pacing")
            }
        }
        let permitTimes = try (0..<2).map { id in
            try XCTUnwrap(clock.lastRead(callID: id))
        }
        assertPermitSpacing(permitTimes, minimumInterval: 0.6)
        XCTAssertEqual(requests.count, 2)
    }

    func testTaskCancelledWhilePacerSleepsPreventsRequest() async throws {
        let clock = LockedMonotonicClock(3_000)
        let sleeper = AsyncGateSleeper()
        let pacer = AppleHealthRequestPacer(
            requestsPerMinute: 100,
            monotonicNow: { clock.value },
            sleep: { interval in
                await sleeper.sleep(for: interval)
            }
        )
        try await pacer.waitForPermit()
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            _ = requests.append(request)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }
        let transport = makeTransport(requestPacer: pacer)
        let credential = try makeCredential()
        let submission = Task {
            await transport.submit(
                batch: AppleHealthBatch(
                    batchID: "task-cancelled-during-pacing",
                    records: [.quantity(makeQuantityRecord())]
                ),
                installationID: UUID(),
                credential: credential
            )
        }

        await sleeper.waitUntilPendingCount(1)
        submission.cancel()
        await sleeper.releaseAll()

        let result = await submission.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(requests.count, 0)
    }

    func testVersionThreeSeriesUploadsStaticBoundedChunksBeforeParent() async throws {
        let fixture = try makeSeriesSpool(count: 2_001)
        defer { fixture.cleanup() }
        let requests = LockedRequests()
        let requestPacer = CountingRequestPacer()
        MockURLProtocol.setHandler { request in
            let ordinal = requests.append(request)
            XCTAssertEqual(requestPacer.count, ordinal + 1)
            if request.httpMethod == "PUT" {
                XCTAssertEqual(
                    request.url?.absoluteString,
                    "https://example.invalid/base/health/apple/series/chunks"
                )
                XCTAssertFalse(request.url?.absoluteString.contains(
                    fixture.sampleUUID.uuidString.lowercased()
                ) == true)
                let body = try requestBodyData(request)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let chunkIndex = try XCTUnwrap(json["chunk_index"] as? Int)
                XCTAssertEqual(chunkIndex, ordinal)
                XCTAssertEqual(json["schema_version"] as? Int, 3)
                XCTAssertEqual(json["point_offset"] as? Int, chunkIndex * 2_000)
                let points = try XCTUnwrap(json["points"] as? [[String: Any]])
                XCTAssertEqual(points.count, chunkIndex == 0 ? 2_000 : 1)
                let parent = try XCTUnwrap(json["parent"] as? [String: Any])
                XCTAssertEqual(
                    (parent["series_ref"] as? [String: Any])?["protocol"] as? String,
                    "chunked-v1"
                )
                let response = Data("""
                {"accepted":true,"operation":"accepted","chunk_index":\(chunkIndex),\
                "point_offset":\(chunkIndex * 2_000),"point_count":\(points.count)}
                """.utf8)
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 201, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, response)
            }

            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(ordinal, 2)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }

        let batch = AppleHealthBatch(
            batchID: "series-v3",
            records: [.quantity(fixture.parent)]
        )
        let result = await makeTransport(
            seriesSpool: fixture.spool,
            requestPacer: requestPacer
        ).submit(
            batch: batch,
            installationID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            credential: try makeCredential(path: "/base")
        )
        guard case .accepted = result else { return XCTFail("expected accepted") }
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(requestPacer.count, 3)
        XCTAssertNotNil(try fixture.spool.existingReference(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2_001
        ))

        let reference = SeriesCleanupReference(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2_001
        )
        let cleanupFailures = await makeTransport(seriesSpool: fixture.spool)
            .releaseAcceptedSeriesEvidence([reference])
        XCTAssertTrue(cleanupFailures.isEmpty)
        XCTAssertNil(try fixture.spool.existingReference(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2_001
        ))
    }

    func testDurableProgressReportsEveryChunkOnceOnlyAfterCursorPersistence() async throws {
        let fixture = try makeSeriesSpool(count: 4_001)
        defer { fixture.cleanup() }
        let relay = DurableWorkProgressRelay()
        let updates = LockedProgressUpdates()
        let persistedCursors = LockedIntegers()
        let session = relay.beginSession { update in
            updates.append(update)
            if let cursor = try? fixture.spool.nextUploadChunkIndex(
                sampleUUID: fixture.sampleUUID,
                expectedPointCount: 4_001
            ) {
                persistedCursors.append(cursor)
            }
        }
        MockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                let json = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
                )
                let index = try XCTUnwrap(json["chunk_index"] as? Int)
                let points = try XCTUnwrap(json["points"] as? [[String: Any]])
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 201, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data("""
                {"accepted":true,"operation":"accepted","chunk_index":\(index),\
                "point_offset":\(index * 2_000),"point_count":\(points.count)}
                """.utf8))
            }
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }

        let result = await makeTransport(
            seriesSpool: fixture.spool,
            durableWorkProgressReporter: relay
        ).submit(
            batch: AppleHealthBatch(
                batchID: "durable-chunk-progress",
                records: [.quantity(fixture.parent)]
            ),
            installationID: UUID(),
            credential: try makeCredential()
        )

        guard case .accepted = result else { return XCTFail("expected accepted") }
        XCTAssertEqual(updates.values.map(\.completedUnitCount), [1, 2, 3])
        XCTAssertTrue(updates.values.allSatisfy { $0.session == session })
        XCTAssertEqual(persistedCursors.values, [1, 2, 3])
        let completedUnitCount = relay.completedUnitCount(for: session)
        XCTAssertEqual(completedUnitCount, 3)
    }

    func testLostChunkResponseAndDuplicateReplayReportOneDurableUnit() async throws {
        let fixture = try makeSeriesSpool(count: 2)
        defer { fixture.cleanup() }
        let relay = DurableWorkProgressRelay()
        let updates = LockedProgressUpdates()
        let session = relay.beginSession { update in
            updates.append(update)
        }
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            let ordinal = requests.append(request)
            switch ordinal {
            case 0:
                XCTAssertEqual(request.httpMethod, "PUT")
                throw URLError(.networkConnectionLost)
            case 1:
                XCTAssertEqual(request.httpMethod, "PUT")
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data(#"{"accepted":true,"operation":"duplicate","chunk_index":0,"point_offset":0,"point_count":2}"#.utf8))
            case 2:
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 202, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, self.receiptJSON(queueState: "queued"))
            case 3:
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data(#"{"accepted":true,"receipt_id":1,"status":"accepted","operation":"duplicate","queue_state":"already_queued","object_count":1,"projected_count":0,"unmapped_count":0,"object_revisions":[{"ordinal":0,"revision":1,"disposition":"head"}]}"#.utf8))
            default:
                XCTFail("durable cursor must prevent another chunk upload")
                throw URLError(.badServerResponse)
            }
        }
        let transport = makeTransport(
            seriesSpool: fixture.spool,
            durableWorkProgressReporter: relay
        )
        let batch = AppleHealthBatch(
            batchID: "lost-then-duplicate-progress",
            records: [.quantity(fixture.parent)]
        )
        let credential = try makeCredential()

        let lost = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: credential
        )
        XCTAssertEqual(lost, .retryable(code: "transport_unavailable", retryAfter: nil))
        XCTAssertTrue(updates.values.isEmpty)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ), 0)

        let duplicate = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: credential
        )
        guard case .accepted = duplicate else { return XCTFail("expected duplicate replay acceptance") }
        XCTAssertEqual(updates.values.map(\.completedUnitCount), [1])
        XCTAssertEqual(updates.values.first?.session, session)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ), 1)

        let parentReplay = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: credential
        )
        guard case .accepted = parentReplay else { return XCTFail("expected parent replay acceptance") }
        XCTAssertEqual(updates.values.map(\.completedUnitCount), [1])
        XCTAssertEqual(requests.count, 4)
    }

    func testSpoolMarkFailureDoesNotReportUntilDuplicateReplayPersistsCursor() async throws {
        let fixture = try makeSeriesSpool(count: 2)
        defer { fixture.cleanup() }
        let failingSpool = FailingMarkSeriesSpool(base: fixture.spool, failureCount: 1)
        let relay = DurableWorkProgressRelay()
        let updates = LockedProgressUpdates()
        let session = relay.beginSession { update in
            updates.append(update)
        }
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            let ordinal = requests.append(request)
            if request.httpMethod == "PUT" {
                let operation = ordinal == 0 ? "accepted" : "duplicate"
                let status = ordinal == 0 ? 201 : 200
                return (HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data("""
                {"accepted":true,"operation":"\(operation)","chunk_index":0,\
                "point_offset":0,"point_count":2}
                """.utf8))
            }
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }
        let transport = makeTransport(
            seriesSpool: failingSpool,
            durableWorkProgressReporter: relay
        )
        let batch = AppleHealthBatch(
            batchID: "mark-failure-progress",
            records: [.quantity(fixture.parent)]
        )
        let credential = try makeCredential()

        let failedMark = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: credential
        )
        XCTAssertEqual(
            failedMark,
            .retryable(code: "series_spool_progress_unavailable", retryAfter: nil)
        )
        XCTAssertTrue(updates.values.isEmpty)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ), 0)

        let replay = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: credential
        )
        guard case .accepted = replay else { return XCTFail("expected persisted duplicate replay") }
        XCTAssertEqual(updates.values.map(\.completedUnitCount), [1])
        XCTAssertEqual(updates.values.first?.session, session)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ), 1)
        XCTAssertEqual(requests.count, 3)
    }

    func testCancellationAfterChunkReceiptDoesNotPersistOrReportProgress() async throws {
        let fixture = try makeSeriesSpool(count: 2)
        defer { fixture.cleanup() }
        let relay = DurableWorkProgressRelay()
        let updates = LockedProgressUpdates()
        _ = relay.beginSession { update in
            updates.append(update)
        }
        let continuation = SubmissionContinuation()
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            _ = requests.append(request)
            XCTAssertEqual(request.httpMethod, "PUT")
            continuation.cancel()
            return (HTTPURLResponse(
                url: request.url!, statusCode: 201, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, Data(#"{"accepted":true,"operation":"accepted","chunk_index":0,"point_offset":0,"point_count":2}"#.utf8))
        }

        let result = await makeTransport(
            seriesSpool: fixture.spool,
            durableWorkProgressReporter: relay
        ).submit(
            batch: AppleHealthBatch(
                batchID: "cancel-before-chunk-checkpoint",
                records: [.quantity(fixture.parent)]
            ),
            installationID: UUID(),
            credential: try makeCredential(),
            continuation: continuation
        )

        XCTAssertEqual(result, .cancelled)
        XCTAssertTrue(updates.values.isEmpty)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ), 0)
    }

    func testContinuationCancelledWhilePacerWaitsPreventsRequest() async throws {
        let clock = LockedMonotonicClock(4_000)
        let sleeper = AsyncGateSleeper()
        let requestPacer = AppleHealthRequestPacer(
            requestsPerMinute: 100,
            monotonicNow: { clock.value },
            sleep: { interval in
                await sleeper.sleep(for: interval)
            }
        )
        try await requestPacer.waitForPermit()
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            _ = requests.append(request)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }
        let continuation = SubmissionContinuation()
        let transport = makeTransport(requestPacer: requestPacer)
        let credential = try makeCredential()
        let submission = Task {
            await transport.submit(
                batch: AppleHealthBatch(
                    batchID: "cancelled-during-pacing",
                    records: [.quantity(makeQuantityRecord())]
                ),
                installationID: UUID(),
                credential: credential,
                continuation: continuation
            )
        }

        await sleeper.waitUntilPendingCount(1)
        continuation.cancel()
        clock.advance(by: 0.600_001)
        await sleeper.releaseAll()

        let result = await submission.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(requests.count, 0)
    }

    private func assertIntervals(
        _ intervals: [TimeInterval],
        equalTo expected: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for interval in intervals {
            XCTAssertEqual(interval, expected, accuracy: 0.000_001, file: file, line: line)
        }
    }

    private func assertPermitSpacing(
        _ times: [TimeInterval],
        minimumInterval: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let sorted = times.sorted()
        for (earlier, later) in zip(sorted, sorted.dropFirst()) {
            XCTAssertGreaterThanOrEqual(
                later - earlier,
                minimumInterval,
                file: file,
                line: line
            )
        }
    }

    func testLostSeriesResponsesReplayDuplicateChunkAndParentBeforeSingleFinalization() async throws {
        let fixture = try makeSeriesSpool(count: 2)
        defer { fixture.cleanup() }
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            let ordinal = requests.append(request)
            switch ordinal {
            case 0:
                XCTAssertEqual(request.httpMethod, "PUT")
                throw URLError(.networkConnectionLost)

            case 1:
                XCTAssertEqual(request.httpMethod, "PUT")
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data(#"{"accepted":true,"operation":"duplicate","chunk_index":0,"point_offset":0,"point_count":2}"#.utf8))

            case 2:
                XCTAssertEqual(request.httpMethod, "POST")
                throw URLError(.networkConnectionLost)

            case 3:
                XCTAssertEqual(request.httpMethod, "POST")
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data(#"{"accepted":true,"receipt_id":77,"status":"accepted","operation":"duplicate","queue_state":"queued","object_count":1,"projected_count":0,"unmapped_count":0,"object_revisions":[{"ordinal":0,"revision":1,"disposition":"head"}]}"#.utf8))

            default:
                XCTFail("accepted duplicate must finalize the outbox without another request")
                throw URLError(.badServerResponse)
            }
        }

        let clock = LockedDate(Date(timeIntervalSince1970: 1_000))
        let credential = try makeCredential()
        var initial = CompanionState.empty(
            installationID: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        )
        initial.destinationID = credential.destinationID
        var lane = initial.lanes[.heartRate] ?? .empty
        lane.capturedAnchor = Data([1])
        lane.outbox = [PendingPage(
            pageID: UUID(),
            partIndex: 0,
            partCount: 1,
            batch: AppleHealthBatch(
                batchID: "lost-series-responses",
                records: [.quantity(fixture.parent)]
            ),
            candidateAnchor: Data([1]),
            attemptCount: 0,
            stagedAt: clock.value,
            retryNotBefore: nil,
            lastErrorCode: nil
        )]
        initial.lanes[.heartRate] = lane
        let store = TransportMemoryStateStore(initial)
        let engine = HealthSyncEngine(
            stateStore: store,
            credentialStore: TransportMemoryCredentialStore(credential),
            healthData: TransportNoopHealthData(),
            transport: makeTransport(seriesSpool: fixture.spool, now: { clock.value }),
            now: { clock.value }
        )

        await engine.flush(.heartRate)
        var state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.attemptCount, 1)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ), 0)

        clock.advance(by: 10_000)
        await engine.flush(.heartRate)
        state = await store.snapshot()
        XCTAssertEqual(state.lanes[.heartRate]?.outbox.first?.attemptCount, 2)
        XCTAssertEqual(requests.count, 3)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ), 1)

        clock.advance(by: 10_000)
        await engine.flush(.heartRate)
        let finalized = await store.snapshot()
        XCTAssertEqual(requests.count, 4)
        XCTAssertTrue(finalized.lanes[.heartRate]?.outbox.isEmpty == true)
        XCTAssertEqual(finalized.lanes[.heartRate]?.acknowledgedAnchor, Data([1]))
        XCTAssertTrue(finalized.pendingSeriesCleanup.isEmpty)
        XCTAssertNil(try fixture.spool.existingReference(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 2
        ))

        await engine.flush(.heartRate)
        XCTAssertEqual(requests.count, 4)
        let afterExtraFlush = await store.snapshot()
        XCTAssertEqual(afterExtraFlush, finalized)
    }

    func testLargeSeriesResumesAtFirstUnacknowledgedChunkAfterRateLimit() async throws {
        let fixture = try makeSeriesSpool(count: 240_001)
        defer { fixture.cleanup() }
        let firstAttemptIndices = LockedIntegers()
        MockURLProtocol.setHandler { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            let json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
            )
            let index = try XCTUnwrap(json["chunk_index"] as? Int)
            firstAttemptIndices.append(index)
            if index == 120 {
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 429, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json", "Retry-After": "1"]
                )!, Data(#"{"error":"series_source_capacity"}"#.utf8))
            }
            let points = try XCTUnwrap(json["points"] as? [[String: Any]])
            return (HTTPURLResponse(
                url: request.url!, statusCode: 201, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, Data("""
            {"accepted":true,"operation":"accepted","chunk_index":\(index),\
            "point_offset":\(index * 2_000),"point_count":\(points.count)}
            """.utf8))
        }
        let requestPacer = CountingRequestPacer()
        let transport = makeTransport(
            seriesSpool: fixture.spool,
            requestPacer: requestPacer
        )
        let batch = AppleHealthBatch(
            batchID: "large-series-resume",
            records: [.quantity(fixture.parent)]
        )

        let first = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: try makeCredential()
        )
        guard case .retryable(code: "series_source_capacity", retryAfter: _) = first else {
            return XCTFail("expected transient source-capacity retry")
        }
        XCTAssertEqual(firstAttemptIndices.values, Array(0...120))
        XCTAssertEqual(requestPacer.count, 121)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 240_001
        ), 120)

        let secondAttemptIndices = LockedIntegers()
        let secondRequests = LockedRequests()
        MockURLProtocol.setHandler { request in
            _ = secondRequests.append(request)
            if request.httpMethod == "PUT" {
                let json = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
                )
                let index = try XCTUnwrap(json["chunk_index"] as? Int)
                secondAttemptIndices.append(index)
                let points = try XCTUnwrap(json["points"] as? [[String: Any]])
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data("""
                {"accepted":true,"operation":"accepted","chunk_index":\(index),\
                "point_offset":\(index * 2_000),"point_count":\(points.count)}
                """.utf8))
            }
            return (HTTPURLResponse(
                url: request.url!, statusCode: 202, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, self.receiptJSON(queueState: "queued"))
        }

        let second = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: try makeCredential()
        )
        guard case .accepted = second else { return XCTFail("expected resumed acceptance") }
        XCTAssertEqual(secondAttemptIndices.values, [120])
        XCTAssertEqual(secondRequests.count, 2)
        XCTAssertEqual(requestPacer.count, 123)
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 240_001
        ), 121)
    }

    func testPrefixGapAndIncompleteParentResetDurableUploadCursor() async throws {
        let fixture = try makeSeriesSpool(count: 4_001)
        defer { fixture.cleanup() }
        for index in 0..<2 {
            try fixture.spool.markChunkUploaded(
                sampleUUID: fixture.sampleUUID,
                expectedPointCount: 4_001,
                index: index
            )
        }
        MockURLProtocol.setHandler { request in
            let json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
            )
            XCTAssertEqual(json["chunk_index"] as? Int, 2)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 409, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, Data(#"{"error":"series_prefix_missing"}"#.utf8))
        }
        let transport = makeTransport(seriesSpool: fixture.spool)
        let batch = AppleHealthBatch(
            batchID: "series-prefix-reset",
            records: [.quantity(fixture.parent)]
        )

        let prefixGap = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: try makeCredential()
        )
        XCTAssertEqual(
            prefixGap,
            .retryable(code: "series_prefix_missing", retryAfter: nil)
        )
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 4_001
        ), 0)

        MockURLProtocol.setHandler { request in
            if request.httpMethod == "PUT" {
                let json = try XCTUnwrap(
                    JSONSerialization.jsonObject(with: requestBodyData(request)) as? [String: Any]
                )
                let index = try XCTUnwrap(json["chunk_index"] as? Int)
                let points = try XCTUnwrap(json["points"] as? [[String: Any]])
                return (HTTPURLResponse(
                    url: request.url!, statusCode: 201, httpVersion: nil,
                    headerFields: ["Content-Type": "application/json"]
                )!, Data("""
                {"accepted":true,"operation":"accepted","chunk_index":\(index),\
                "point_offset":\(index * 2_000),"point_count":\(points.count)}
                """.utf8))
            }
            return (HTTPURLResponse(
                url: request.url!, statusCode: 409, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, Data(#"{"error":"series_incomplete"}"#.utf8))
        }

        let incompleteParent = await transport.submit(
            batch: batch,
            installationID: UUID(),
            credential: try makeCredential()
        )
        XCTAssertEqual(
            incompleteParent,
            .retryable(code: "series_incomplete", retryAfter: nil)
        )
        XCTAssertEqual(try fixture.spool.nextUploadChunkIndex(
            sampleUUID: fixture.sampleUUID,
            expectedPointCount: 4_001
        ), 0)
    }

    func testChunkTombstoneMapsToExactMixedBatchOrdinalWithoutParentPost() async throws {
        let fixture = try makeSeriesSpool(count: 2)
        defer { fixture.cleanup() }
        let requests = LockedRequests()
        MockURLProtocol.setHandler { request in
            _ = requests.append(request)
            return (HTTPURLResponse(
                url: request.url!, statusCode: 409, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!, Data(#"{"error":"source_object_tombstoned"}"#.utf8))
        }
        let batch = AppleHealthBatch(batchID: "series-tombstone", records: [
            .quantity(makeQuantityRecord(uuid: UUID(), count: 1)),
            .quantity(fixture.parent)
        ])

        let result = await makeTransport(seriesSpool: fixture.spool).submit(
            batch: batch,
            installationID: UUID(),
            credential: try makeCredential()
        )

        XCTAssertEqual(result, .tombstoned([
            RevisionHint(ordinal: 1, expectedBaseRevision: nil, disposition: "tombstoned")
        ]))
        XCTAssertEqual(requests.count, 1)
    }

    private func makeTransport(
        seriesSpool: (any QuantitySeriesSpooling)? = nil,
        requestPacer: any AppleHealthRequestPacing = ImmediateRequestPacer(),
        durableWorkProgressReporter: any DurableWorkProgressReporting =
            NoopDurableWorkProgressReporter.shared,
        now: @escaping @Sendable () -> Date = Date.init
    ) -> HTTPBatchTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return HTTPBatchTransport(
            session: URLSession(configuration: configuration),
            quantitySeriesSpool: seriesSpool,
            requestPacer: requestPacer,
            durableWorkProgressReporter: durableWorkProgressReporter,
            now: now
        )
    }

    private func makeSeriesSpool(count: Int) throws -> TransportSpoolFixture {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("transport-series-\(UUID().uuidString)", isDirectory: true)
        let spool = try FileQuantitySeriesSpool(rootURL: root)
        let sampleUUID = UUID()
        let writer = try spool.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: count
        )
        for index in 0..<count {
            try writer.append(QuantitySeriesPoint(
                value: Double(index),
                startAt: "2026-08-02T08:00:00.000Z",
                endAt: "2026-08-02T08:00:00.500Z"
            ))
        }
        _ = try writer.finish()
        return TransportSpoolFixture(
            root: root,
            spool: spool,
            sampleUUID: sampleUUID,
            parent: makeQuantityRecord(
                uuid: sampleUUID,
                count: count,
                seriesRef: QuantitySeriesReference()
            )
        )
    }

    private func makeCredential(path: String = "") throws -> CompanionCredential {
        try CompanionCredential(
            endpoint: URL(string: "https://example.invalid\(path)")!,
            bearerToken: String(repeating: "t", count: 32)
        )
    }

    private func receiptJSON(queueState: String) -> Data {
        Data("""
        {"accepted":true,"receipt_id":1,"status":"accepted","operation":"accepted",\
        "queue_state":"\(queueState)","object_count":1,"projected_count":0,\
        "unmapped_count":0,"object_revisions":[{"ordinal":0,"revision":1,"disposition":"head"}]}
        """.utf8)
    }
}

private func requestBodyData(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody { return body }
    let stream = try XCTUnwrap(request.httpBodyStream)
    stream.open()
    defer { stream.close() }

    var body = Data()
    var buffer = [UInt8](repeating: 0, count: 16_384)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count < 0 { throw try XCTUnwrap(stream.streamError) }
        if count == 0 { break }
        body.append(buffer, count: count)
    }
    return body
}

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ newHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let current = Self.handler
        Self.lock.unlock()
        do {
            let (response, data) = try XCTUnwrap(current)(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class LockedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return requests.count
    }

    @discardableResult
    func append(_ request: URLRequest) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let ordinal = requests.count
        requests.append(request)
        return ordinal
    }
}

private final class LockedIntegers: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Int] = []

    var values: [Int] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: Int) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}

private final class LockedProgressUpdates: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DurableWorkProgressUpdate] = []

    var values: [DurableWorkProgressUpdate] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ update: DurableWorkProgressUpdate) {
        lock.lock()
        storage.append(update)
        lock.unlock()
    }
}

private enum FailingMarkSeriesSpoolError: Error {
    case injectedFailure
}

private final class FailingMarkSeriesSpool: QuantitySeriesSpooling, @unchecked Sendable {
    private let base: any QuantitySeriesSpooling
    private let lock = NSLock()
    private var remainingFailures: Int

    init(base: any QuantitySeriesSpooling, failureCount: Int) {
        self.base = base
        self.remainingFailures = failureCount
    }

    func existingReference(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> QuantitySeriesReference? {
        try base.existingReference(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount
        )
    }

    func makeWriter(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> any QuantitySeriesWriting {
        try base.makeWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount
        )
    }

    func loadChunk(
        sampleUUID: UUID,
        expectedPointCount: Int,
        index: Int
    ) throws -> QuantitySeriesChunk {
        try base.loadChunk(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount,
            index: index
        )
    }

    func chunkCount(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> Int {
        try base.chunkCount(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount
        )
    }

    func nextUploadChunkIndex(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> Int {
        try base.nextUploadChunkIndex(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount
        )
    }

    func markChunkUploaded(
        sampleUUID: UUID,
        expectedPointCount: Int,
        index: Int
    ) throws {
        lock.lock()
        if remainingFailures > 0 {
            remainingFailures -= 1
            lock.unlock()
            throw FailingMarkSeriesSpoolError.injectedFailure
        }
        lock.unlock()
        try base.markChunkUploaded(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount,
            index: index
        )
    }

    func resetUploadProgress(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws {
        try base.resetUploadProgress(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount
        )
    }

    func removeAcceptedEvidence(sampleUUID: UUID) throws {
        try base.removeAcceptedEvidence(sampleUUID: sampleUUID)
    }

    func removeAllEvidence() throws {
        try base.removeAllEvidence()
    }
}

private enum PacerCallContext {
    @TaskLocal static var id: Int?
}

private final class LockedMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: TimeInterval
    private var readsByCallID: [Int: [TimeInterval]] = [:]

    init(_ value: TimeInterval) {
        self.storage = value
    }

    var value: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func read(callID: Int?) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        if let callID {
            readsByCallID[callID, default: []].append(storage)
        }
        return storage
    }

    func lastRead(callID: Int) -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return readsByCallID[callID]?.last
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        storage += interval
        lock.unlock()
    }
}

private actor AsyncGateSleeper {
    private struct PendingSleep {
        let interval: TimeInterval
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct CountWaiter {
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    private var pending: [PendingSleep] = []
    private var countWaiters: [CountWaiter] = []

    var pendingIntervals: [TimeInterval] {
        pending.map(\.interval)
    }

    func sleep(for interval: TimeInterval) async {
        await withCheckedContinuation { continuation in
            pending.append(PendingSleep(
                interval: interval,
                continuation: continuation
            ))
            resumeSatisfiedCountWaiters()
        }
    }

    func waitUntilPendingCount(_ count: Int) async {
        guard pending.count < count else { return }
        await withCheckedContinuation { continuation in
            countWaiters.append(CountWaiter(
                count: count,
                continuation: continuation
            ))
        }
    }

    func releaseAll() {
        let continuations = pending.map(\.continuation)
        pending.removeAll()
        continuations.forEach { $0.resume() }
    }

    private func resumeSatisfiedCountWaiters() {
        let satisfied = countWaiters.filter { pending.count >= $0.count }
        countWaiters.removeAll { pending.count >= $0.count }
        satisfied.forEach { $0.continuation.resume() }
    }
}

private struct ImmediateRequestPacer: AppleHealthRequestPacing {
    func waitForPermit() async throws {}
}

private final class CountingRequestPacer: AppleHealthRequestPacing, @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func waitForPermit() async throws {
        recordPermit()
    }

    private func recordPermit() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

private final class LockedDate: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Date

    init(_ value: Date) {
        self.storage = value
    }

    var value: Date {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func advance(by interval: TimeInterval) {
        lock.lock()
        storage = storage.addingTimeInterval(interval)
        lock.unlock()
    }
}

private actor TransportMemoryStateStore: CompanionStateStoring {
    private var state: CompanionState

    init(_ state: CompanionState) {
        self.state = state
    }

    func load() async throws -> CompanionState { state }
    func save(_ state: CompanionState) async throws { self.state = state }
    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        try mutation(&state)
    }
    func snapshot() -> CompanionState { state }
}

private actor TransportMemoryCredentialStore: CredentialStoring {
    private var credential: CompanionCredential?

    init(_ credential: CompanionCredential?) {
        self.credential = credential
    }

    func load() async throws -> CompanionCredential? { credential }
    func save(_ credential: CompanionCredential) async throws { self.credential = credential }
    func remove() async throws { credential = nil }
}

private actor TransportNoopHealthData: HealthDataReading {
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
        CapturedPage(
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
}

private struct TransportSpoolFixture {
    let root: URL
    let spool: FileQuantitySeriesSpool
    let sampleUUID: UUID
    let parent: QuantityRecord

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}
