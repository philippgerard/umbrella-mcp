import Foundation

struct SyncStatusSnapshot: Equatable, Sendable {
    let pendingBatchCount: Int
    let pendingRecordCount: Int
    let quarantinedBatchCount: Int
    let compositeConflictBatchCount: Int
    let lastSuccessfulUploadAt: Date?
    let errorCodes: [String]
    let isSynchronizing: Bool
    let acceptedBatchCountSinceLaunch: Int
    let acceptedRecordCountSinceLaunch: Int
    let importProgressBaselineAvailable: Bool
    let importCatchUpComplete: Bool
    let discoveredRecordCount: Int
    let serverConfirmedRecordCount: Int
    let knownOpenRecordCount: Int
    let resolvedWithoutConfirmationRecordCount: Int
    let importOpportunityCompletedUnitCount: Int
    let importOpportunityTotalUnitCount: Int

    init(
        pendingBatchCount: Int,
        pendingRecordCount: Int = 0,
        quarantinedBatchCount: Int,
        compositeConflictBatchCount: Int,
        lastSuccessfulUploadAt: Date?,
        errorCodes: [String],
        isSynchronizing: Bool = false,
        acceptedBatchCountSinceLaunch: Int = 0,
        acceptedRecordCountSinceLaunch: Int = 0,
        importProgressBaselineAvailable: Bool = false,
        importCatchUpComplete: Bool = false,
        discoveredRecordCount: Int = 0,
        serverConfirmedRecordCount: Int = 0,
        knownOpenRecordCount: Int = 0,
        resolvedWithoutConfirmationRecordCount: Int = 0,
        importOpportunityCompletedUnitCount: Int = 0,
        importOpportunityTotalUnitCount: Int = 0
    ) {
        self.pendingBatchCount = pendingBatchCount
        self.pendingRecordCount = pendingRecordCount
        self.quarantinedBatchCount = quarantinedBatchCount
        self.compositeConflictBatchCount = compositeConflictBatchCount
        self.lastSuccessfulUploadAt = lastSuccessfulUploadAt
        self.errorCodes = errorCodes
        self.isSynchronizing = isSynchronizing
        self.acceptedBatchCountSinceLaunch = acceptedBatchCountSinceLaunch
        self.acceptedRecordCountSinceLaunch = acceptedRecordCountSinceLaunch
        self.importProgressBaselineAvailable = importProgressBaselineAvailable
        self.importCatchUpComplete = importCatchUpComplete
        self.discoveredRecordCount = discoveredRecordCount
        self.serverConfirmedRecordCount = serverConfirmedRecordCount
        self.knownOpenRecordCount = knownOpenRecordCount
        self.resolvedWithoutConfirmationRecordCount = resolvedWithoutConfirmationRecordCount
        self.importOpportunityCompletedUnitCount = importOpportunityCompletedUnitCount
        self.importOpportunityTotalUnitCount = importOpportunityTotalUnitCount
    }

    var determinateImportProgress: Double? {
        guard importProgressBaselineAvailable, importCatchUpComplete else { return nil }
        guard discoveredRecordCount > 0 else { return 1 }
        return Double(discoveredRecordCount - knownOpenRecordCount)
            / Double(discoveredRecordCount)
    }

    var importOpportunityProgress: Double? {
        guard importOpportunityTotalUnitCount > 0 else { return nil }
        return Double(importOpportunityCompletedUnitCount)
            / Double(importOpportunityTotalUnitCount)
    }

    var hasTransferActivity: Bool {
        pendingBatchCount > 0
            || lastSuccessfulUploadAt != nil
            || importCatchUpComplete
            || discoveredRecordCount > 0
            || serverConfirmedRecordCount > 0
            || knownOpenRecordCount > 0
            || acceptedBatchCountSinceLaunch > 0
            || acceptedRecordCountSinceLaunch > 0
            || errorCodes.contains { $0 != "state_unavailable" }
    }

    var isStateUnavailable: Bool { errorCodes.contains("state_unavailable") }
}

struct SyncProgressSnapshot: Equatable, Sendable {
    let status: SyncStatusSnapshot
    let compositeConflictPrompt: CompositeConflictPrompt?
}

struct CompositeConflictPrompt: Equatable, Sendable {
    let token: UUID
    let kind: String
    let providerType: String
    let startedAt: String
    let endedAt: String
}

enum CaptureOutcome: Equatable, Sendable {
    case staged(recordCount: Int, batchCount: Int)
    case caughtUp
    case noChanges
    case locallyResolved
    case superseded
    case blocked(code: String)
}

enum SynchronizationOutcome: Equatable, Sendable {
    case completedAllLanes
    case blocked
    case paused
    case cancelled
}

private enum LaneSynchronizationOutcome {
    case caughtUp
    case blocked
    case paused
    case cancelled
}

private enum SynchronizationActivationState {
    case enabled
    case disabled
    case unavailable
}

enum SyncEngineError: Error, Equatable {
    case outboxCapacityReached
    case outboxByteCapacityReached
    case recordExceedsTransportLimit
    case duplicateRecordIdentity
    case stateChanged
    case explicitDeletionMissing
    case destinationBindingMissing
    case destinationBindingMismatch
    case endpointChangeRequiresReset
    case configurationMissing
    case pendingDataPreventsReset
    case seriesSpoolCleanupFailed
    case configurationResetInProgress
    case staleCompositeUnchanged
    case compositeConflictNotFound
    case compositeConflictChanged
}

private struct RetryWakeDescriptor: Hashable, Sendable {
    let lane: SyncLane
    let batchID: String
    let deadline: Date
    let activationGeneration: UInt64
}

private struct UnpersistedSubmissionResult: Equatable, Sendable {
    let pending: PendingPage
    let result: SubmissionResult
}

private struct LocalCommitReplayDescriptor: Hashable, Sendable {
    let lane: SyncLane
    let batchID: String
    let activationGeneration: UInt64
}

actor HealthSyncEngine {
    private static let maximumOutboxBatchesPerLane = 200
    private static let defaultMaximumPersistedOutboxBytes = 64_000_000
    private static let targetBodyBytes = 7_000_000
    private static let maximumFlushSteps = 50
    private static let maximumCapturePagesBeforeYield = 200
    private static let minimumDueRetryRearmDelay: TimeInterval = 1

    private let stateStore: any CompanionStateStoring
    private let credentialStore: any CredentialStoring
    nonisolated private let healthData: any HealthDataReading
    private let transport: any BatchSubmitting
    private let durableWorkProgressReporter: any DurableWorkProgressReporting
    private let now: @Sendable () -> Date
    private let makeUUID: @Sendable () -> UUID
    private let retrySleep: @Sendable (TimeInterval) async throws -> Void
    private let maximumPersistedOutboxBytes: Int
    private var activationGeneration: UInt64 = 0
    private var credentialGeneration: UInt64 = 0
    private var activeSubmissionContinuations: [SyncLane: SubmissionContinuation] = [:]
    private var activeCaptureCount = 0
    private var captureDrainWaiters: [CheckedContinuation<Void, Never>] = []
    private var activeFlushLanes: Set<SyncLane> = []
    private var flushCompletionWaiters: [SyncLane: [CheckedContinuation<Void, Never>]] = [:]
    private var capacityProgressGeneration: UInt64 = 0
    private var seriesCleanupInProgress = false
    private var seriesCleanupWaiters: [CheckedContinuation<Void, Never>] = []
    private var configurationResetInProgress = false
    private var activeSynchronizationCount = 0
    private var acceptedBatchIDsSinceLaunch: Set<String> = []
    // Deliberately not persisted: re-sending an unchanged report after a
    // relaunch is idempotent on the server, and keeping it out of the durable
    // state file avoids changing a format that guards real pending work.
    private var lastScanReportFingerprint: String?
    private var acceptedBatchCountSinceLaunch = 0
    private var acceptedRecordCountSinceLaunch = 0
    private var progressObserver: (@Sendable () -> Void)?
    private var retryWakeTask: Task<Void, Never>?
    private var retryWakeToken: UInt64 = 0
    private var retryWakeDescriptor: RetryWakeDescriptor?
    private var lastFiredRetryWake: RetryWakeDescriptor?
    private var rearmedUnchangedDueRetryWakes: Set<RetryWakeDescriptor> = []
    private var exhaustedRetryWakes: Set<RetryWakeDescriptor> = []
    private var unpersistedSubmissionResults: [SyncLane: UnpersistedSubmissionResult] = [:]
    private var localCommitReplayTasks: [
        LocalCommitReplayDescriptor: Task<Void, Never>
    ] = [:]
    private var attemptedLocalCommitReplays: Set<LocalCommitReplayDescriptor> = []

    init(
        stateStore: any CompanionStateStoring,
        credentialStore: any CredentialStoring,
        healthData: any HealthDataReading,
        transport: any BatchSubmitting,
        durableWorkProgressReporter: any DurableWorkProgressReporting =
            NoopDurableWorkProgressReporter.shared,
        now: @escaping @Sendable () -> Date = Date.init,
        makeUUID: @escaping @Sendable () -> UUID = UUID.init,
        retrySleep: @escaping @Sendable (TimeInterval) async throws -> Void = { delay in
            guard delay > 0 else { return }
            try await ContinuousClock().sleep(for: .seconds(delay))
        },
        maximumPersistedOutboxBytes: Int = HealthSyncEngine.defaultMaximumPersistedOutboxBytes
    ) {
        self.stateStore = stateStore
        self.credentialStore = credentialStore
        self.healthData = healthData
        self.transport = transport
        self.durableWorkProgressReporter = durableWorkProgressReporter
        self.now = now
        self.makeUUID = makeUUID
        self.retrySleep = retrySleep
        self.maximumPersistedOutboxBytes = maximumPersistedOutboxBytes
    }

    func requestAuthorizationAndStartObservers() async throws {
        guard try await configurationIsBound() else {
            throw SyncEngineError.destinationBindingMismatch
        }
        try await healthData.requestAuthorization()
        try await healthData.enableBackgroundDelivery()
        try await stateStore.update { $0.syncEnabled = true }
        activationGeneration &+= 1
        replaceObservers()
    }

    func requestReadAuthorization() async throws {
        try await healthData.requestAuthorization()
    }

    func disableSynchronization() async throws {
        activationGeneration &+= 1
        cancelRetryWake()
        cancelLocalCommitReplays()
        activeSubmissionContinuations.values.forEach { $0.cancel() }
        try await stateStore.update { $0.syncEnabled = false }
    }

    func configureInitial(_ credential: CompanionCredential) async throws {
        let destinationID = credential.destinationID
        try await stateStore.update { state in
            if let current = state.destinationID {
                guard current == destinationID else {
                    throw SyncEngineError.endpointChangeRequiresReset
                }
            } else {
                guard state.isDestinationPristine else {
                    throw SyncEngineError.destinationBindingMissing
                }
                state.destinationID = destinationID
            }
        }
        try await credentialStore.save(credential)
        credentialGeneration &+= 1
    }

    func rotateBearerToken(_ bearerToken: String) async throws {
        guard let current = try await credentialStore.load() else {
            throw SyncEngineError.configurationMissing
        }
        let replacement = try CompanionCredential(
            endpoint: current.endpoint,
            bearerToken: bearerToken
        )
        let state = try await stateStore.load()
        guard state.destinationID == replacement.destinationID else {
            throw SyncEngineError.destinationBindingMismatch
        }
        try await credentialStore.save(replacement)
        credentialGeneration &+= 1
        try await stateStore.update { state in
            for lane in SyncLane.allCases {
                var laneState = state.lanes[lane] ?? .empty
                guard var pending = laneState.outbox.first,
                      pending.lastErrorCode == "authentication_failed",
                      pending.retryDisposition == nil else { continue }
                pending.attemptCount = 0
                pending.retryNotBefore = nil
                pending.lastErrorCode = nil
                laneState.outbox[0] = pending
                laneState.lastErrorCode = nil
                state.lanes[lane] = laneState
            }
        }
    }

    func resetConfigurationForNewDestination() async throws {
        guard !configurationResetInProgress else {
            throw SyncEngineError.configurationResetInProgress
        }
        configurationResetInProgress = true
        defer { configurationResetInProgress = false }
        activationGeneration &+= 1
        cancelRetryWake()
        cancelLocalCommitReplays()
        activeSubmissionContinuations.values.forEach { $0.cancel() }
        await waitForCapturesToDrain()
        _ = await retryAcceptedSeriesCleanup(reportingOn: .heartRate)
        let initial = try await stateStore.load()
        guard initial.lanes.values.allSatisfy({ $0.outbox.isEmpty }),
              initial.pendingSeriesCleanup.isEmpty else {
            throw SyncEngineError.pendingDataPreventsReset
        }
        guard await transport.releaseAllSeriesEvidence() else {
            throw SyncEngineError.seriesSpoolCleanupFailed
        }
        try await stateStore.update { state in
            guard state.lanes.values.allSatisfy({ $0.outbox.isEmpty }),
                  state.pendingSeriesCleanup.isEmpty else {
                throw SyncEngineError.pendingDataPreventsReset
            }
            state.syncEnabled = false
        }
        try await credentialStore.remove()
        credentialGeneration &+= 1
        try await stateStore.save(.empty(installationID: makeUUID()))
        unpersistedSubmissionResults.removeAll()
    }

    func configurationResetIsInProgress() -> Bool {
        configurationResetInProgress
    }

#if DEBUG
    func debugSeriesCleanupWaiterCount() -> Int {
        seriesCleanupWaiters.count
    }

    func debugFlushWaiterCount(for lane: SyncLane) -> Int {
        flushCompletionWaiters[lane]?.count ?? 0
    }
#endif

    func requeueQuarantinedBatches() async throws {
        try await stateStore.update { state in
            for lane in SyncLane.allCases {
                var laneState = state.lanes[lane] ?? .empty
                var changed = false
                for index in laneState.outbox.indices
                where laneState.outbox[index].retryDisposition == "permanent" {
                    laneState.outbox[index].retryDisposition = nil
                    laneState.outbox[index].retryNotBefore = nil
                    laneState.outbox[index].lastErrorCode = nil
                    changed = true
                }
                if changed {
                    laneState.lastErrorCode = nil
                    state.lanes[lane] = laneState
                }
            }
        }
    }

    func nextCompositeConflictPrompt() async -> CompositeConflictPrompt? {
        guard let snapshot = try? await stateStore.load() else { return nil }
        return Self.compositeConflictPrompt(in: snapshot)
    }

    private static func compositeConflictPrompt(
        in snapshot: CompanionState
    ) -> CompositeConflictPrompt? {
        for lane in SyncLane.allCases {
            guard let pending = snapshot.lanes[lane]?.outbox.first,
                  pending.retryDisposition == "composite_conflict",
                  let token = pending.conflictConfirmationToken,
                  let hint = pending.conflictHints?.first,
                  pending.batch.records.indices.contains(hint.ordinal) else { continue }
            switch pending.batch.records[hint.ordinal] {
            case .workout(let record):
                return CompositeConflictPrompt(
                    token: token,
                    kind: "Workout",
                    providerType: record.activityType,
                    startedAt: record.startAt,
                    endedAt: record.endAt
                )
            case .sleepSession(let record):
                return CompositeConflictPrompt(
                    token: token,
                    kind: "Schlaf-Session",
                    providerType: "HealthKit Sleep Analysis",
                    startedAt: record.startAt,
                    endedAt: record.endAt
                )
            case .quantity, .sleepSample, .deleted:
                continue
            }
        }
        return nil
    }

    func confirmNextCompositeConflictUsingLocalData(token: UUID) async throws {
        let snapshot = try await stateStore.load()
        guard let lane = SyncLane.allCases.first(where: {
            snapshot.lanes[$0]?.outbox.first?.retryDisposition == "composite_conflict"
        }), let pending = snapshot.lanes[lane]?.outbox.first,
           pending.conflictConfirmationToken == token,
           let hints = pending.conflictHints, !hints.isEmpty else {
            throw SyncEngineError.compositeConflictNotFound
        }

        var confirmed = pending
        var missingOrdinals: [Int] = []
        for hint in hints {
            guard let expected = hint.expectedBaseRevision,
                  confirmed.batch.records.indices.contains(hint.ordinal),
                  confirmed.batch.records[hint.ordinal].isComposite else {
                throw SyncEngineError.compositeConflictNotFound
            }
            let quarantined = confirmed.batch.records[hint.ordinal]
            do {
                let reread = try await healthData.refreshComposite(
                    quarantined,
                    baseRevision: expected
                )
                guard Self.sameCompositeContentIgnoringRevision(quarantined, reread) else {
                    throw SyncEngineError.compositeConflictChanged
                }
                confirmed.batch.records[hint.ordinal] = reread
            } catch HealthReadError.objectNotFound {
                missingOrdinals.append(hint.ordinal)
            }
        }
        confirmed.retryDisposition = nil
        confirmed.retryNotBefore = nil
        confirmed.lastErrorCode = nil
        confirmed.conflictHints = nil
        confirmed.conflictConfirmationToken = nil
        confirmed.conflictResolutionConfirmedAt = now()
        let confirmedAt = confirmed.conflictResolutionConfirmedAt
        let confirmedTemplate = confirmed
        let missing = missingOrdinals

        try await stateStore.update { state in
            var resolved = confirmedTemplate
            var laneState = state.lanes[lane] ?? .empty
            guard laneState.outbox.first == pending else {
                throw SyncEngineError.stateChanged
            }

            if !missing.isEmpty {
                let laterDeletions = Set(laneState.outbox.dropFirst().flatMap { page in
                    page.batch.records.compactMap { record -> RecordIdentity? in
                        if case .deleted = record { return record.identity }
                        return nil
                    }
                })
                let missingIdentities = missing.map {
                    pending.batch.records[$0].identity
                }
                guard missingIdentities.allSatisfy(laterDeletions.contains) else {
                    throw SyncEngineError.explicitDeletionMissing
                }
                Self.recordResolutionWithoutConfirmation(
                    of: missing.map { pending.batch.records[$0] },
                    from: pending,
                    in: &laneState
                )
                for ordinal in missing.sorted(by: >) {
                    resolved.batch.records.remove(at: ordinal)
                }
            }

            if resolved.batch.records.isEmpty {
                Self.completeFirstPending(&laneState, pending: resolved)
            } else {
                resolved.conflictResolutionConfirmedAt = confirmedAt
                laneState.outbox[0] = resolved
            }
            laneState.lastErrorCode = nil
            state.lanes[lane] = laneState
        }
    }

    nonisolated func startObservers() {
        healthData.startObservers(observerHandler())
    }

    nonisolated func replaceObservers() {
        healthData.replaceObservers(observerHandler())
    }

    nonisolated private func observerHandler() -> @Sendable (SyncLane, ObserverCompletion) -> Void {
        { [weak self] lane, completion in
            Task {
                guard let self else {
                    completion.call()
                    return
                }
                guard await self.observerSyncAllowed() else {
                    completion.call()
                    return
                }
                await self.synchronizeObserverLane(lane, completion: completion)
            }
        }
    }

    private func synchronizeObserverLane(
        _ lane: SyncLane,
        completion: ObserverCompletion
    ) async {
        beginSynchronization()
        defer { finishSynchronization() }
        // HKObserverQuery is only a change signal, while the anchored query is
        // authoritative. Drain the bounded anchored-query window through durable
        // local staging before acknowledging the signal. Ordinary delivery stays
        // outside the observer completion contract. If the local window fills,
        // bounded receipt-gated flushing makes room before capture continues;
        // HealthKit is not acknowledged while a later anchor page is known to be
        // unstaged.
        var stagedForDelivery = false
        observerDrain: while true {
            guard await isSyncEnabled() else {
                completion.call()
                cancelRetryWake()
                return
            }
            guard !Task.isCancelled else {
                await armRetryWakeIfNeeded()
                return
            }

            for _ in 0..<Self.maximumCapturePagesBeforeYield {
                let outcome = await capture(lane, requiresActivation: true)
                switch outcome {
                case .staged:
                    stagedForDelivery = true
                case .locallyResolved, .superseded:
                    continue
                case .caughtUp:
                    completion.call()
                    if stagedForDelivery {
                        await synchronize(lane)
                    } else {
                        await armRetryWakeIfNeeded()
                    }
                    return
                case .noChanges:
                    if await isSyncEnabled() {
                        continue observerDrain
                    }
                    completion.call()
                    cancelRetryWake()
                    return
                case .blocked where Self.isCapacityBlocked(outcome):
                    let flushProgress = await flushAllPendingUploads()
                    if flushProgress {
                        continue observerDrain
                    }
                    await armRetryWakeIfNeeded()
                    return
                case .blocked:
                    await armRetryWakeIfNeeded()
                    return
                }
            }

            let flushProgress = await flushAllPendingUploads()
            let pendingAfterBoundary = await firstPending(in: lane)
            if flushProgress || pendingAfterBoundary == nil {
                await Task.yield()
                continue
            }
            await armRetryWakeIfNeeded()
            return
        }
    }

    func startObserversIfEnabledAndBound() async {
        guard await observerSyncAllowed() else { return }
        startObservers()
    }

    func synchronizeAll() async -> SynchronizationOutcome {
        beginSynchronization()
        defer { finishSynchronization() }
        var blocked = false
        for lane in SyncLane.allCases {
            guard !Task.isCancelled else { return .cancelled }
            switch await synchronizationActivationState() {
            case .enabled:
                break
            case .disabled:
                return .paused
            case .unavailable:
                blocked = true
                continue
            }
            switch await synchronizeLane(lane) {
            case .caughtUp:
                break
            case .blocked:
                blocked = true
            case .paused:
                return .paused
            case .cancelled:
                return .cancelled
            }
        }
        let outcome: SynchronizationOutcome = blocked ? .blocked : .completedAllLanes
        await reportScanStatus()
        return outcome
    }

    /// Publish unverified per-lane scan progress.
    ///
    /// Strictly a side channel: it is attempted only after synchronization has
    /// finished, it never touches an anchor, an outbox entry, or a batch, and
    /// every failure is swallowed. The server records it as a labelled client
    /// claim that can never raise a completeness statement.
    private func reportScanStatus() async {
        guard let credential = try? await credentialStore.load(),
              let state = try? await stateStore.load(),
              state.syncEnabled else { return }

        let lanes: [ScanStatusLane] = SyncLane.allCases.compactMap { lane in
            guard let progress = state.lanes[lane]?.importProgress else { return nil }

            return ScanStatusLane(
                lane: lane.rawValue,
                scanState: progress.catchUpComplete ? "caught_up" : "scanning",
                baselineAvailable: progress.baselineAvailable,
                discoveredRecordCount: progress.discoveredRecordCount,
                confirmedRecordCount: progress.serverConfirmedRecordCount,
                openRecordCount: progress.knownOpenRecordCount,
                resolvedWithoutConfirmationCount: progress.resolvedWithoutConfirmationRecordCount,
                catchUpComplete: progress.catchUpComplete
            )
        }

        guard !lanes.isEmpty else { return }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let report = ScanStatusReport(reportedAt: formatter.string(from: now()), lanes: lanes)

        guard report.contentFingerprint != lastScanReportFingerprint else { return }

        if await transport.submitScanStatus(
            report,
            installationID: state.installationID,
            credential: credential
        ) {
            lastScanReportFingerprint = report.contentFingerprint
        }
    }

    func flushPendingUploads() async {
        _ = await flushAllPendingUploads()
    }

    private func flushAllPendingUploads() async -> Bool {
        var madeCapacityProgress = false
        for lane in SyncLane.allCases {
            guard await isSyncEnabled() else { return madeCapacityProgress }
            madeCapacityProgress = await flush(lane, requiresActivation: true)
                || madeCapacityProgress
        }
        return madeCapacityProgress
    }

    func retryAcceptedSeriesCleanup() async {
        _ = await retryAcceptedSeriesCleanup(reportingOn: .heartRate)
    }

    func synchronize(_ lane: SyncLane) async {
        _ = await synchronizeLane(lane)
    }

    private func synchronizeLane(_ lane: SyncLane) async -> LaneSynchronizationOutcome {
        while true {
            switch await synchronizationActivationState() {
            case .enabled:
                break
            case .disabled:
                cancelRetryWake()
                return .paused
            case .unavailable:
                await armRetryWakeIfNeeded()
                return .blocked
            }
            guard !Task.isCancelled else {
                await armRetryWakeIfNeeded()
                return .cancelled
            }
            for _ in 0..<Self.maximumCapturePagesBeforeYield {
                switch await synchronizationActivationState() {
                case .enabled:
                    break
                case .disabled:
                    cancelRetryWake()
                    return .paused
                case .unavailable:
                    await armRetryWakeIfNeeded()
                    return .blocked
                }
                guard !Task.isCancelled else {
                    await armRetryWakeIfNeeded()
                    return .cancelled
                }

                let pending: PendingPage?
                do {
                    pending = try await loadFirstPending(in: lane)
                } catch {
                    await armRetryWakeIfNeeded()
                    return .blocked
                }
                if let pending {
                    guard pending.retryDisposition == nil else {
                        await armRetryWakeIfNeeded()
                        return .blocked
                    }
                    if let retryNotBefore = pending.retryNotBefore,
                       retryNotBefore > now() {
                        await armRetryWakeIfNeeded()
                        return .blocked
                    }

                    let progressGenerationBeforeFlush = capacityProgressGeneration
                    let flushProgress = await flush(lane, requiresActivation: true)
                    switch await synchronizationActivationState() {
                    case .enabled:
                        break
                    case .disabled:
                        cancelRetryWake()
                        return .paused
                    case .unavailable:
                        await armRetryWakeIfNeeded()
                        return .blocked
                    }
                    guard !Task.isCancelled else {
                        await armRetryWakeIfNeeded()
                        return .cancelled
                    }
                    let remainingPending: PendingPage?
                    do {
                        remainingPending = try await loadFirstPending(in: lane)
                    } catch {
                        await armRetryWakeIfNeeded()
                        return .blocked
                    }
                    if remainingPending == nil {
                        continue
                    }
                    if flushProgress
                        || capacityProgressGeneration != progressGenerationBeforeFlush {
                        continue
                    }
                    await armRetryWakeIfNeeded()
                    return .blocked
                }

                let capacityGenerationBeforeCapture = capacityProgressGeneration
                let outcome = await capture(lane, requiresActivation: true)
                switch outcome {
                case .staged, .locallyResolved, .superseded:
                    continue
                case .caughtUp:
                    await armRetryWakeIfNeeded()
                    return .caughtUp
                case .blocked where Self.isCapacityBlocked(outcome):
                    let flushProgress = await flushAllPendingUploads()
                    if flushProgress
                        || capacityProgressGeneration != capacityGenerationBeforeCapture {
                        continue
                    }
                    await armRetryWakeIfNeeded()
                    return .blocked
                case .noChanges, .blocked:
                    await armRetryWakeIfNeeded()
                    return .blocked
                }
            }
            await Task.yield()
        }
    }

    func capture(_ lane: SyncLane) async -> CaptureOutcome {
        await capture(lane, requiresActivation: false)
    }

    private func capture(
        _ lane: SyncLane,
        requiresActivation: Bool
    ) async -> CaptureOutcome {
        let outcome = await captureAndPersist(lane, requiresActivation: requiresActivation)
        switch outcome {
        case .staged, .locallyResolved:
            durableWorkProgressReporter.reportDurableWorkCompleted()
        case .caughtUp, .noChanges, .superseded, .blocked:
            break
        }
        signalProgress()
        return outcome
    }

    private func captureAndPersist(
        _ lane: SyncLane,
        requiresActivation: Bool
    ) async -> CaptureOutcome {
        guard !configurationResetInProgress else {
            return .blocked(code: "configuration_reset_in_progress")
        }
        activeCaptureCount += 1
        defer { captureFinished() }
        let activationAtStart = activationGeneration
        do {
            let snapshot = try await stateStore.load()
            guard !configurationResetInProgress else {
                return .blocked(code: "configuration_reset_in_progress")
            }
            guard !requiresActivation || (
                snapshot.syncEnabled && activationAtStart == activationGeneration
            ) else { return .noChanges }
            if requiresActivation {
                guard let credential = try await credentialStore.load(),
                      snapshot.destinationID == credential.destinationID else {
                    return await recordCaptureError(lane, code: "destination_binding_mismatch")
                }
                guard activationAtStart == activationGeneration else { return .noChanges }
            }
            let snapshotLane = snapshot.lanes[lane] ?? .empty
            guard snapshotLane.outbox.count < Self.maximumOutboxBatchesPerLane else {
                return await recordCaptureError(lane, code: "outbox_capacity_reached")
            }
            let requestedAnchor = snapshotLane.capturedAnchor

            if snapshotLane.importProgress == nil
                || snapshotLane.importProgress?.catchUpComplete == true {
                try await stateStore.update { state in
                    guard !requiresActivation || state.syncEnabled else {
                        throw SyncEngineError.stateChanged
                    }
                    var laneState = state.lanes[lane] ?? .empty
                    guard laneState.capturedAnchor == requestedAnchor else {
                        throw SyncEngineError.stateChanged
                    }
                    Self.ensureImportProgress(&laneState)
                    laneState.importProgress?.catchUpComplete = false
                    state.lanes[lane] = laneState
                }
            }

            let page = try await healthData.readPage(
                lane: lane,
                after: requestedAnchor,
                revisions: snapshot.serverRevisions
            )
            guard !configurationResetInProgress else {
                return .blocked(code: "configuration_reset_in_progress")
            }
            guard !requiresActivation || activationAtStart == activationGeneration else {
                return .noChanges
            }
            guard page.healthKitChangeCount > 0 else {
                try await stateStore.update { state in
                    guard !requiresActivation || state.syncEnabled else {
                        throw SyncEngineError.stateChanged
                    }
                    var laneState = state.lanes[lane] ?? .empty
                    guard laneState.capturedAnchor == requestedAnchor else {
                        throw SyncEngineError.stateChanged
                    }
                    Self.ensureImportProgress(&laneState)
                    laneState.importProgress?.catchUpComplete = true
                    laneState.lastErrorCode = nil
                    state.lanes[lane] = laneState
                }
                durableWorkProgressReporter.reportDurableWorkCompleted()
                return .caughtUp
            }

            let records = page.records.filter { record in
                if case .deleted = record { return true }
                return !snapshot.terminalObjects.contains(record.identity.storageKey)
            }
            try validateUnique(records)
            let deletedQuantityUUIDs = Set(records.compactMap { record -> UUID? in
                guard case .deleted(let deleted) = record,
                      deleted.objectKind == .quantity else { return nil }
                return deleted.uuid
            })

            if records.isEmpty {
                try await stateStore.update { state in
                    guard !requiresActivation || state.syncEnabled else {
                        throw SyncEngineError.stateChanged
                    }
                    var laneState = state.lanes[lane] ?? .empty
                    guard laneState.capturedAnchor == requestedAnchor else {
                        throw SyncEngineError.stateChanged
                    }
                    Self.ensureImportProgress(&laneState)
                    laneState.importProgress?.catchUpComplete = false
                    laneState.capturedAnchor = page.candidateAnchor
                    if laneState.outbox.isEmpty {
                        laneState.acknowledgedAnchor = page.candidateAnchor
                    }
                    laneState.lastErrorCode = nil
                    state.lanes[lane] = laneState
                }
                return .locallyResolved
            }

            let batches = try makeBatches(records: records)
            let progressRecordCount = Self.importRecordCount(in: records)
            let pageID = makeUUID()
            let stagedAt = now()
            try await stateStore.update { state in
                guard !requiresActivation || state.syncEnabled else {
                    throw SyncEngineError.stateChanged
                }
                var laneState = state.lanes[lane] ?? .empty
                guard laneState.capturedAnchor == requestedAnchor else {
                    throw SyncEngineError.stateChanged
                }
                Self.ensureImportProgress(&laneState)
                guard laneState.outbox.count + batches.count <= Self.maximumOutboxBatchesPerLane else {
                    throw SyncEngineError.outboxCapacityReached
                }
                for (index, batch) in batches.enumerated() {
                    laneState.outbox.append(PendingPage(
                        pageID: pageID,
                        partIndex: index,
                        partCount: batches.count,
                        batch: batch,
                        candidateAnchor: page.candidateAnchor,
                        attemptCount: 0,
                        stagedAt: stagedAt,
                        retryNotBefore: nil,
                        lastErrorCode: nil,
                        serverAcceptanceRecorded: false
                    ))
                }
                var candidateLanes = state.lanes
                candidateLanes[lane] = laneState
                guard try Self.encodedOutboxBytes(candidateLanes) <= maximumPersistedOutboxBytes else {
                    throw SyncEngineError.outboxByteCapacityReached
                }
                laneState.importProgress?.discoveredRecordCount += progressRecordCount
                laneState.importProgress?.knownOpenRecordCount += progressRecordCount
                laneState.importProgress?.catchUpComplete = false
                laneState.capturedAnchor = page.candidateAnchor
                laneState.lastErrorCode = nil
                state.lanes[lane] = laneState
                let pendingSeriesUUIDs = Self.pendingSeriesUUIDs(in: state)
                for sampleUUID in deletedQuantityUUIDs
                where !pendingSeriesUUIDs.contains(sampleUUID) {
                    state.pendingSeriesCleanup.insert(SeriesCleanupReference(
                        sampleUUID: sampleUUID,
                        expectedPointCount: nil
                    ))
                }
            }
            if !deletedQuantityUUIDs.isEmpty {
                _ = await retryAcceptedSeriesCleanup(reportingOn: lane)
            }
            return .staged(recordCount: records.count, batchCount: batches.count)
        } catch let error as HealthReadError {
            return await recordCaptureError(lane, code: healthErrorCode(error))
        } catch SyncEngineError.stateChanged {
            return .superseded
        } catch SyncEngineError.outboxCapacityReached {
            return await recordCaptureError(lane, code: "outbox_capacity_reached")
        } catch SyncEngineError.outboxByteCapacityReached {
            return await recordCaptureError(lane, code: "outbox_byte_capacity_reached")
        } catch SyncEngineError.recordExceedsTransportLimit {
            return await recordCaptureError(lane, code: "record_exceeds_transport_limit")
        } catch {
            return await recordCaptureError(lane, code: "capture_failed")
        }
    }

    private func waitForCapturesToDrain() async {
        guard activeCaptureCount > 0 else { return }
        await withCheckedContinuation { continuation in
            captureDrainWaiters.append(continuation)
        }
    }

    private func captureFinished() {
        precondition(activeCaptureCount > 0)
        activeCaptureCount -= 1
        guard activeCaptureCount == 0 else { return }
        let waiters = captureDrainWaiters
        captureDrainWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func waitForFlushCompletion(_ lane: SyncLane) async {
        guard activeFlushLanes.contains(lane) else { return }
        await withCheckedContinuation { continuation in
            flushCompletionWaiters[lane, default: []].append(continuation)
        }
    }

    private func flushFinished(_ lane: SyncLane) {
        precondition(activeFlushLanes.remove(lane) != nil)
        let waiters = flushCompletionWaiters.removeValue(forKey: lane) ?? []
        waiters.forEach { $0.resume() }
    }

    private func recordCapacityProgress() {
        capacityProgressGeneration &+= 1
    }

    func flush(_ lane: SyncLane) async {
        _ = await flush(lane, requiresActivation: false)
    }

    private func flush(_ lane: SyncLane, requiresActivation: Bool) async -> Bool {
        let progressGenerationAtStart = capacityProgressGeneration
        while activeFlushLanes.contains(lane) {
            await waitForFlushCompletion(lane)
            if requiresActivation, !(await isSyncEnabled()) {
                return capacityProgressGeneration != progressGenerationAtStart
            }
        }
        activeFlushLanes.insert(lane)
        defer { flushFinished(lane) }
        var madeCapacityProgress = await retryAcceptedSeriesCleanup(reportingOn: lane)
        for _ in 0..<Self.maximumFlushSteps {
            do {
                let activationAtStart = activationGeneration
                let credentialAtStart = credentialGeneration
                let snapshot = try await stateStore.load()
                guard !requiresActivation || (
                    snapshot.syncEnabled && activationAtStart == activationGeneration
                ) else { return madeCapacityProgress }
                guard let pending = snapshot.lanes[lane]?.outbox.first else {
                    return madeCapacityProgress
                }
                guard pending.retryDisposition == nil else { return madeCapacityProgress }
                if let retryNotBefore = pending.retryNotBefore, retryNotBefore > now() {
                    return madeCapacityProgress
                }
                guard let credential = try await credentialStore.load() else {
                    try await stateStore.update { state in
                        var laneState = state.lanes[lane] ?? .empty
                        guard laneState.outbox.first == pending else {
                            throw SyncEngineError.stateChanged
                        }
                        laneState.lastErrorCode = "configuration_missing"
                        state.lanes[lane] = laneState
                    }
                    return madeCapacityProgress
                }
                guard snapshot.destinationID == credential.destinationID else {
                    try await stateStore.update { state in
                        var laneState = state.lanes[lane] ?? .empty
                        guard laneState.outbox.first == pending else {
                            throw SyncEngineError.stateChanged
                        }
                        laneState.lastErrorCode = "destination_binding_mismatch"
                        state.lanes[lane] = laneState
                    }
                    return madeCapacityProgress
                }
                if requiresActivation {
                    guard activationAtStart == activationGeneration else {
                        return madeCapacityProgress
                    }
                    let latest = try await stateStore.load()
                    guard latest.syncEnabled,
                          activationAtStart == activationGeneration,
                          latest.lanes[lane]?.outbox.first == pending else {
                        return madeCapacityProgress
                    }
                }
                guard credentialAtStart == credentialGeneration else { continue }

                let result: SubmissionResult
                if let unpersisted = unpersistedSubmissionResults[lane],
                   unpersisted.pending == pending {
                    // The server result is already known, but its local commit
                    // previously failed. Replay only the idempotent local state
                    // transition; never resend sensitive payload in a tight loop.
                    result = unpersisted.result
                } else {
                    unpersistedSubmissionResults.removeValue(forKey: lane)
                    guard activeSubmissionContinuations[lane] == nil else {
                        return madeCapacityProgress
                    }
                    let continuation = SubmissionContinuation()
                    activeSubmissionContinuations[lane] = continuation

                    result = await transport.submit(
                        batch: pending.batch,
                        installationID: snapshot.installationID,
                        credential: credential,
                        continuation: continuation
                    )
                    if activeSubmissionContinuations[lane] === continuation {
                        activeSubmissionContinuations.removeValue(forKey: lane)
                    }
                    switch result {
                    case .accepted, .deferred, .tombstoned:
                        unpersistedSubmissionResults[lane] = UnpersistedSubmissionResult(
                            pending: pending,
                            result: result
                        )
                    case .cancelled, .stale, .retryable, .unauthorized, .permanent:
                        break
                    }
                }

                switch result {
                case .cancelled:
                    unpersistedSubmissionResults.removeValue(forKey: lane)
                    return madeCapacityProgress

                case .accepted(let receipt):
                    let completedAt = now()
                    let cleanupReferences = Self.seriesCleanupReferences(in: pending.batch)
                    try await stateStore.update { state in
                        var laneState = state.lanes[lane] ?? .empty
                        guard laneState.outbox.first == pending else {
                            throw SyncEngineError.stateChanged
                        }
                        Self.recordServerConfirmation(for: pending, in: &laneState)
                        Self.apply(receipt: receipt, batch: pending.batch, state: &state)
                        state.pendingSeriesCleanup.formUnion(cleanupReferences)
                        Self.completeFirstPending(&laneState, pending: pending)
                        laneState.lastSuccessfulUploadAt = completedAt
                        laneState.lastErrorCode = nil
                        state.lanes[lane] = laneState
                    }
                    unpersistedSubmissionResults.removeValue(forKey: lane)
                    await recordServerAcceptance(pending.batch)
                    madeCapacityProgress = true
                    recordCapacityProgress()
                    madeCapacityProgress = await retryAcceptedSeriesCleanup(reportingOn: lane)
                        || madeCapacityProgress

                case .deferred(let receipt, let retryAfter):
                    var retry = pending
                    scheduleRetry(&retry, code: "projection_queue_deferred", retryAfter: retryAfter)
                    retry.serverAcceptanceRecorded = true
                    let scheduledRetry = retry
                    try await stateStore.update { state in
                        var laneState = state.lanes[lane] ?? .empty
                        guard laneState.outbox.first == pending else {
                            throw SyncEngineError.stateChanged
                        }
                        Self.recordServerConfirmation(for: pending, in: &laneState)
                        Self.apply(receipt: receipt, batch: pending.batch, state: &state)
                        laneState.outbox[0] = scheduledRetry
                        laneState.lastErrorCode = scheduledRetry.lastErrorCode
                        state.lanes[lane] = laneState
                    }
                    unpersistedSubmissionResults.removeValue(forKey: lane)
                    await recordServerAcceptance(pending.batch)
                    return madeCapacityProgress

                case .stale(let hints):
                    do {
                        var refreshed = pending
                        var missingHints: [RevisionHint] = []
                        var conflictHints: [RevisionHint] = []
                        for hint in hints {
                            guard let expected = hint.expectedBaseRevision else { continue }
                            let current = refreshed.batch.records[hint.ordinal]
                            do {
                                let reread = try await healthData.refreshComposite(
                                    current,
                                    baseRevision: expected
                                )
                                refreshed.batch.records[hint.ordinal] = reread
                                if Self.sameCompositeContentIgnoringRevision(current, reread) {
                                    conflictHints.append(hint)
                                }
                            } catch HealthReadError.objectNotFound {
                                missingHints.append(hint)
                            }
                        }
                        if !conflictHints.isEmpty {
                            try await persistCompositeConflict(
                                lane: lane,
                                pending: pending,
                                replacement: refreshed,
                                hints: conflictHints
                            )
                            unpersistedSubmissionResults.removeValue(forKey: lane)
                            return madeCapacityProgress
                        }
                        if !missingHints.isEmpty {
                            let resolved = try await removeStaleCompositeIfExplicitlyDeleted(
                                lane: lane,
                                pending: pending,
                                replacement: refreshed,
                                hints: missingHints
                            )
                            if !resolved {
                                try await persistRetry(
                                    lane: lane,
                                    pending: pending,
                                    code: "composite_reread_failed"
                                )
                                unpersistedSubmissionResults.removeValue(forKey: lane)
                                return madeCapacityProgress
                            }
                            unpersistedSubmissionResults.removeValue(forKey: lane)
                            madeCapacityProgress = true
                            recordCapacityProgress()
                            continue
                        }
                        refreshed.retryNotBefore = nil
                        refreshed.lastErrorCode = nil
                        refreshed.retryDisposition = nil
                        let refreshedPending = refreshed
                        try await stateStore.update { state in
                            var laneState = state.lanes[lane] ?? .empty
                            guard laneState.outbox.first == pending else {
                                throw SyncEngineError.stateChanged
                            }
                            laneState.outbox[0] = refreshedPending
                            laneState.lastErrorCode = nil
                            state.lanes[lane] = laneState
                        }
                        unpersistedSubmissionResults.removeValue(forKey: lane)
                    } catch HealthReadError.unsupportedComposite {
                        try await persistPermanent(
                            lane: lane,
                            pending: pending,
                            code: "unsupported_composite_refresh"
                        )
                        unpersistedSubmissionResults.removeValue(forKey: lane)
                        return madeCapacityProgress
                    } catch {
                        try await persistRetry(
                            lane: lane,
                            pending: pending,
                            code: "composite_reread_failed"
                        )
                        unpersistedSubmissionResults.removeValue(forKey: lane)
                        return madeCapacityProgress
                    }

                case .tombstoned(let hints):
                    var terminalEvidenceBatch = pending.batch
                    terminalEvidenceBatch.records = hints.map {
                        pending.batch.records[$0.ordinal]
                    }
                    let cleanupReferences = Self.seriesCleanupReferences(in: terminalEvidenceBatch)
                    try await stateStore.update { state in
                        var laneState = state.lanes[lane] ?? .empty
                        guard laneState.outbox.first == pending else {
                            throw SyncEngineError.stateChanged
                        }
                        var terminalPending = pending
                        let ordinals = hints.map(\.ordinal).sorted(by: >)
                        Self.recordResolutionWithoutConfirmation(
                            of: ordinals.map { pending.batch.records[$0] },
                            from: pending,
                            in: &laneState
                        )
                        for ordinal in ordinals {
                            let identity = terminalPending.batch.records[ordinal].identity
                            if Self.requiresRevisionTracking(identity.kind) {
                                state.terminalObjects.insert(identity.storageKey)
                            }
                            state.serverRevisions.removeValue(forKey: identity.storageKey)
                            terminalPending.batch.records.remove(at: ordinal)
                        }
                        if terminalPending.batch.records.isEmpty {
                            Self.completeFirstPending(&laneState, pending: terminalPending)
                        } else {
                            terminalPending.retryNotBefore = nil
                            terminalPending.lastErrorCode = nil
                            terminalPending.retryDisposition = nil
                            laneState.outbox[0] = terminalPending
                        }
                        state.pendingSeriesCleanup.formUnion(cleanupReferences)
                        laneState.lastErrorCode = nil
                        state.lanes[lane] = laneState
                    }
                    unpersistedSubmissionResults.removeValue(forKey: lane)
                    durableWorkProgressReporter.reportDurableWorkCompleted()
                    madeCapacityProgress = true
                    recordCapacityProgress()
                    madeCapacityProgress = await retryAcceptedSeriesCleanup(reportingOn: lane)
                        || madeCapacityProgress

                case .retryable(let code, let retryAfter):
                    try await persistRetry(
                        lane: lane,
                        pending: pending,
                        code: code,
                        retryAfter: retryAfter
                    )
                    unpersistedSubmissionResults.removeValue(forKey: lane)
                    return madeCapacityProgress

                case .unauthorized:
                    if credentialAtStart != credentialGeneration {
                        unpersistedSubmissionResults.removeValue(forKey: lane)
                        continue
                    } else {
                        try await persistRetry(
                            lane: lane,
                            pending: pending,
                            code: "authentication_failed"
                        )
                        unpersistedSubmissionResults.removeValue(forKey: lane)
                        return madeCapacityProgress
                    }

                case .permanent(let code):
                    try await persistPermanent(lane: lane, pending: pending, code: code)
                    unpersistedSubmissionResults.removeValue(forKey: lane)
                    return madeCapacityProgress
                }
            } catch SyncEngineError.stateChanged {
                continue
            } catch {
                if let unpersisted = unpersistedSubmissionResults[lane] {
                    armLocalCommitReplayIfNeeded(
                        lane: lane,
                        pending: unpersisted.pending
                    )
                }
                return madeCapacityProgress
            }
        }
        return madeCapacityProgress
    }

    func progressSnapshot() async -> SyncProgressSnapshot {
        guard let state = try? await stateStore.load() else {
            return SyncProgressSnapshot(
                status: unavailableStatusSnapshot(),
                compositeConflictPrompt: nil
            )
        }
        return SyncProgressSnapshot(
            status: statusSnapshot(from: state),
            compositeConflictPrompt: Self.compositeConflictPrompt(in: state)
        )
    }

    func status() async -> SyncStatusSnapshot {
        await progressSnapshot().status
    }

    private func unavailableStatusSnapshot() -> SyncStatusSnapshot {
        SyncStatusSnapshot(
            pendingBatchCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: ["state_unavailable"],
            isSynchronizing: activeSynchronizationCount > 0,
            acceptedBatchCountSinceLaunch: acceptedBatchCountSinceLaunch,
            acceptedRecordCountSinceLaunch: acceptedRecordCountSinceLaunch
        )
    }

    private func armLocalCommitReplayIfNeeded(
        lane: SyncLane,
        pending: PendingPage
    ) {
        let descriptor = LocalCommitReplayDescriptor(
            lane: lane,
            batchID: pending.batch.batchID,
            activationGeneration: activationGeneration
        )
        attemptedLocalCommitReplays = attemptedLocalCommitReplays.filter {
            $0.lane != lane || $0.batchID == descriptor.batchID
        }
        guard !attemptedLocalCommitReplays.contains(descriptor),
              localCommitReplayTasks[descriptor] == nil else { return }
        attemptedLocalCommitReplays.insert(descriptor)
        let sleep = retrySleep
        localCommitReplayTasks[descriptor] = Task { [weak self] in
            do {
                try await sleep(Self.minimumDueRetryRearmDelay)
            } catch {
                return
            }
            await self?.localCommitReplayFired(descriptor)
        }
    }

    private func localCommitReplayFired(_ descriptor: LocalCommitReplayDescriptor) async {
        localCommitReplayTasks.removeValue(forKey: descriptor)
        guard activationGeneration == descriptor.activationGeneration,
              let cached = unpersistedSubmissionResults[descriptor.lane],
              cached.pending.batch.batchID == descriptor.batchID,
              let state = try? await stateStore.load(),
              state.syncEnabled,
              state.lanes[descriptor.lane]?.outbox.first == cached.pending else { return }
        await synchronize(descriptor.lane)
    }

    private func cancelLocalCommitReplays() {
        localCommitReplayTasks.values.forEach { $0.cancel() }
        localCommitReplayTasks.removeAll()
        attemptedLocalCommitReplays.removeAll()
    }

    private func statusSnapshot(from state: CompanionState) -> SyncStatusSnapshot {
        let lanes = SyncLane.allCases.map { state.lanes[$0] ?? .empty }
        let progress = SyncLane.allCases.map { state.lanes[$0]?.importProgress }
        return SyncStatusSnapshot(
            pendingBatchCount: lanes.reduce(0) { $0 + $1.outbox.count },
            pendingRecordCount: lanes.reduce(0) { count, lane in
                count + lane.outbox.reduce(0) { pendingCount, pending in
                    pendingCount + Self.importRecordCount(in: pending.batch.records)
                }
            },
            quarantinedBatchCount: lanes.reduce(0) { count, lane in
                count + lane.outbox.count { $0.retryDisposition != nil }
            },
            compositeConflictBatchCount: lanes.reduce(0) { count, lane in
                count + lane.outbox.count { $0.retryDisposition == "composite_conflict" }
            },
            lastSuccessfulUploadAt: lanes.compactMap(\.lastSuccessfulUploadAt).max(),
            errorCodes: Array(Set(
                lanes.compactMap(\.lastErrorCode) + [state.seriesCleanupErrorCode].compactMap { $0 }
            )).sorted(),
            isSynchronizing: activeSynchronizationCount > 0,
            acceptedBatchCountSinceLaunch: acceptedBatchCountSinceLaunch,
            acceptedRecordCountSinceLaunch: acceptedRecordCountSinceLaunch,
            importProgressBaselineAvailable: progress.allSatisfy {
                $0?.baselineAvailable == true
            },
            importCatchUpComplete: progress.allSatisfy {
                $0?.catchUpComplete == true
            },
            discoveredRecordCount: progress.compactMap { $0?.discoveredRecordCount }.reduce(0, +),
            serverConfirmedRecordCount: progress.compactMap {
                $0?.serverConfirmedRecordCount
            }.reduce(0, +),
            knownOpenRecordCount: progress.compactMap {
                $0?.knownOpenRecordCount
            }.reduce(0, +),
            resolvedWithoutConfirmationRecordCount: progress.compactMap {
                $0?.resolvedWithoutConfirmationRecordCount
            }.reduce(0, +),
            importOpportunityCompletedUnitCount: progress.reduce(0) { count, laneProgress in
                guard let laneProgress else { return count }
                if laneProgress.catchUpComplete { return count + 2 }
                if laneProgress.discoveredRecordCount > 0 { return count + 1 }
                return count
            },
            importOpportunityTotalUnitCount: SyncLane.allCases.count * 2
        )
    }

    func setProgressObserver(_ observer: (@Sendable () -> Void)?) {
        progressObserver = observer
        signalProgress()
    }

    func isSyncEnabled() async -> Bool {
        (try? await stateStore.load().syncEnabled) ?? false
    }

    private func synchronizationActivationState() async -> SynchronizationActivationState {
        do {
            return try await stateStore.load().syncEnabled ? .enabled : .disabled
        } catch {
            return .unavailable
        }
    }

    func hasDestinationBinding() async -> Bool {
        (try? await stateStore.load().destinationID) != nil
    }

    func hasLocalSyncState() async -> Bool {
        guard let state = try? await stateStore.load() else { return false }
        return state.destinationID != nil || !state.isDestinationPristine
    }

    private func observerSyncAllowed() async -> Bool {
        guard (try? await configurationIsBound()) == true else { return false }
        return (try? await stateStore.load().syncEnabled) == true
    }

    private func firstPending(in lane: SyncLane) async -> PendingPage? {
        try? await stateStore.load().lanes[lane]?.outbox.first
    }

    private func loadFirstPending(in lane: SyncLane) async throws -> PendingPage? {
        try await stateStore.load().lanes[lane]?.outbox.first
    }

    private func armRetryWakeIfNeeded() async {
        // A transient read failure cannot invalidate an already validated wake.
        guard let state = try? await stateStore.load() else { return }
        guard state.syncEnabled else {
            cancelRetryWake()
            return
        }
        let candidates = SyncLane.allCases.compactMap { lane -> RetryWakeDescriptor? in
            guard let pending = state.lanes[lane]?.outbox.first,
                  unpersistedSubmissionResults[lane]?.pending != pending,
                  pending.retryDisposition == nil,
                  pending.lastErrorCode != "authentication_failed",
                  let deadline = pending.retryNotBefore else { return nil }
            return RetryWakeDescriptor(
                lane: lane,
                batchID: pending.batch.batchID,
                deadline: deadline,
                activationGeneration: activationGeneration
            )
        }
        let currentCandidates = Set(candidates)
        rearmedUnchangedDueRetryWakes.formIntersection(currentCandidates)
        exhaustedRetryWakes.formIntersection(currentCandidates)
        if let lastFiredRetryWake,
           lastFiredRetryWake.deadline <= now(),
           currentCandidates.contains(lastFiredRetryWake),
           rearmedUnchangedDueRetryWakes.contains(lastFiredRetryWake) {
            exhaustedRetryWakes.insert(lastFiredRetryWake)
        }
        let eligibleCandidates = candidates.filter { !exhaustedRetryWakes.contains($0) }
        guard let descriptor = eligibleCandidates.min(by: {
            if $0.deadline == $1.deadline { return $0.lane.rawValue < $1.lane.rawValue }
            return $0.deadline < $1.deadline
        }) else {
            if candidates.isEmpty {
                cancelRetryWake()
            } else {
                stopRetryWakeTaskPreservingExhaustion()
            }
            return
        }
        let isUnchangedDueRetry = lastFiredRetryWake == descriptor
            && descriptor.deadline <= now()
        guard retryWakeDescriptor != descriptor || retryWakeTask == nil else { return }

        retryWakeToken &+= 1
        let token = retryWakeToken
        retryWakeTask?.cancel()
        retryWakeDescriptor = descriptor
        let delay: TimeInterval
        if isUnchangedDueRetry {
            rearmedUnchangedDueRetryWakes.insert(descriptor)
            delay = Self.minimumDueRetryRearmDelay
        } else {
            delay = max(0, descriptor.deadline.timeIntervalSince(now()))
        }
        let sleep = retrySleep
        retryWakeTask = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            await self?.retryWakeFired(token: token, descriptor: descriptor)
        }
    }

    private func retryWakeFired(token: UInt64, descriptor: RetryWakeDescriptor) async {
        guard retryWakeToken == token, retryWakeDescriptor == descriptor else { return }
        retryWakeTask = nil
        retryWakeDescriptor = nil
        guard activationGeneration == descriptor.activationGeneration,
              let state = try? await stateStore.load(),
              state.syncEnabled,
              activationGeneration == descriptor.activationGeneration,
              let pending = state.lanes[descriptor.lane]?.outbox.first,
              pending.batch.batchID == descriptor.batchID,
              pending.retryDisposition == nil,
              pending.lastErrorCode != "authentication_failed",
              pending.retryNotBefore == descriptor.deadline else {
            await armRetryWakeIfNeeded()
            return
        }
        guard descriptor.deadline <= now() else {
            await armRetryWakeIfNeeded()
            return
        }
        lastFiredRetryWake = descriptor
        await synchronize(descriptor.lane)
    }

    private func stopRetryWakeTaskPreservingExhaustion() {
        retryWakeToken &+= 1
        retryWakeTask?.cancel()
        retryWakeTask = nil
        retryWakeDescriptor = nil
    }

    private func cancelRetryWake() {
        stopRetryWakeTaskPreservingExhaustion()
        lastFiredRetryWake = nil
        rearmedUnchangedDueRetryWakes.removeAll()
        exhaustedRetryWakes.removeAll()
    }

    private func beginSynchronization() {
        activeSynchronizationCount += 1
        signalProgress()
    }

    private func finishSynchronization() {
        precondition(activeSynchronizationCount > 0)
        activeSynchronizationCount -= 1
        signalProgress()
    }

    private func signalProgress() {
        progressObserver?()
    }

    private func recordServerAcceptance(_ batch: AppleHealthBatch) async {
        guard acceptedBatchIDsSinceLaunch.insert(batch.batchID).inserted else { return }
        acceptedBatchCountSinceLaunch += 1
        acceptedRecordCountSinceLaunch += Self.importRecordCount(in: batch.records)
        durableWorkProgressReporter.reportDurableWorkCompleted()
        signalProgress()
    }

    private func configurationIsBound() async throws -> Bool {
        let state = try await stateStore.load()
        guard let credential = try await credentialStore.load() else { return false }
        return state.destinationID == credential.destinationID
    }

    private func removeStaleCompositeIfExplicitlyDeleted(
        lane: SyncLane,
        pending: PendingPage,
        replacement: PendingPage,
        hints: [RevisionHint]
    ) async throws -> Bool {
        do {
            try await stateStore.update { state in
                var laneState = state.lanes[lane] ?? .empty
                guard laneState.outbox.first == pending else {
                    throw SyncEngineError.stateChanged
                }
                let identities = hints.map { pending.batch.records[$0.ordinal].identity }
                let laterDeletions = Set(laneState.outbox.dropFirst().flatMap { page in
                    page.batch.records.compactMap { record -> RecordIdentity? in
                        if case .deleted = record { return record.identity }
                        return nil
                    }
                })
                guard identities.allSatisfy(laterDeletions.contains) else {
                    throw SyncEngineError.explicitDeletionMissing
                }

                var reduced = replacement
                Self.recordResolutionWithoutConfirmation(
                    of: hints.map { pending.batch.records[$0.ordinal] },
                    from: pending,
                    in: &laneState
                )
                for ordinal in hints.map(\.ordinal).sorted(by: >) {
                    reduced.batch.records.remove(at: ordinal)
                }
                if reduced.batch.records.isEmpty {
                    Self.completeFirstPending(&laneState, pending: reduced)
                } else {
                    reduced.retryNotBefore = nil
                    reduced.lastErrorCode = nil
                    reduced.retryDisposition = nil
                    laneState.outbox[0] = reduced
                }
                laneState.lastErrorCode = nil
                state.lanes[lane] = laneState
            }
            return true
        } catch SyncEngineError.explicitDeletionMissing {
            return false
        }
    }

    private func persistRetry(
        lane: SyncLane,
        pending: PendingPage,
        code: String,
        retryAfter: Date? = nil
    ) async throws {
        var retry = pending
        scheduleRetry(&retry, code: code, retryAfter: retryAfter)
        let scheduledRetry = retry
        try await stateStore.update { state in
            var laneState = state.lanes[lane] ?? .empty
            guard laneState.outbox.first == pending else {
                throw SyncEngineError.stateChanged
            }
            laneState.outbox[0] = scheduledRetry
            laneState.lastErrorCode = scheduledRetry.lastErrorCode
            state.lanes[lane] = laneState
        }
    }

    private func retryAcceptedSeriesCleanup(reportingOn _: SyncLane) async -> Bool {
        let progressGenerationAtStart = capacityProgressGeneration
        if seriesCleanupInProgress {
            await withCheckedContinuation { continuation in
                seriesCleanupWaiters.append(continuation)
            }
            return capacityProgressGeneration != progressGenerationAtStart
        }
        seriesCleanupInProgress = true
        defer {
            seriesCleanupInProgress = false
            let waiters = seriesCleanupWaiters
            seriesCleanupWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }
        var madeCapacityProgress = false

        while let snapshot = try? await stateStore.load() {
            guard !snapshot.pendingSeriesCleanup.isEmpty else {
                if snapshot.seriesCleanupErrorCode != nil {
                    try? await stateStore.update { state in
                        state.seriesCleanupErrorCode = nil
                    }
                }
                return madeCapacityProgress
            }

            let failures = await transport.releaseAcceptedSeriesEvidence(
                snapshot.pendingSeriesCleanup
            )
            let successes = snapshot.pendingSeriesCleanup.subtracting(failures)
            if !successes.isEmpty {
                madeCapacityProgress = true
                recordCapacityProgress()
            }
            do {
                try await stateStore.update { state in
                    state.pendingSeriesCleanup.subtract(successes)
                    let currentFailures = failures.intersection(state.pendingSeriesCleanup)
                    if currentFailures.isEmpty {
                        if state.pendingSeriesCleanup.isEmpty {
                            state.seriesCleanupErrorCode = nil
                        }
                    } else {
                        state.seriesCleanupErrorCode = "series_spool_cleanup_failed"
                    }
                }
            } catch {
                return madeCapacityProgress
            }
            if !failures.isEmpty { return madeCapacityProgress }
        }
        return madeCapacityProgress
    }

    private func persistPermanent(
        lane: SyncLane,
        pending: PendingPage,
        code: String
    ) async throws {
        var blocked = pending
        blocked.lastErrorCode = code
        blocked.retryNotBefore = nil
        blocked.retryDisposition = "permanent"
        let blockedPending = blocked
        try await stateStore.update { state in
            var laneState = state.lanes[lane] ?? .empty
            guard laneState.outbox.first == pending else {
                throw SyncEngineError.stateChanged
            }
            laneState.outbox[0] = blockedPending
            laneState.lastErrorCode = code
            state.lanes[lane] = laneState
        }
    }

    private func persistCompositeConflict(
        lane: SyncLane,
        pending: PendingPage,
        replacement: PendingPage,
        hints: [RevisionHint]
    ) async throws {
        var blocked = replacement
        blocked.lastErrorCode = "composite_conflict_requires_resolution"
        blocked.retryNotBefore = nil
        blocked.retryDisposition = "composite_conflict"
        blocked.conflictHints = hints
        blocked.conflictConfirmationToken = makeUUID()
        blocked.conflictDetectedAt = now()
        blocked.conflictResolutionConfirmedAt = nil
        let blockedPending = blocked
        try await stateStore.update { state in
            var laneState = state.lanes[lane] ?? .empty
            guard laneState.outbox.first == pending else {
                throw SyncEngineError.stateChanged
            }
            laneState.outbox[0] = blockedPending
            laneState.lastErrorCode = blockedPending.lastErrorCode
            state.lanes[lane] = laneState
        }
    }

    private static func completeFirstPending(_ laneState: inout LaneState, pending: PendingPage) {
        laneState.outbox.removeFirst()
        if laneState.outbox.isEmpty {
            laneState.acknowledgedAnchor = laneState.capturedAnchor ?? pending.candidateAnchor
        }
    }

    private static func ensureImportProgress(_ laneState: inout LaneState) {
        guard laneState.importProgress == nil else { return }
        let discovered = laneState.outbox.reduce(0) {
            $0 + importRecordCount(in: $1.batch.records)
        }
        let confirmed = laneState.outbox.reduce(0) { count, pending in
            guard serverAcceptanceWasRecorded(for: pending) else { return count }
            return count + importRecordCount(in: pending.batch.records)
        }
        laneState.importProgress = .unavailableBaseline(
            discoveredRecordCount: discovered,
            serverConfirmedRecordCount: confirmed,
            knownOpenRecordCount: discovered - confirmed
        )
        // The reconstructed baseline already owns every legacy outbox record.
        // Normalize their absent marker now so later batches are not counted as
        // newly discovered a second time when the same queue drains.
        for index in laneState.outbox.indices
        where laneState.outbox[index].serverAcceptanceRecorded == nil {
            laneState.outbox[index].serverAcceptanceRecorded =
                serverAcceptanceWasRecorded(for: laneState.outbox[index])
        }
    }

    private static func recordServerConfirmation(
        for pending: PendingPage,
        in laneState: inout LaneState
    ) {
        let hadProgress = laneState.importProgress != nil
        ensureImportProgress(&laneState)
        guard !serverAcceptanceWasRecorded(for: pending) else { return }
        let count = importRecordCount(in: pending.batch.records)
        if hadProgress, pending.serverAcceptanceRecorded == nil {
            laneState.importProgress?.discoveredRecordCount += count
            laneState.importProgress?.knownOpenRecordCount += count
        }
        laneState.importProgress?.serverConfirmedRecordCount += count
        let currentOpen = laneState.importProgress?.knownOpenRecordCount ?? 0
        laneState.importProgress?.knownOpenRecordCount = max(0, currentOpen - count)
    }

    private static func recordResolutionWithoutConfirmation(
        of records: [AppleHealthRecord],
        from pending: PendingPage,
        in laneState: inout LaneState
    ) {
        let hadProgress = laneState.importProgress != nil
        ensureImportProgress(&laneState)
        guard !serverAcceptanceWasRecorded(for: pending) else { return }
        let count = importRecordCount(in: records)
        if hadProgress, pending.serverAcceptanceRecorded == nil {
            let pendingCount = importRecordCount(in: pending.batch.records)
            laneState.importProgress?.discoveredRecordCount += pendingCount
            laneState.importProgress?.knownOpenRecordCount += pendingCount
        }
        laneState.importProgress?.resolvedWithoutConfirmationRecordCount += count
        let currentOpen = laneState.importProgress?.knownOpenRecordCount ?? 0
        laneState.importProgress?.knownOpenRecordCount = max(0, currentOpen - count)
    }

    private static func serverAcceptanceWasRecorded(for pending: PendingPage) -> Bool {
        pending.serverAcceptanceRecorded == true
            || (pending.serverAcceptanceRecorded == nil
                && pending.lastErrorCode == "projection_queue_deferred")
    }

    private static func importRecordCount(in records: [AppleHealthRecord]) -> Int {
        records.count { record in
            if case .deleted = record { return false }
            return true
        }
    }

    private static func isCapacityBlocked(_ outcome: CaptureOutcome) -> Bool {
        guard case .blocked(let code) = outcome else { return false }
        return code == "quantity_series_spool_capacity_reached"
            || code == "outbox_capacity_reached"
            || code == "outbox_byte_capacity_reached"
    }

    private static func apply(
        receipt: IntakeReceipt,
        batch: AppleHealthBatch,
        state: inout CompanionState
    ) {
        for acknowledgement in receipt.objectRevisions where acknowledgement.disposition == "head" {
            let record = batch.records[acknowledgement.ordinal]
            if case .deleted = record {
                state.serverRevisions.removeValue(forKey: record.identity.storageKey)
                if requiresRevisionTracking(record.identity.kind) {
                    state.terminalObjects.insert(record.identity.storageKey)
                }
            } else if record.isComposite {
                state.serverRevisions[record.identity.storageKey] = acknowledgement.revision
            }
        }
    }

    private static func requiresRevisionTracking(_ kind: RecordKind) -> Bool {
        kind == .workout || kind == .sleepSession
    }

    private static func seriesCleanupReferences(
        in batch: AppleHealthBatch
    ) -> Set<SeriesCleanupReference> {
        Set(batch.records.compactMap { record in
            guard case .quantity(let quantity) = record,
                  quantity.count > 1,
                  quantity.seriesRef?.protocolName == "chunked-v1" else { return nil }
            return SeriesCleanupReference(
                sampleUUID: quantity.uuid,
                expectedPointCount: quantity.count
            )
        })
    }

    private static func pendingSeriesUUIDs(in state: CompanionState) -> Set<UUID> {
        Set(state.lanes.values.flatMap { lane in
            lane.outbox.flatMap { pending in
                pending.batch.records.compactMap { record -> UUID? in
                    guard case .quantity(let quantity) = record,
                          quantity.count > 1,
                          quantity.seriesRef?.protocolName == "chunked-v1" else { return nil }
                    return quantity.uuid
                }
            }
        })
    }

    private static func sameCompositeContentIgnoringRevision(
        _ left: AppleHealthRecord,
        _ right: AppleHealthRecord
    ) -> Bool {
        var left = left
        var right = right
        left.setBaseRevision(0)
        right.setBaseRevision(0)
        return left == right
    }

    private static func encodedOutboxBytes(
        _ lanes: [SyncLane: LaneState]
    ) throws -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try lanes.values.reduce(into: 0) { total, lane in
            total += try encoder.encode(lane.outbox).count
        }
    }

    private func scheduleRetry(
        _ pending: inout PendingPage,
        code: String,
        retryAfter: Date?
    ) {
        pending.attemptCount += 1
        pending.lastErrorCode = code
        pending.retryDisposition = nil
        let exponent = min(pending.attemptCount - 1, 7)
        let base = min(30.0 * pow(2.0, Double(exponent)), 3_600.0)
        let checksum = pending.batch.batchID.utf8.reduce(0) { ($0 + Int($1)) % 101 }
        let jitter = base * (Double(checksum) / 1_000.0)
        let calculated = now().addingTimeInterval(base + jitter)
        pending.retryNotBefore = max(retryAfter ?? calculated, calculated)
    }

    private func makeBatches(records: [AppleHealthRecord]) throws -> [AppleHealthBatch] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var batches: [AppleHealthBatch] = []
        var current: [AppleHealthRecord] = []

        for record in records {
            guard try encoder.encode(record).count <= AppleHealthContract.maximumIndividualRecordBytes else {
                throw SyncEngineError.recordExceedsTransportLimit
            }
            let candidate = AppleHealthBatch(
                batchID: makeUUID().uuidString.lowercased(),
                records: current + [record]
            )
            if candidate.records.count <= AppleHealthContract.maximumRecords,
               try encoder.encode(candidate).count <= Self.targetBodyBytes {
                current.append(record)
                continue
            }
            guard !current.isEmpty else { throw SyncEngineError.recordExceedsTransportLimit }
            batches.append(AppleHealthBatch(
                batchID: makeUUID().uuidString.lowercased(),
                records: current
            ))
            current = [record]
            let single = AppleHealthBatch(
                batchID: makeUUID().uuidString.lowercased(),
                records: current
            )
            guard try encoder.encode(single).count <= Self.targetBodyBytes else {
                throw SyncEngineError.recordExceedsTransportLimit
            }
        }
        if !current.isEmpty {
            batches.append(AppleHealthBatch(
                batchID: makeUUID().uuidString.lowercased(),
                records: current
            ))
        }
        return batches
    }

    private func validateUnique(_ records: [AppleHealthRecord]) throws {
        let keys = records.map { $0.identity.storageKey }
        guard Set(keys).count == keys.count else { throw SyncEngineError.duplicateRecordIdentity }
    }

    private func recordCaptureError(_ lane: SyncLane, code: String) async -> CaptureOutcome {
        try? await stateStore.update { state in
            var laneState = state.lanes[lane] ?? .empty
            Self.ensureImportProgress(&laneState)
            laneState.importProgress?.catchUpComplete = false
            laneState.lastErrorCode = code
            state.lanes[lane] = laneState
        }
        return .blocked(code: code)
    }

    private func healthErrorCode(_ error: HealthReadError) -> String {
        switch error {
        case .healthDataUnavailable: "health_data_unavailable"
        case .protectedDataUnavailable: "protected_data_unavailable"
        case .invalidAnchor: "health_anchor_invalid"
        case .invalidHealthKitObject: "health_object_invalid"
        case .incompleteQuantitySeries: "quantity_series_incomplete"
        case .quantitySeriesSpoolUnavailable: "quantity_series_spool_unavailable"
        case .quantitySeriesSpoolCapacityReached: "quantity_series_spool_capacity_reached"
        case .missingWorkoutActivity: "workout_activity_missing"
        case .workoutActivitiesTooLarge: "workout_activities_too_large"
        case .objectNotFound: "health_object_missing"
        case .unsupportedComposite: "unsupported_composite_refresh"
        }
    }
}
