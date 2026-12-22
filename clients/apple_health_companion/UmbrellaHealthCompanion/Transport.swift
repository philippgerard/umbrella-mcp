import Foundation

final class SubmissionContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    func cancel() {
        lock.lock()
        active = false
        lock.unlock()
    }
}

protocol AppleHealthRequestPacing: Sendable {
    func waitForPermit() async throws
}

actor AppleHealthRequestPacer: AppleHealthRequestPacing {
    static let shared = AppleHealthRequestPacer()

    private let minimumInterval: TimeInterval
    private let monotonicNow: @Sendable () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var lastPermitAt: TimeInterval?

    init(
        requestsPerMinute: Double = 100,
        monotonicNow: @escaping @Sendable () -> TimeInterval = {
            ProcessInfo.processInfo.systemUptime
        },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { interval in
            guard interval > 0 else { return }
            try await ContinuousClock().sleep(for: .seconds(interval))
        }
    ) {
        precondition(requestsPerMinute.isFinite && requestsPerMinute > 0)
        self.minimumInterval = 60 / requestsPerMinute
        self.monotonicNow = monotonicNow
        self.sleep = sleep
    }

    func waitForPermit() async throws {
        while true {
            try Task.checkCancellation()
            let current = monotonicNow()
            if let lastPermitAt {
                let remaining = minimumInterval - (current - lastPermitAt)
                if remaining > 0 {
                    try await sleep(remaining)
                    continue
                }
            }
            self.lastPermitAt = current
            return
        }
    }
}

protocol BatchSubmitting: Sendable {
    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential,
        continuation: SubmissionContinuation
    ) async -> SubmissionResult

    func releaseAcceptedSeriesEvidence(
        _ references: Set<SeriesCleanupReference>
    ) async -> Set<SeriesCleanupReference>

    func releaseAllSeriesEvidence() async -> Bool

    func submitScanStatus(
        _ report: ScanStatusReport,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> Bool
}

private struct QuantitySeriesChunkRequest: Encodable {
    let schemaVersion: Int
    let chunkIndex: Int
    let pointOffset: Int
    let parent: QuantityRecord
    let points: [QuantitySeriesPoint]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case chunkIndex = "chunk_index"
        case pointOffset = "point_offset"
        case parent, points
    }
}

private struct QuantitySeriesChunkReceipt: Decodable {
    let accepted: Bool
    let operation: String
    let chunkIndex: Int
    let pointOffset: Int
    let pointCount: Int

    enum CodingKeys: String, CodingKey {
        case accepted, operation
        case chunkIndex = "chunk_index"
        case pointOffset = "point_offset"
        case pointCount = "point_count"
    }
}

extension BatchSubmitting {
    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential,
        continuation: SubmissionContinuation
    ) async -> SubmissionResult {
        guard continuation.isActive else { return .cancelled }
        return await submit(
            batch: batch,
            installationID: installationID,
            credential: credential
        )
    }

    func releaseAcceptedSeriesEvidence(
        _ references: Set<SeriesCleanupReference>
    ) async -> Set<SeriesCleanupReference> { [] }

    func releaseAllSeriesEvidence() async -> Bool { true }

    // Reporting scan progress is optional by design: a transport that does not
    // implement it simply leaves the server's device_scan block unreported,
    // which is a truthful state rather than a failure.
    func submitScanStatus(
        _ report: ScanStatusReport,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> Bool { false }
}

final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

final class HTTPBatchTransport: BatchSubmitting, @unchecked Sendable {
    private let session: URLSession
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let now: @Sendable () -> Date
    private let delegateRetention: NoRedirectSessionDelegate?
    private let quantitySeriesSpool: (any QuantitySeriesSpooling)?
    private let requestPacer: any AppleHealthRequestPacing
    private let durableWorkProgressReporter: any DurableWorkProgressReporting

    init(
        session: URLSession,
        delegateRetention: NoRedirectSessionDelegate? = nil,
        quantitySeriesSpool: (any QuantitySeriesSpooling)? = nil,
        requestPacer: any AppleHealthRequestPacing = AppleHealthRequestPacer.shared,
        durableWorkProgressReporter: any DurableWorkProgressReporting =
            NoopDurableWorkProgressReporter.shared,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.session = session
        self.delegateRetention = delegateRetention
        self.quantitySeriesSpool = quantitySeriesSpool
        self.requestPacer = requestPacer
        self.durableWorkProgressReporter = durableWorkProgressReporter
        self.now = now
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    static func live(
        quantitySeriesSpool: any QuantitySeriesSpooling,
        durableWorkProgressReporter: any DurableWorkProgressReporting =
            NoopDurableWorkProgressReporter.shared
    ) -> HTTPBatchTransport {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = true
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        let delegate = NoRedirectSessionDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        return HTTPBatchTransport(
            session: session,
            delegateRetention: delegate,
            quantitySeriesSpool: quantitySeriesSpool,
            durableWorkProgressReporter: durableWorkProgressReporter
        )
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> SubmissionResult {
        await submit(
            batch: batch,
            installationID: installationID,
            credential: credential,
            continuation: SubmissionContinuation()
        )
    }

    func submit(
        batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential,
        continuation: SubmissionContinuation
    ) async -> SubmissionResult {
        guard continuation.isActive else { return .cancelled }
        guard AppleHealthContract.supportedSchemaVersions.contains(batch.schemaVersion),
              !batch.records.isEmpty,
              batch.records.count <= AppleHealthContract.maximumRecords else {
            return .permanent(code: "invalid_local_batch")
        }

        if let preparationFailure = await prepareQuantitySeries(
            for: batch,
            installationID: installationID,
            credential: credential,
            continuation: continuation
        ) {
            return preparationFailure
        }

        guard continuation.isActive else { return .cancelled }

        let body: Data
        do {
            body = try encoder.encode(batch)
        } catch {
            return .permanent(code: "batch_encoding_failed")
        }
        guard body.count <= AppleHealthContract.maximumBodyBytes else {
            return .permanent(code: "batch_too_large")
        }

        let endpoint = credential.intakeEndpoint

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credential.bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue(
            installationID.uuidString.lowercased(),
            forHTTPHeaderField: "X-Apple-Health-Installation-ID"
        )

        if let pacingFailure = await waitForRequestPermit(continuation: continuation) {
            return pacingFailure
        }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .retryable(code: "invalid_http_response", retryAfter: nil)
            }
            var data = Data()
            data.reserveCapacity(min(
                Int(http.expectedContentLength > 0 ? http.expectedContentLength : 0),
                AppleHealthContract.maximumReceiptBytes
            ))
            for try await byte in bytes {
                guard data.count < AppleHealthContract.maximumReceiptBytes else {
                    return .retryable(code: "oversized_server_response", retryAfter: nil)
                }
                data.append(byte)
            }
            let result = classify(
                status: http.statusCode,
                headers: http.allHeaderFields,
                data: data,
                batch: batch
            )
            if case .permanent(code: "series_incomplete") = result {
                guard resetQuantitySeriesProgress(for: batch) else {
                    return .permanent(code: "series_spool_unavailable")
                }
                return .retryable(code: "series_incomplete", retryAfter: nil)
            }
            return result
        } catch {
            return .retryable(code: "transport_unavailable", retryAfter: nil)
        }
    }

    func releaseAcceptedSeriesEvidence(
        _ references: Set<SeriesCleanupReference>
    ) async -> Set<SeriesCleanupReference> {
        guard let quantitySeriesSpool else { return references }
        var failures: Set<SeriesCleanupReference> = []
        for reference in references {
            do {
                try quantitySeriesSpool.removeAcceptedEvidence(
                    sampleUUID: reference.sampleUUID
                )
            } catch {
                failures.insert(reference)
            }
        }
        return failures
    }

    func releaseAllSeriesEvidence() async -> Bool {
        guard let quantitySeriesSpool else { return true }
        do {
            try quantitySeriesSpool.removeAllEvidence()
            return true
        } catch {
            return false
        }
    }

    private func prepareQuantitySeries(
        for batch: AppleHealthBatch,
        installationID: UUID,
        credential: CompanionCredential,
        continuation: SubmissionContinuation
    ) async -> SubmissionResult? {
        let seriesRecords = batch.records.enumerated().compactMap { ordinal, record -> (Int, QuantityRecord)? in
            guard case .quantity(let quantity) = record,
                  quantity.seriesRef != nil else { return nil }
            return (ordinal, quantity)
        }
        guard !seriesRecords.isEmpty else { return nil }
        guard batch.schemaVersion == 3,
              let quantitySeriesSpool,
              seriesRecords.allSatisfy({ element in
                  let quantity = element.1
                  return quantity.count > 1
                      && quantity.series == nil
                      && quantity.seriesRef?.protocolName == "chunked-v1"
              }) else {
            return .permanent(code: "invalid_local_series")
        }

        for (ordinal, parent) in seriesRecords {
            let count: Int
            let nextIndex: Int
            do {
                count = try quantitySeriesSpool.chunkCount(
                    sampleUUID: parent.uuid,
                    expectedPointCount: parent.count
                )
                nextIndex = try quantitySeriesSpool.nextUploadChunkIndex(
                    sampleUUID: parent.uuid,
                    expectedPointCount: parent.count
                )
            } catch {
                return .permanent(code: "series_spool_unavailable")
            }

            for index in nextIndex..<count {
                guard continuation.isActive else { return .cancelled }
                let chunk: QuantitySeriesChunk
                do {
                    chunk = try quantitySeriesSpool.loadChunk(
                        sampleUUID: parent.uuid,
                        expectedPointCount: parent.count,
                        index: index
                    )
                } catch {
                    return .permanent(code: "series_spool_unavailable")
                }
                if let failure = await submitSeriesChunk(
                    chunk,
                    parent: parent,
                    batchOrdinal: ordinal,
                    installationID: installationID,
                    credential: credential,
                    continuation: continuation
                ) {
                    if case .permanent(code: "series_prefix_missing") = failure {
                        do {
                            try quantitySeriesSpool.resetUploadProgress(
                                sampleUUID: parent.uuid,
                                expectedPointCount: parent.count
                            )
                        } catch {
                            return .permanent(code: "series_spool_unavailable")
                        }
                        return .retryable(code: "series_prefix_missing", retryAfter: nil)
                    }
                    return failure
                }
                guard continuation.isActive, !Task.isCancelled else {
                    return .cancelled
                }
                do {
                    try quantitySeriesSpool.markChunkUploaded(
                        sampleUUID: parent.uuid,
                        expectedPointCount: parent.count,
                        index: index
                    )
                } catch {
                    return .retryable(
                        code: "series_spool_progress_unavailable",
                        retryAfter: nil
                    )
                }
                durableWorkProgressReporter.reportDurableWorkCompleted()
            }
        }
        return nil
    }

    private func resetQuantitySeriesProgress(for batch: AppleHealthBatch) -> Bool {
        guard let quantitySeriesSpool else { return false }
        do {
            for record in batch.records {
                guard case .quantity(let quantity) = record,
                      quantity.count > 1,
                      quantity.seriesRef?.protocolName == "chunked-v1" else { continue }
                try quantitySeriesSpool.resetUploadProgress(
                    sampleUUID: quantity.uuid,
                    expectedPointCount: quantity.count
                )
            }
            return true
        } catch {
            return false
        }
    }

    /// Post unverified scan progress. Best effort by contract: the caller must
    /// never let the outcome influence an anchor, an outbox entry, or a batch.
    func submitScanStatus(
        _ report: ScanStatusReport,
        installationID: UUID,
        credential: CompanionCredential
    ) async -> Bool {
        guard !report.lanes.isEmpty, let endpoint = credential.scanStatusEndpoint else {
            return false
        }

        let body: Data
        do {
            body = try encoder.encode(report)
        } catch {
            return false
        }
        guard body.count <= AppleHealthContract.maximumScanStatusBytes else { return false }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credential.bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue(
            installationID.uuidString.lowercased(),
            forHTTPHeaderField: "X-Apple-Health-Installation-ID"
        )

        do {
            try await requestPacer.waitForPermit()
        } catch {
            return false
        }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return false }
            var data = Data()
            for try await byte in bytes {
                guard data.count < AppleHealthContract.maximumReceiptBytes else { return false }
                data.append(byte)
            }
            return http.statusCode == 200
        } catch {
            return false
        }
    }

    private func submitSeriesChunk(
        _ chunk: QuantitySeriesChunk,
        parent: QuantityRecord,
        batchOrdinal: Int,
        installationID: UUID,
        credential: CompanionCredential,
        continuation: SubmissionContinuation
    ) async -> SubmissionResult? {
        guard let endpoint = credential.quantitySeriesChunkEndpoint else {
            return .permanent(code: "invalid_local_series_endpoint")
        }
        let body: Data
        do {
            body = try encoder.encode(QuantitySeriesChunkRequest(
                schemaVersion: 3,
                chunkIndex: chunk.index,
                pointOffset: chunk.pointOffset,
                parent: parent,
                points: chunk.points
            ))
        } catch {
            return .permanent(code: "series_chunk_encoding_failed")
        }
        guard body.count <= AppleHealthContract.maximumIndividualRecordBytes else {
            return .permanent(code: "series_chunk_too_large")
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "PUT"
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credential.bearerToken)", forHTTPHeaderField: "Authorization")
        request.setValue(
            installationID.uuidString.lowercased(),
            forHTTPHeaderField: "X-Apple-Health-Installation-ID"
        )

        if let pacingFailure = await waitForRequestPermit(continuation: continuation) {
            return pacingFailure
        }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .retryable(code: "invalid_series_chunk_response", retryAfter: nil)
            }
            var data = Data()
            data.reserveCapacity(min(
                Int(http.expectedContentLength > 0 ? http.expectedContentLength : 0),
                AppleHealthContract.maximumReceiptBytes
            ))
            for try await byte in bytes {
                guard data.count < AppleHealthContract.maximumReceiptBytes else {
                    return .retryable(code: "oversized_series_chunk_response", retryAfter: nil)
                }
                data.append(byte)
            }
            if http.statusCode == 200 || http.statusCode == 201 {
                guard let receipt = try? decoder.decode(QuantitySeriesChunkReceipt.self, from: data),
                      receipt.accepted,
                      ["accepted", "duplicate"].contains(receipt.operation),
                      receipt.chunkIndex == chunk.index,
                      receipt.pointOffset == chunk.pointOffset,
                      receipt.pointCount == chunk.points.count else {
                    return .retryable(code: "invalid_series_chunk_receipt", retryAfter: nil)
                }
                return nil
            }
            if http.statusCode == 401 || http.statusCode == 403 { return .unauthorized }
            let envelope = try? decoder.decode(IntakeErrorEnvelope.self, from: data)
            let code = envelope.flatMap { safeServerCode($0.error) }
                ?? boundedHTTPCode(http.statusCode)
            if http.statusCode == 409, code == "source_object_tombstoned" {
                return .tombstoned([
                    RevisionHint(
                        ordinal: batchOrdinal,
                        expectedBaseRevision: nil,
                        disposition: "tombstoned"
                    )
                ])
            }
            if http.statusCode == 408 || http.statusCode == 429 || http.statusCode >= 500 {
                return .retryable(
                    code: code,
                    retryAfter: parseRetryAfter(http.allHeaderFields)
                )
            }
            return .permanent(code: code)
        } catch {
            return .retryable(code: "transport_unavailable", retryAfter: nil)
        }
    }

    private func waitForRequestPermit(
        continuation: SubmissionContinuation
    ) async -> SubmissionResult? {
        guard continuation.isActive, !Task.isCancelled else { return .cancelled }
        do {
            try await requestPacer.waitForPermit()
        } catch {
            if error is CancellationError || Task.isCancelled || !continuation.isActive {
                return .cancelled
            }
            return .retryable(code: "transport_unavailable", retryAfter: nil)
        }
        guard continuation.isActive, !Task.isCancelled else { return .cancelled }
        return nil
    }

    private func classify(
        status: Int,
        headers: [AnyHashable: Any],
        data: Data,
        batch: AppleHealthBatch
    ) -> SubmissionResult {
        let retryAfter = parseRetryAfter(headers)

        if status == 200 || status == 202 {
            guard let receipt = try? decoder.decode(IntakeReceipt.self, from: data),
                  valid(receipt: receipt, for: batch),
                  ["queued", "already_queued", "not_needed"].contains(receipt.queueState) else {
                return .retryable(code: "invalid_server_receipt", retryAfter: nil)
            }
            return .accepted(receipt)
        }

        if status == 503,
           let receipt = try? decoder.decode(IntakeReceipt.self, from: data),
           valid(receipt: receipt, for: batch),
           receipt.queueState == "deferred" {
            return .deferred(receipt, retryAfter: retryAfter)
        }

        if status == 401 || status == 403 { return .unauthorized }

        let envelope = try? decoder.decode(IntakeErrorEnvelope.self, from: data)
        let code = envelope.flatMap { safeServerCode($0.error) } ?? boundedHTTPCode(status)

        if status == 409, code == "stale_base_revision", let hints = envelope?.revisionHints {
            return valid(hints: hints, for: batch, requireRevision: true)
                ? .stale(hints)
                : .permanent(code: "invalid_revision_hints")
        }

        if status == 409, code == "source_object_tombstoned", let hints = envelope?.revisionHints {
            return valid(hints: hints, for: batch, requireRevision: false)
                ? .tombstoned(hints)
                : .permanent(code: "invalid_revision_hints")
        }

        if status == 408 || status == 429 || status >= 500 {
            return .retryable(code: code, retryAfter: retryAfter)
        }
        return .permanent(code: code)
    }

    private func valid(receipt: IntakeReceipt, for batch: AppleHealthBatch) -> Bool {
        guard receipt.accepted,
              receipt.receiptID > 0,
              ["accepted", "projected"].contains(receipt.status),
              ["accepted", "duplicate"].contains(receipt.operation),
              receipt.objectCount > 0,
              receipt.objectCount <= AppleHealthContract.maximumRecords,
              receipt.projectedCount >= 0,
              receipt.unmappedCount >= 0,
              receipt.objectCount == batch.records.count,
              receipt.objectRevisions.count == batch.records.count else { return false }
        let ordinals = receipt.objectRevisions.map(\.ordinal)
        return Set(ordinals).count == ordinals.count
            && ordinals.allSatisfy { batch.records.indices.contains($0) }
            && receipt.objectRevisions.allSatisfy {
                $0.revision > 0
                    && $0.revision <= AppleHealthContract.maximumServerRevision
                    && ($0.disposition == "head" || $0.disposition == "historical")
            }
    }

    private func valid(
        hints: [RevisionHint],
        for batch: AppleHealthBatch,
        requireRevision: Bool
    ) -> Bool {
        guard !hints.isEmpty else { return false }
        let ordinals = hints.map(\.ordinal)
        return Set(ordinals).count == ordinals.count && hints.allSatisfy { hint in
            guard batch.records.indices.contains(hint.ordinal) else { return false }
            if requireRevision {
                return hint.disposition == "reread_and_retry"
                    && hint.expectedBaseRevision.map {
                        $0 >= 0 && $0 <= AppleHealthContract.maximumBaseRevision
                    } == true
                    && batch.records[hint.ordinal].isComposite
            }
            return hint.disposition == "tombstoned"
        }
    }

    private func parseRetryAfter(_ headers: [AnyHashable: Any]) -> Date? {
        let raw = headers.first { String(describing: $0.key).lowercased() == "retry-after" }
            .map { String(describing: $0.value) }
        guard let raw else { return nil }
        if let seconds = TimeInterval(raw), seconds >= 0 { return now().addingTimeInterval(seconds) }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter.date(from: raw)
    }

    private func boundedHTTPCode(_ status: Int) -> String {
        "http_\(min(max(status, 0), 999))"
    }

    private func safeServerCode(_ code: String) -> String? {
        guard code.utf8.count <= 64,
              code.range(of: #"^[a-z][a-z0-9_]*$"#, options: .regularExpression) != nil else {
            return nil
        }
        return code
    }
}
