import Foundation
import SwiftUI
import UIKit

@MainActor
final class AppModel: ObservableObject {
    private struct SynchronizationFlight {
        let id: UUID
        let task: Task<SynchronizationOutcome, Never>
        var isClosing: Bool
        var waiters: [
            UUID: CheckedContinuation<SynchronizationOutcome, Never>
        ]
    }

    @Published var endpointText = ""
    @Published var tokenText = ""
    @Published var replacementTokenText = ""
    @Published private(set) var isConfigured = false
    @Published private(set) var hasDestinationBinding = false
    @Published private(set) var hasLocalSyncState = false
    @Published private(set) var syncEnabled = false
    @Published private(set) var isWorking = false
    @Published private(set) var isSyncActionRequested = false
    @Published private(set) var isPauseActionRequested = false
    @Published private(set) var status = SyncStatusSnapshot(
        pendingBatchCount: 0,
        quarantinedBatchCount: 0,
        compositeConflictBatchCount: 0,
        lastSuccessfulUploadAt: nil,
        errorCodes: []
    )
    @Published private(set) var notice: String?
    @Published private(set) var compositeConflictPrompt: CompositeConflictPrompt? = nil

    private let credentialStore: any CredentialStoring
    private let engine: HealthSyncEngine?
    private let continuedProcessingScheduler: (any ContinuedProcessingScheduling)?
    private let durableWorkProgressRelay: DurableWorkProgressRelay
    private let progressRefreshInterval: Duration
    private let queuedSynchronizationFallbackDelay: Duration
    private var isObservingEngineProgress = false
    private var progressRefreshRequested = false
    private var progressRefreshTask: Task<Void, Never>?
    private var activeWorkCount = 0
    private weak var activeContinuedProcessingSession: (any ContinuedProcessingSession)?
    private var activeContinuedProcessingProgress: ContinuedProcessingProgressTracker?
    private var activeDurableWorkProgressSession: DurableWorkProgressSession?
    private var activeDurableWorkCompletedUnitCount: Int64 = 0
    private var activeSynchronizationFlight: SynchronizationFlight?
    private var synchronizationControlGeneration: UInt64 = 0
    private var queuedSynchronizationRequestID: UUID?
    private var queuedSynchronizationFallbackTask: Task<Void, Never>?

    var canPauseSynchronization: Bool {
        syncEnabled
            && !isPauseActionRequested
            && (!isWorking || isSyncActionRequested)
    }

    var configurationActionsBlocked: Bool {
        isWorking || isSyncActionRequested || status.isSynchronizing
    }

    init() {
        let credentials = KeychainCredentialStore()
        let durableWorkProgressRelay = DurableWorkProgressRelay()
        self.credentialStore = credentials
        self.continuedProcessingScheduler = SystemContinuedProcessingScheduler()
        self.durableWorkProgressRelay = durableWorkProgressRelay
        self.progressRefreshInterval = .seconds(1)
        self.queuedSynchronizationFallbackDelay = .seconds(30)
        do {
            let stateStore = try FileCompanionStateStore.applicationStore()
            let quantitySeriesSpool = try FileQuantitySeriesSpool.applicationSpool(
                durableWorkProgressReporter: durableWorkProgressRelay
            )
            let healthData = HealthKitDataSource(quantitySeriesSpool: quantitySeriesSpool)
            self.engine = HealthSyncEngine(
                stateStore: stateStore,
                credentialStore: credentials,
                healthData: healthData,
                transport: HTTPBatchTransport.live(
                    quantitySeriesSpool: quantitySeriesSpool,
                    durableWorkProgressReporter: durableWorkProgressRelay
                ),
                durableWorkProgressReporter: durableWorkProgressRelay
            )
        } catch {
            self.engine = nil
            self.notice = AppLocalization.text(.noticeLocalStorageUnavailable)
        }
    }

    init(
        credentialStore: any CredentialStoring,
        engine: HealthSyncEngine?,
        continuedProcessingScheduler: (any ContinuedProcessingScheduling)? = nil,
        durableWorkProgressRelay: DurableWorkProgressRelay = DurableWorkProgressRelay(),
        progressRefreshInterval: Duration = .seconds(1),
        queuedSynchronizationFallbackDelay: Duration = .seconds(30)
    ) {
        self.credentialStore = credentialStore
        self.engine = engine
        self.continuedProcessingScheduler = continuedProcessingScheduler
        self.durableWorkProgressRelay = durableWorkProgressRelay
        self.progressRefreshInterval = progressRefreshInterval
        self.queuedSynchronizationFallbackDelay = queuedSynchronizationFallbackDelay
    }

    func load() async {
        await observeEngineProgressIfNeeded()
        isConfigured = (try? await credentialStore.load()) != nil
        hasDestinationBinding = await engine?.hasDestinationBinding() ?? false
        hasLocalSyncState = await engine?.hasLocalSyncState() ?? false
        syncEnabled = await engine?.isSyncEnabled() ?? false
        if isConfigured, syncEnabled {
            _ = await performSynchronizationSingleFlight()
        }
        await engine?.retryAcceptedSeriesCleanup()
        await refreshStatus()
    }

    func registerObserversAtLaunch() {
        engine?.startObservers()
        continuedProcessingScheduler?.register { [weak self] session in
            guard let self else {
                session.complete(success: false)
                return
            }
            await self.performContinuedSynchronization(session: session)
        }
    }

    func saveConfiguration() async {
        guard !configurationActionsBlocked else { return }
        beginWork()
        defer { finishWork() }
        do {
            guard let url = URL(string: endpointText) else { throw CredentialError.invalidEndpoint }
            let credential = try CompanionCredential(endpoint: url, bearerToken: tokenText)
            guard let engine else { throw StateStoreError.corruptState }
            try await engine.configureInitial(credential)
            tokenText = ""
            endpointText = ""
            isConfigured = true
            hasDestinationBinding = true
            hasLocalSyncState = true
            notice = AppLocalization.text(.noticeConfigurationSaved)
        } catch CredentialError.invalidEndpoint {
            notice = AppLocalization.text(.noticeInvalidEndpoint)
        } catch CredentialError.invalidToken {
            notice = AppLocalization.text(.noticeInvalidToken)
        } catch SyncEngineError.endpointChangeRequiresReset {
            notice = AppLocalization.text(.noticeEndpointChangeRequiresReset)
        } catch SyncEngineError.destinationBindingMissing {
            notice = AppLocalization.text(.noticeDestinationBindingMissing)
        } catch {
            notice = AppLocalization.text(.noticeConfigurationSaveFailed)
        }
        hasDestinationBinding = await engine?.hasDestinationBinding() ?? false
        hasLocalSyncState = await engine?.hasLocalSyncState() ?? false
    }

    func rotateToken() async {
        guard let engine,
              isConfigured,
              hasDestinationBinding,
              !configurationActionsBlocked else { return }
        beginWork()
        defer { finishWork() }
        do {
            try await engine.rotateBearerToken(replacementTokenText)
            replacementTokenText = ""
            notice = AppLocalization.text(.noticeTokenReplaced)
        } catch CredentialError.invalidToken {
            notice = AppLocalization.text(.noticeReplacementTokenInvalid)
        } catch {
            notice = AppLocalization.text(.noticeTokenReplacementFailed)
        }
    }

    func resetConfiguration() async {
        guard let engine,
              (isConfigured || hasDestinationBinding || hasLocalSyncState),
              !configurationActionsBlocked else { return }
        beginWork()
        defer { finishWork() }
        do {
            try await engine.resetConfigurationForNewDestination()
            endpointText = ""
            tokenText = ""
            replacementTokenText = ""
            notice = AppLocalization.text(.noticeConfigurationReset)
        } catch SyncEngineError.pendingDataPreventsReset {
            notice = AppLocalization.text(.noticePendingDataPreventsReset)
        } catch {
            notice = AppLocalization.text(.noticeResetFailed)
        }
        await reloadPublishedState()
    }

    func requeueQuarantinedBatches() async {
        guard let engine, status.quarantinedBatchCount > 0, !isWorking else { return }
        beginWork()
        defer { finishWork() }
        do {
            try await engine.requeueQuarantinedBatches()
            notice = AppLocalization.text(.noticeBatchesRequeued)
        } catch {
            notice = AppLocalization.text(.noticeBatchRequeueFailed)
        }
        await refreshStatus()
    }

    func confirmNextCompositeConflictUsingLocalData(token: UUID) async {
        guard let engine, status.compositeConflictBatchCount > 0, !isWorking else { return }
        beginWork()
        defer { finishWork() }
        do {
            try await engine.confirmNextCompositeConflictUsingLocalData(token: token)
            notice = AppLocalization.text(.noticeCompositeConfirmed)
        } catch SyncEngineError.compositeConflictChanged {
            notice = AppLocalization.text(.noticeCompositeChanged)
        } catch {
            notice = AppLocalization.text(.noticeCompositeConfirmationFailed)
        }
        await refreshStatus()
    }

    func authorizeAndSync() async {
        guard let engine, isConfigured, !isWorking, !isSyncActionRequested else { return }
        beginWork()
        defer { finishWork() }
        do {
            try await engine.requestAuthorizationAndStartObservers()
            syncEnabled = true
            notice = AppLocalization.text(.noticeAuthorizationCompleted)
            if !scheduleUserInitiatedSynchronization() {
                await performForegroundSynchronization()
            }
        } catch {
            notice = AppLocalization.text(.noticeHealthKitPreparationFailed)
        }
        await refreshStatus()
    }

    func requestLocalAuthorization() async {
        guard let engine, !isConfigured, !isWorking else { return }
        beginWork()
        defer { finishWork() }
        do {
            try await engine.requestReadAuthorization()
            notice = AppLocalization.text(.noticeLocalAuthorizationCompleted)
        } catch {
            notice = AppLocalization.text(.noticeLocalAuthorizationFailed)
        }
        await refreshStatus()
    }

    func synchronize() async {
        guard engine != nil,
              isConfigured,
              syncEnabled,
              !isWorking,
              !isSyncActionRequested else { return }
        beginWork()
        defer { finishWork() }
        if !scheduleUserInitiatedSynchronization() {
            await performForegroundSynchronization()
        }
    }

    func disableSynchronization() async {
        guard let engine, canPauseSynchronization else { return }
        synchronizationControlGeneration &+= 1
        beginWork()
        isPauseActionRequested = true
        defer {
            isPauseActionRequested = false
            finishWork()
        }
        do {
            continuedProcessingScheduler?.cancelPending()
            clearQueuedSynchronizationFallback()
            isSyncActionRequested = false
            try await engine.disableSynchronization()
            syncEnabled = false
            isSyncActionRequested = false
            notice = AppLocalization.text(.noticeSynchronizationPaused)
        } catch {
            notice = AppLocalization.text(.noticeSynchronizationPauseFailed)
        }
        await refreshStatus()
    }

    func protectedDataBecameAvailable() async {
        engine?.startObservers()
        await load()
    }

    func applicationBecameActive() async {
        guard isConfigured,
              syncEnabled,
              !isWorking,
              !isSyncActionRequested else { return }
        engine?.startObservers()
        beginWork()
        defer { finishWork() }
        await performForegroundSynchronization()
    }

    private func scheduleUserInitiatedSynchronization() -> Bool {
        guard let continuedProcessingScheduler else { return false }
        do {
            let accepted = try continuedProcessingScheduler.submit(
                title: AppLocalization.text(.continuedProcessingTitle),
                subtitle: AppLocalization.text(.continuedProcessingSubtitle)
            )
            guard accepted else { return false }
            isSyncActionRequested = true
            armQueuedSynchronizationFallback()
            notice = AppLocalization.text(.noticeBackgroundSyncScheduled)
            return true
        } catch {
            // Continued processing is opportunistic. A rejected request falls
            // back to the same durable foreground scheduler below.
            return false
        }
    }

    private func performForegroundSynchronization() async {
        guard engine != nil else { return }
        isSyncActionRequested = true
        defer { isSyncActionRequested = false }
        let outcome = await performSynchronizationSingleFlight()
        await refreshStatus()
        if syncEnabled {
            notice = outcome == .completedAllLanes
                && status.importCatchUpComplete
                && status.errorCodes.isEmpty
                ? AppLocalization.text(.noticeSyncCompleted)
                : AppLocalization.text(.noticeSyncNeedsAttention)
        }
    }

    private func performContinuedSynchronization(
        session: any ContinuedProcessingSession
    ) async {
        if queuedSynchronizationRequestID != nil {
            clearQueuedSynchronizationFallback()
            isSyncActionRequested = false
        }
        // A system-launched task can arrive before ContentView's load task has
        // installed the engine observer. Register it here as well so durable
        // queue reductions reach the BG task while the operation is running.
        await observeEngineProgressIfNeeded()
        await reloadPublishedState()
        guard engine != nil,
              isConfigured,
              syncEnabled,
              !isPauseActionRequested,
              activeContinuedProcessingSession == nil else {
            session.complete(success: false)
            return
        }
        let controlGenerationAtStart = synchronizationControlGeneration

        beginWork()
        isSyncActionRequested = true
        activeContinuedProcessingSession = session
        activeContinuedProcessingProgress = ContinuedProcessingProgressTracker(
            startingAt: status
        )
        updateContinuedProcessingProgress(with: status)
        let durableProgressSession = durableWorkProgressRelay.beginSession {
            [weak self] update in
            Task { @MainActor [weak self] in
                self?.receiveDurableWorkProgress(update)
            }
        }
        activeDurableWorkProgressSession = durableProgressSession
        activeDurableWorkCompletedUnitCount = 0
        let operation = Task { await self.performSynchronizationSingleFlight() }
        session.setExpirationHandler { operation.cancel() }
        let outcome = await operation.value
        await refreshStatus()
        if let finalDurableWorkCompletedUnitCount = durableWorkProgressRelay.endSession(
            durableProgressSession
        ) {
            receiveDurableWorkProgress(DurableWorkProgressUpdate(
                session: durableProgressSession,
                completedUnitCount: finalDurableWorkCompletedUnitCount
            ))
        }
        activeDurableWorkProgressSession = nil

        let persistedSyncEnabled = await engine?.isSyncEnabled() ?? false
        let controlIsUnchanged = synchronizationControlGeneration
            == controlGenerationAtStart
        if controlIsUnchanged {
            syncEnabled = persistedSyncEnabled
        }
        let success = Self.continuedProcessingSucceeded(
            isExpired: session.isExpired,
            outcome: outcome,
            persistedSyncEnabled: persistedSyncEnabled,
            controlGenerationAtStart: controlGenerationAtStart,
            currentControlGeneration: synchronizationControlGeneration,
            isPauseActionRequested: isPauseActionRequested,
            status: status
        )
        session.complete(success: success)
        activeContinuedProcessingSession = nil
        activeContinuedProcessingProgress = nil
        activeDurableWorkCompletedUnitCount = 0
        isSyncActionRequested = false
        finishWork()
        if !session.isExpired, syncEnabled {
            notice = success
                ? AppLocalization.text(.noticeSyncCompleted)
                : AppLocalization.text(.noticeSyncNeedsAttention)
        }
    }

    private func armQueuedSynchronizationFallback() {
        clearQueuedSynchronizationFallback()
        let requestID = UUID()
        let delay = queuedSynchronizationFallbackDelay
        queuedSynchronizationRequestID = requestID
        queuedSynchronizationFallbackTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, self.queuedSynchronizationRequestID == requestID else { return }
            self.queuedSynchronizationRequestID = nil
            self.queuedSynchronizationFallbackTask = nil
            self.continuedProcessingScheduler?.cancelPending()
            self.isSyncActionRequested = false
            guard self.activeContinuedProcessingSession == nil,
                  self.isConfigured,
                  self.syncEnabled,
                  !self.isPauseActionRequested else { return }
            self.beginWork()
            defer { self.finishWork() }
            await self.performForegroundSynchronization()
        }
    }

    private func clearQueuedSynchronizationFallback() {
        queuedSynchronizationFallbackTask?.cancel()
        queuedSynchronizationFallbackTask = nil
        queuedSynchronizationRequestID = nil
    }

    private func refreshStatus() async {
        guard let engine else { return }
        let progress = await engine.progressSnapshot()
        status = progress.status
        compositeConflictPrompt = progress.compositeConflictPrompt
        updateContinuedProcessingProgress(with: progress.status)
    }

    private func updateContinuedProcessingProgress(with status: SyncStatusSnapshot) {
        guard let session = activeContinuedProcessingSession,
              var progress = activeContinuedProcessingProgress else { return }
        let fraction = progress.update(with: status)
        activeContinuedProcessingProgress = progress
        session.update(fractionCompleted: fraction)
    }

    private func receiveDurableWorkProgress(_ update: DurableWorkProgressUpdate) {
        guard update.session == activeDurableWorkProgressSession,
              let session = activeContinuedProcessingSession,
              update.completedUnitCount > activeDurableWorkCompletedUnitCount else { return }
        let delta = update.completedUnitCount - activeDurableWorkCompletedUnitCount
        activeDurableWorkCompletedUnitCount = update.completedUnitCount
        session.advance(completedUnitCount: delta)
    }

    static func continuedProcessingSucceeded(
        isExpired: Bool,
        outcome: SynchronizationOutcome,
        persistedSyncEnabled: Bool,
        controlGenerationAtStart: UInt64,
        currentControlGeneration: UInt64,
        isPauseActionRequested: Bool,
        status: SyncStatusSnapshot
    ) -> Bool {
        controlGenerationAtStart == currentControlGeneration
            && !isPauseActionRequested
            && !isExpired
            && outcome == .completedAllLanes
            && persistedSyncEnabled
            && status.pendingBatchCount == 0
            && status.errorCodes.isEmpty
            && status.importCatchUpComplete
    }

    private func performSynchronizationSingleFlight() async -> SynchronizationOutcome {
        guard let engine else { return .blocked }
        while let closingFlight = activeSynchronizationFlight,
              closingFlight.isClosing {
            _ = await closingFlight.task.value
            guard !Task.isCancelled else { return .cancelled }
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                if var flight = activeSynchronizationFlight {
                    flight.waiters[waiterID] = continuation
                    activeSynchronizationFlight = flight
                    return
                }

                let flightID = UUID()
                let task = Task { @MainActor [weak self] in
                    let outcome = await engine.synchronizeAll()
                    self?.completeSynchronizationFlight(
                        id: flightID,
                        outcome: outcome
                    )
                    return outcome
                }
                activeSynchronizationFlight = SynchronizationFlight(
                    id: flightID,
                    task: task,
                    isClosing: false,
                    waiters: [waiterID: continuation]
                )
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelSynchronizationWaiter(waiterID)
            }
        }
    }

    private func completeSynchronizationFlight(
        id: UUID,
        outcome: SynchronizationOutcome
    ) {
        guard let flight = activeSynchronizationFlight,
              flight.id == id else { return }
        activeSynchronizationFlight = nil
        flight.waiters.values.forEach { $0.resume(returning: outcome) }
    }

    private func cancelSynchronizationWaiter(_ waiterID: UUID) {
        guard var flight = activeSynchronizationFlight,
              let continuation = flight.waiters[waiterID] else { return }
        if flight.waiters.count == 1 {
            // The last waiter owns the safety boundary: cancel the engine work,
            // but resume only after any already accepted receipt has reached its
            // durable local commit and the engine task actually returns.
            flight.isClosing = true
            activeSynchronizationFlight = flight
            flight.task.cancel()
            return
        }
        flight.waiters.removeValue(forKey: waiterID)
        activeSynchronizationFlight = flight
        continuation.resume(returning: .cancelled)
    }

#if DEBUG
    func debugSynchronizationWaiterCount() -> Int {
        activeSynchronizationFlight?.waiters.count ?? 0
    }
#endif

    private func observeEngineProgressIfNeeded() async {
        guard let engine, !isObservingEngineProgress else { return }
        isObservingEngineProgress = true
        await engine.setProgressObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.requestProgressRefresh()
            }
        }
    }

    private func requestProgressRefresh() {
        progressRefreshRequested = true
        guard progressRefreshTask == nil else { return }
        progressRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while true {
                self.progressRefreshRequested = false
                await self.refreshStatus()
                do {
                    try await Task.sleep(for: self.progressRefreshInterval)
                } catch {
                    self.progressRefreshTask = nil
                    return
                }
                guard self.progressRefreshRequested else {
                    self.progressRefreshTask = nil
                    return
                }
            }
        }
    }

    private func beginWork() {
        activeWorkCount += 1
        isWorking = true
    }

    private func finishWork() {
        precondition(activeWorkCount > 0)
        activeWorkCount -= 1
        isWorking = activeWorkCount > 0
    }

    private func reloadPublishedState() async {
        isConfigured = (try? await credentialStore.load()) != nil
        hasDestinationBinding = await engine?.hasDestinationBinding() ?? false
        hasLocalSyncState = await engine?.hasLocalSyncState() ?? false
        syncEnabled = await engine?.isSyncEnabled() ?? false
        await refreshStatus()
    }
}
