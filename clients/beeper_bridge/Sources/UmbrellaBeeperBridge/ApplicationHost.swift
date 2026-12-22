import Foundation

public enum BridgeHostError: Error, Equatable, Sendable {
    case missingBeeperCredential
    case missingCRMCredential
    case missingDestination
    case invalidBeeperCredential
    case invalidCRMCredential
    case credentialSaveVerificationFailed
    case credentialRollbackFailed
    case credentialRecoveryRequired
    case destinationResetRequired
    case mustDisable
    case internalFailure

    public var code: String {
        switch self {
        case .missingBeeperCredential: "missing_beeper_credential"
        case .missingCRMCredential: "missing_crm_credential"
        case .missingDestination: "missing_destination"
        case .invalidBeeperCredential: "invalid_beeper_credential"
        case .invalidCRMCredential: "invalid_crm_credential"
        case .credentialSaveVerificationFailed: "credential_save_verification_failed"
        case .credentialRollbackFailed: "credential_rollback_failed"
        case .credentialRecoveryRequired: "credential_recovery_required"
        case .destinationResetRequired: "destination_reset_required"
        case .mustDisable: "must_disable"
        case .internalFailure: "internal_failure"
        }
    }
}

public enum BridgeDestinationResetConfirmation: Sendable {
    case resetAllLocalStateAndChangeDestination
}

public protocol BridgeSettingsStoring: Sendable {
    func beeperToken() async throws -> String?
    func crmToken() async throws -> String?
    func setBeeperToken(_ value: String) async throws
    func setCRMToken(_ value: String) async throws
    func clearBeeperToken() async throws
    func clearCRMToken() async throws
    func credentialUpdatePending() async throws -> Bool
    func markCredentialUpdatePending() async throws
    func clearCredentialUpdatePending() async throws
}

public actor KeychainBridgeSettingsStore: BridgeSettingsStoring {
    private static let credentialUpdateMarker = Data("pending-v1".utf8)
    private let vault: KeychainVault

    public init(vault: KeychainVault = KeychainVault()) { self.vault = vault }
    public func beeperToken() throws -> String? { try vault.string(for: .beeperAPIToken) }
    public func crmToken() throws -> String? { try vault.string(for: .crmIngestToken) }
    public func setBeeperToken(_ value: String) throws { try vault.set(value, for: .beeperAPIToken) }
    public func setCRMToken(_ value: String) throws { try vault.set(value, for: .crmIngestToken) }
    public func clearBeeperToken() throws { try vault.delete(.beeperAPIToken) }
    public func clearCRMToken() throws { try vault.delete(.crmIngestToken) }
    public func credentialUpdatePending() throws -> Bool {
        guard let marker = try vault.data(for: .credentialUpdatePending) else { return false }
        guard marker == Self.credentialUpdateMarker else { throw BridgeFailure.invalidState }
        return true
    }
    public func markCredentialUpdatePending() throws {
        try vault.set(Self.credentialUpdateMarker, for: .credentialUpdatePending)
    }
    public func clearCredentialUpdatePending() throws {
        try vault.delete(.credentialUpdatePending)
    }
}

public struct BridgeEngineConfiguration: Sendable {
    let beeperToken: String
    let crmToken: String
    let origin: CRMOrigin

    init(beeperToken: String, crmToken: String, origin: CRMOrigin) {
        self.beeperToken = beeperToken
        self.crmToken = crmToken
        self.origin = origin
    }
}

public protocol BridgeEngineRunning: Sendable {
    func activate(consent: BridgeActivationConsent) async throws
    func deactivate() async throws
    func status() async throws -> BridgeLocalStatus
    func prepareForSynchronization() async throws
    func synchronize(now: Date) async throws -> BridgeSyncReport
    func maintainWriterLease(now: Date) async throws -> BridgeWriterLeaseState
    func releaseWriterLease() async
}

extension BridgeSyncEngine: BridgeEngineRunning {}

public struct BridgePersistedStateSummary: Equatable, Sendable {
    public let enabled: Bool
    public let canonicalCRMOrigin: String?
    public let configurationRevision: Int?
    public let launchAtLoginDesired: Bool
    public let destinationBinding: String?
    public let pendingBatches: Int

    public init(
        enabled: Bool,
        canonicalCRMOrigin: String? = nil,
        configurationRevision: Int? = nil,
        launchAtLoginDesired: Bool = false,
        destinationBinding: String?,
        pendingBatches: Int
    ) {
        self.enabled = enabled
        self.canonicalCRMOrigin = canonicalCRMOrigin
        self.configurationRevision = configurationRevision
        self.launchAtLoginDesired = launchAtLoginDesired
        self.destinationBinding = destinationBinding
        self.pendingBatches = pendingBatches
    }
}

public protocol BridgeEngineConstructing: Sendable {
    func assertExclusiveAccess() async throws
    func makeEngine(configuration: BridgeEngineConfiguration) async throws -> any BridgeEngineRunning
    func stateSummary() async throws -> BridgePersistedStateSummary
    func configureOrigin(
        _ origin: CRMOrigin,
        revision: Int,
        launchAtLoginDesired: Bool,
        requiresSequenceRecovery: Bool
    ) async throws
    func setLaunchAtLoginDesired(_ desired: Bool) async throws
    func deactivatePersistedState() async throws
    func resetStateIfOutboxEmpty() async throws -> StateResetResult
}

public actor ProductionBridgeEngineFactory: BridgeEngineConstructing {
    private let lease: BridgeApplicationLease
    private let store: EncryptedStateStore
    private let keyProvider: any StateKeyProviding
    private let installationProvider: KeychainInstallationIDProvider
    private let policy: BridgeSyncPolicy

    private init(
        lease: BridgeApplicationLease,
        store: EncryptedStateStore,
        keyProvider: any StateKeyProviding,
        installationProvider: KeychainInstallationIDProvider,
        policy: BridgeSyncPolicy
    ) {
        self.lease = lease
        self.store = store
        self.keyProvider = keyProvider
        self.installationProvider = installationProvider
        self.policy = policy
    }

    public static func applicationSupport(
        vault: KeychainVault = KeychainVault(),
        policy: BridgeSyncPolicy = .standard
    ) throws -> ProductionBridgeEngineFactory {
        let lease = try BridgeApplicationLease.acquireApplicationSupport()
        let keyProvider = KeychainStateKeyProvider(vault: vault)
        return ProductionBridgeEngineFactory(
            lease: lease,
            store: try EncryptedStateStore.applicationSupport(keyProvider: keyProvider),
            keyProvider: keyProvider,
            installationProvider: KeychainInstallationIDProvider(vault: vault),
            policy: policy
        )
    }

    public func assertExclusiveAccess() {}

    public func makeEngine(configuration: BridgeEngineConfiguration) async throws
        -> any BridgeEngineRunning
    {
        let key = try keyProvider.existingStateKey() ?? keyProvider.createStateKeyIfMissing()
        guard key.count == 32 else { throw BridgeFailure.stateCrypto }
        let installationID = try installationProvider.loadOrCreate().uuidString
        let beeper = try BeeperClient(
            token: configuration.beeperToken,
            trust: .acceptUnauthenticatedLoopbackSource
        )
        let crm = try CRMClient(
            origin: configuration.origin,
            token: configuration.crmToken,
            installationID: installationID
        )
        return try BridgeSyncEngine(
            ownedLease: lease,
            beeper: beeper,
            crm: crm,
            store: store,
            stateKey: key,
            destination: configuration.origin,
            policy: policy
        )
    }

    public func stateSummary() async throws -> BridgePersistedStateSummary {
        let state = try await store.load()
        try state.validate()
        return BridgePersistedStateSummary(
            enabled: state.syncEnabled,
            canonicalCRMOrigin: state.configuration?.canonicalCRMOrigin,
            configurationRevision: state.configuration?.revision,
            launchAtLoginDesired: state.configuration?.launchAtLoginDesired ?? false,
            destinationBinding: state.destinationBinding,
            pendingBatches: state.accounts.values.reduce(0) {
                $0 + $1.outbox.count + $1.supersededOutbox.count
            }
        )
    }

    public func configureOrigin(
        _ origin: CRMOrigin,
        revision: Int,
        launchAtLoginDesired: Bool,
        requiresSequenceRecovery: Bool
    ) async throws {
        guard revision > 0 else { throw BridgeFailure.invalidConfiguration }
        var state = try await store.load()
        try state.validate()
        guard !state.syncEnabled,
              state.accounts.values.allSatisfy({
                  $0.outbox.isEmpty && $0.supersededOutbox.isEmpty
              })
        else {
            throw BridgeFailure.invalidState
        }
        let canonical = origin.url.absoluteString
        if let existing = state.configuration?.canonicalCRMOrigin, existing != canonical {
            throw BridgeHostError.destinationResetRequired
        }
        state.configuration = BridgeDurableConfiguration(
            revision: revision,
            canonicalCRMOrigin: canonical,
            launchAtLoginDesired: launchAtLoginDesired
        )
        state.destinationBinding = try BridgeIdentity.stateBinding(for: origin.url)
        state.sequenceRecoveryRequired = requiresSequenceRecovery
        try state.validate()
        try await store.save(state)
    }

    public func setLaunchAtLoginDesired(_ desired: Bool) async throws {
        var state = try await store.load()
        try state.validate()
        guard var configuration = state.configuration else {
            throw BridgeHostError.missingDestination
        }
        configuration.revision += 1
        configuration.launchAtLoginDesired = desired
        state.configuration = configuration
        try state.validate()
        try await store.save(state)
    }

    public func deactivatePersistedState() async throws {
        var state = try await store.load()
        try state.validate()
        guard state.syncEnabled else { return }
        state.syncEnabled = false
        state.configuration?.revision += 1
        state.configuration?.clearActivationAcceptance()
        try state.validate()
        try await store.save(state)
    }

    public func resetStateIfOutboxEmpty() async throws -> StateResetResult {
        try await store.resetIfOutboxEmpty()
    }
}

public enum BridgeOwnerPhase: String, Codable, Equatable, Sendable {
    case unconfigured
    case disabled
    case enabledIdle = "enabled_idle"
    case syncing
    case standby
    case waitingRetry = "waiting_retry"
    case attention
}

public struct BridgeOwnerStatus: Codable, Equatable, Sendable {
    public let revision: UInt64
    public let phase: BridgeOwnerPhase
    public let enabled: Bool
    public let configured: Bool
    public let accounts: Int
    public let deferredChats: Int
    public let pendingBatches: Int
    public let indexedMessages: Int
    public let activityDays: Int
    public let lastSuccessfulSyncAt: Date?
    public let lastErrorCode: String?

    public init(
        revision: UInt64 = 0,
        phase: BridgeOwnerPhase,
        enabled: Bool,
        configured: Bool,
        accounts: Int = 0,
        deferredChats: Int = 0,
        pendingBatches: Int = 0,
        indexedMessages: Int = 0,
        activityDays: Int = 0,
        lastSuccessfulSyncAt: Date? = nil,
        lastErrorCode: String? = nil
    ) {
        self.revision = revision
        self.phase = phase
        self.enabled = enabled
        self.configured = configured
        self.accounts = accounts
        self.deferredChats = deferredChats
        self.pendingBatches = pendingBatches
        self.indexedMessages = indexedMessages
        self.activityDays = activityDays
        self.lastSuccessfulSyncAt = lastSuccessfulSyncAt
        self.lastErrorCode = lastErrorCode
    }

    public static let unconfigured = BridgeOwnerStatus(
        phase: .unconfigured, enabled: false, configured: false
    )
}

public protocol BridgeStatusPublishing: Sendable {
    func publish(_ status: BridgeOwnerStatus) async
}

public struct NullBridgeStatusPublisher: BridgeStatusPublishing {
    public init() {}
    public func publish(_ status: BridgeOwnerStatus) async {}
}

public protocol BridgeClock: Sendable { func now() -> Date }
public struct SystemBridgeClock: BridgeClock {
    public init() {}
    public func now() -> Date { Date() }
}

public protocol BridgeRuntimeScheduling: Sendable {
    func startPeriodic(every interval: TimeInterval, operation: @escaping @Sendable () async -> Void) async
    func scheduleRetry(after interval: TimeInterval, operation: @escaping @Sendable () async -> Void) async
    func cancelRetry() async
    func scheduleLeaseMaintenance(
        after interval: TimeInterval,
        operation: @escaping @Sendable () async -> Void
    ) async
    func cancelLeaseMaintenance() async
    func stop() async
}

public actor TaskBridgeRuntimeScheduler: BridgeRuntimeScheduling {
    private var periodicTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var leaseMaintenanceTask: Task<Void, Never>?
    public init() {}

    public func startPeriodic(
        every interval: TimeInterval,
        operation: @escaping @Sendable () async -> Void
    ) {
        periodicTask?.cancel()
        periodicTask = Task {
            let delay = Self.nanoseconds(interval)
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: delay) } catch { return }
                guard !Task.isCancelled else { return }
                await operation()
            }
        }
    }

    public func scheduleRetry(
        after interval: TimeInterval,
        operation: @escaping @Sendable () async -> Void
    ) {
        retryTask?.cancel()
        retryTask = Task {
            do { try await Task.sleep(nanoseconds: Self.nanoseconds(interval)) } catch { return }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    public func cancelRetry() { retryTask?.cancel(); retryTask = nil }
    public func scheduleLeaseMaintenance(
        after interval: TimeInterval,
        operation: @escaping @Sendable () async -> Void
    ) {
        leaseMaintenanceTask?.cancel()
        leaseMaintenanceTask = Task {
            do { try await Task.sleep(nanoseconds: Self.nanoseconds(interval)) } catch { return }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }
    public func cancelLeaseMaintenance() async {
        let task = leaseMaintenanceTask
        task?.cancel()
        leaseMaintenanceTask = nil
        await task?.value
    }
    public func stop() async {
        let periodic = periodicTask
        let retry = retryTask
        let leaseMaintenance = leaseMaintenanceTask
        periodic?.cancel(); retry?.cancel(); leaseMaintenance?.cancel()
        periodicTask = nil; retryTask = nil; leaseMaintenanceTask = nil
        await periodic?.value
        await retry?.value
        await leaseMaintenance?.value
    }
    private static func nanoseconds(_ interval: TimeInterval) -> UInt64 {
        UInt64(max(1, min(86_400, interval)) * 1_000_000_000)
    }
}

public enum BridgeRuntimeTrigger: Equatable, Sendable {
    case activation, startup, periodic, wake, networkAvailable, manual, retry
}

public actor BridgeApplicationHost {
    private let settings: any BridgeSettingsStoring
    private let factory: any BridgeEngineConstructing
    private let scheduler: any BridgeRuntimeScheduling
    private let clock: any BridgeClock
    private let publisher: any BridgeStatusPublishing
    private let periodicInterval: TimeInterval
    private var engine: (any BridgeEngineRunning)?
    private var runTask: Task<Void, Never>?
    private var runActive = false
    private var persistentMutationActive = false
    private var persistentMutationWaiters: [CheckedContinuation<Void, Never>] = []
    private var shutdownRequested = false
    private var pendingTrigger = false
    private var desiredEnabled = false
    private var attentionSuspended = false
    private var lastObservedWriterStatus: CRMWriterLeaseStatus?
    private var lastObservedWriterEpoch: Int?
    private var ownerStatus = BridgeOwnerStatus.unconfigured
    private var statusRevision: UInt64 = 0

    public init(
        settings: any BridgeSettingsStoring,
        factory: any BridgeEngineConstructing,
        scheduler: any BridgeRuntimeScheduling = TaskBridgeRuntimeScheduler(),
        clock: any BridgeClock = SystemBridgeClock(),
        publisher: any BridgeStatusPublishing = NullBridgeStatusPublisher(),
        periodicInterval: TimeInterval = 15 * 60
    ) throws {
        guard (60 ... 86_400).contains(periodicInterval) else {
            throw BridgeFailure.invalidConfiguration
        }
        self.settings = settings
        self.factory = factory
        self.scheduler = scheduler
        self.clock = clock
        self.publisher = publisher
        self.periodicInterval = periodicInterval
    }

    public static func production(
        publisher: any BridgeStatusPublishing = NullBridgeStatusPublisher()
    ) throws -> BridgeApplicationHost {
        let vault = KeychainVault()
        let factory = try ProductionBridgeEngineFactory.applicationSupport(vault: vault)
        return try BridgeApplicationHost(
            settings: KeychainBridgeSettingsStore(vault: vault),
            factory: factory,
            publisher: publisher
        )
    }

    public func start() async {
        do {
            try await factory.assertExclusiveAccess()
            let configuration = try await loadConfiguration()
            let built = try await factory.makeEngine(configuration: configuration)
            engine = built
            let local = try await built.status()
            desiredEnabled = local.enabled
            attentionSuspended = false
            updateStatus(local.enabled ? .enabledIdle : .disabled, local: local, configured: true)
            if local.enabled {
                await startPeriodicScheduling()
                await trigger(.startup)
            }
        } catch let failure as BridgeHostError where Self.isMissingConfiguration(failure) {
            desiredEnabled = false
            updateStatus(.unconfigured, configured: false, errorCode: failure.code)
        } catch {
            desiredEnabled = false
            updateStatus(.attention, configured: false, errorCode: Self.sanitizedCode(error))
        }
    }

    public func status() -> BridgeOwnerStatus { ownerStatus }
    public func configuredOrigin() async throws -> String? {
        try await factory.assertExclusiveAccess()
        return try await factory.stateSummary().canonicalCRMOrigin
    }
    public func launchAtLoginDesired() async throws -> Bool {
        try await factory.assertExclusiveAccess()
        return try await factory.stateSummary().launchAtLoginDesired
    }
    public func recordLaunchAtLoginDesired(_ desired: Bool) async throws {
        try beginPersistentMutation()
        defer { finishPersistentMutation() }
        try await factory.assertExclusiveAccess()
        guard !runActive else { throw BridgeHostError.mustDisable }
        await scheduler.cancelLeaseMaintenance()
        do {
            try await factory.setLaunchAtLoginDesired(desired)
        } catch {
            if desiredEnabled { pendingTrigger = true }
            throw error
        }
        if desiredEnabled { pendingTrigger = true }
    }

    public func saveCredentials(beeperToken: String, crmToken: String) async throws {
        try beginPersistentMutation()
        defer { finishPersistentMutation() }
        try await factory.assertExclusiveAccess()
        try Self.validateBeeperToken(beeperToken)
        try Self.validateCRMToken(crmToken)
        let recoveryWasRequired = try await settings.credentialUpdatePending()
        let previousBeeperToken = try await settings.beeperToken()
        let previousCRMToken = try await settings.crmToken()
        try await settings.markCredentialUpdatePending()
        do {
            try await quiesceAndDeactivate()
            engine = nil
            desiredEnabled = false
            try await settings.setBeeperToken(beeperToken)
            try await settings.setCRMToken(crmToken)
            guard try await settings.beeperToken() == beeperToken,
                  try await settings.crmToken() == crmToken
            else { throw BridgeHostError.credentialSaveVerificationFailed }
            try await rebuildInactiveConfigured(allowCredentialUpdatePending: true)
            try await settings.clearCredentialUpdatePending()
        } catch {
            let saveError = error
            do {
                try await restoreCredentials(
                    beeperToken: previousBeeperToken,
                    crmToken: previousCRMToken
                )
            } catch {
                engine = nil
                desiredEnabled = false
                updateStatus(
                    .attention,
                    configured: false,
                    errorCode: BridgeHostError.credentialRollbackFailed.code
                )
                throw BridgeHostError.credentialRollbackFailed
            }
            if recoveryWasRequired {
                engine = nil
                desiredEnabled = false
                updateStatus(
                    .attention,
                    configured: false,
                    errorCode: BridgeHostError.credentialRecoveryRequired.code
                )
                throw saveError
            }
            do {
                try await rebuildInactiveAfterCredentialRollback()
                try await settings.clearCredentialUpdatePending()
            } catch {
                engine = nil
                desiredEnabled = false
                updateStatus(
                    .attention,
                    configured: false,
                    errorCode: BridgeHostError.credentialRollbackFailed.code
                )
                throw BridgeHostError.credentialRollbackFailed
            }
            throw saveError
        }
    }

    public func configureInitialDestination(_ candidate: String) async throws {
        try beginPersistentMutation()
        defer { finishPersistentMutation() }
        try await factory.assertExclusiveAccess()
        let origin = try Self.canonicalOrigin(candidate)
        let summary = try await factory.stateSummary()
        if let existing = summary.canonicalCRMOrigin {
            guard existing == origin.url.absoluteString else {
                throw BridgeHostError.destinationResetRequired
            }
            return
        }
        guard !summary.enabled, summary.pendingBatches == 0 else {
            throw BridgeHostError.destinationResetRequired
        }
        try await factory.configureOrigin(
            origin, revision: 1, launchAtLoginDesired: false, requiresSequenceRecovery: false
        )
        engine = nil
        await rebuildInactiveIfConfigured()
    }

    public func resetAndChangeDestination(
        _ candidate: String,
        confirmation: BridgeDestinationResetConfirmation
    ) async throws {
        _ = confirmation
        try beginPersistentMutation()
        defer { finishPersistentMutation() }
        try await factory.assertExclusiveAccess()
        let origin = try Self.canonicalOrigin(candidate)
        let oldSummary = try await factory.stateSummary()
        guard oldSummary.pendingBatches == 0 else { throw BridgeFailure.invalidState }
        try await quiesceAndDeactivate()
        let quiesced = try await factory.stateSummary()
        guard quiesced.pendingBatches == 0 else {
            updateQuiescedStatus(quiesced)
            throw BridgeFailure.invalidState
        }
        engine = nil
        _ = try await factory.resetStateIfOutboxEmpty()
        try await factory.configureOrigin(
            origin,
            revision: (oldSummary.configurationRevision ?? 0) + 1,
            launchAtLoginDesired: oldSummary.launchAtLoginDesired,
            requiresSequenceRecovery: oldSummary.canonicalCRMOrigin != nil
        )
        desiredEnabled = false
        await rebuildInactiveIfConfigured()
    }

    public func activate(consent: BridgeActivationConsent) async throws {
        try beginPersistentMutation()
        defer { finishPersistentMutation() }
        try await factory.assertExclusiveAccess()
        guard !runActive else { throw BridgeHostError.mustDisable }
        let configuration = try await loadConfiguration()
        let activeEngine: any BridgeEngineRunning
        if let engine {
            activeEngine = engine
        } else {
            activeEngine = try await factory.makeEngine(configuration: configuration)
        }
        engine = activeEngine
        try await activeEngine.activate(consent: consent)
        desiredEnabled = true
        attentionSuspended = false
        let local = try await activeEngine.status()
        updateStatus(.enabledIdle, local: local, configured: true)
        await startPeriodicScheduling()
        await trigger(.activation)
    }

    public func disable() async throws {
        try beginPersistentMutation()
        defer { finishPersistentMutation() }
        try await factory.assertExclusiveAccess()
        try await quiesceAndDeactivate()
        let configured = (try? await loadConfiguration()) != nil
        updateStatus(configured ? .disabled : .unconfigured, configured: configured)
    }

    public func clearCredentials() async throws {
        try beginPersistentMutation()
        defer { finishPersistentMutation() }
        try await factory.assertExclusiveAccess()
        try await settings.markCredentialUpdatePending()
        do {
            try await quiesceAndDeactivate()
            engine = nil
            try await settings.clearBeeperToken()
            try await settings.clearCRMToken()
            guard try await settings.beeperToken() == nil,
                  try await settings.crmToken() == nil
            else { throw BridgeHostError.credentialSaveVerificationFailed }
            try await settings.clearCredentialUpdatePending()
            desiredEnabled = false
            updateStatus(.unconfigured, configured: false)
        } catch {
            engine = nil
            desiredEnabled = false
            updateStatus(.attention, configured: false, errorCode: Self.sanitizedCode(error))
            throw error
        }
    }

    public func trigger(_ trigger: BridgeRuntimeTrigger) async {
        guard desiredEnabled, engine != nil else { return }
        if attentionSuspended {
            guard trigger == .manual else { return }
            attentionSuspended = false
            await startPeriodicScheduling()
        }
        if runActive || persistentMutationActive { pendingTrigger = true; return }
        beginRun()
    }

    public func shutdown() async {
        shutdownRequested = true
        pendingTrigger = false
        await waitForPersistentMutation()
        desiredEnabled = false
        attentionSuspended = false
        lastObservedWriterStatus = nil
        lastObservedWriterEpoch = nil
        pendingTrigger = false
        await scheduler.stop()
        runTask?.cancel()
        if let runTask { await runTask.value }
        runTask = nil
        runActive = false
        if let engine { await engine.releaseWriterLease() }
        engine = nil
    }

    private func quiesceAndDeactivate() async throws {
        desiredEnabled = false
        attentionSuspended = false
        lastObservedWriterStatus = nil
        lastObservedWriterEpoch = nil
        pendingTrigger = false
        await scheduler.stop()
        runTask?.cancel()
        if let runTask { await runTask.value }
        runTask = nil
        runActive = false
        if let engine { try await engine.deactivate() } else { try await factory.deactivatePersistedState() }
    }

    private func beginPersistentMutation() throws {
        guard !persistentMutationActive, !shutdownRequested else {
            throw BridgeHostError.mustDisable
        }
        persistentMutationActive = true
    }

    private func finishPersistentMutation() {
        persistentMutationActive = false
        let waiters = persistentMutationWaiters
        persistentMutationWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters { waiter.resume() }
        guard !shutdownRequested else { pendingTrigger = false; return }
        guard pendingTrigger else { return }
        guard !runActive else { return }
        pendingTrigger = false
        beginRun()
    }

    private func waitForPersistentMutation() async {
        guard persistentMutationActive else { return }
        await withCheckedContinuation { persistentMutationWaiters.append($0) }
    }

    private func updateQuiescedStatus(_ summary: BridgePersistedStateSummary) {
        let configured = summary.canonicalCRMOrigin != nil
        let local = BridgeLocalStatus(
            enabled: false,
            accounts: ownerStatus.accounts,
            pendingBatches: summary.pendingBatches,
            indexedMessages: ownerStatus.indexedMessages,
            activityDays: ownerStatus.activityDays
        )
        updateStatus(configured ? .disabled : .unconfigured, local: local, configured: configured)
    }

    private func beginRun() {
        guard !runActive, desiredEnabled, let engine else { return }
        runActive = true
        updateStatus(.syncing, configured: true)
        let now = clock.now()
        runTask = Task { [weak self] in
            do {
                let lease = try await engine.maintainWriterLease(now: now)
                _ = await self?.writerLeaseObserved(lease, engine: engine)
                guard lease.status == .active else {
                    var report = BridgeSyncReport()
                    report.writerStatus = lease.status
                    report.renewAfterSeconds = lease.renewAfterSeconds
                    await self?.runFinished(.success(report), engine: engine, at: now)
                    return
                }
                try await engine.prepareForSynchronization()
                var report = try await engine.synchronize(now: now)
                if report.writerStatus == nil {
                    report.writerStatus = lease.status
                    report.renewAfterSeconds = lease.renewAfterSeconds
                }
                await self?.runFinished(.success(report), engine: engine, at: now)
            } catch {
                let reportedError: Error = Task.isCancelled ? CancellationError() : error
                await self?.runFinished(.failure(reportedError), engine: engine, at: now)
            }
        }
    }

    private func runFinished(
        _ result: Result<BridgeSyncReport, Error>,
        engine: any BridgeEngineRunning,
        at now: Date
    ) async {
        runTask = nil
        guard desiredEnabled else { runActive = false; return }
        switch result {
        case let .success(report):
            await scheduler.cancelRetry()
            if report.writerStatus != nil {
                let delay = TimeInterval(min(3_600, max(5, report.renewAfterSeconds)))
                await scheduler.scheduleLeaseMaintenance(after: delay) { [weak self] in
                    await self?.maintainWriterLeaseHeartbeat(engine: engine)
                }
            }
            var statusHealthy = true
            do {
                let local = try await engine.status()
                if report.writerStatus == .standby {
                    updateStatus(.standby, local: local, configured: true)
                } else if report.writerStatus == .active {
                    updateStatus(
                        .enabledIdle,
                        local: local,
                        configured: true,
                        deferredChats: report.deferredChats,
                        errorCode: report.deferredChats > 0
                            ? "message_history_deferred"
                            : nil,
                        lastSuccessfulSyncAt: now
                    )
                } else {
                    throw BridgeFailure.unexpectedResponse
                }
            } catch {
                attentionSuspended = true
                await scheduler.stop()
                statusHealthy = false
                updateStatus(.attention, configured: true, errorCode: Self.sanitizedCode(error))
            }
            runActive = false
            if pendingTrigger {
                pendingTrigger = false
                if statusHealthy { beginRun() }
            }
        case let .failure(error):
            let coalescedTrigger = pendingTrigger
            pendingTrigger = false
            runActive = false
            if error is CancellationError {
                updateStatus(
                    lastObservedWriterStatus == .standby ? .standby : .enabledIdle,
                    configured: true
                )
                if coalescedTrigger { beginRun() }
                return
            }
            if case let BridgeFailure.retryable(hint) = error {
                attentionSuspended = false
                let delay = TimeInterval(min(3_600, max(5, hint ?? 60)))
                updateStatus(.waitingRetry, configured: true, errorCode: "retryable")
                await scheduler.scheduleRetry(after: delay) { [weak self] in
                    await self?.trigger(.retry)
                }
            } else {
                attentionSuspended = true
                await scheduler.stop()
                updateStatus(.attention, configured: true, errorCode: Self.sanitizedCode(error))
            }
        }
    }

    private func startPeriodicScheduling() async {
        await scheduler.startPeriodic(every: periodicInterval) { [weak self] in
            await self?.trigger(.periodic)
        }
    }

    private func writerLeaseObserved(
        _ lease: BridgeWriterLeaseState,
        engine: any BridgeEngineRunning
    ) async -> Bool {
        guard desiredEnabled, !attentionSuspended else { return false }
        let previousStatus = lastObservedWriterStatus
        let previousEpoch = lastObservedWriterEpoch
        lastObservedWriterStatus = lease.status
        lastObservedWriterEpoch = lease.epoch
        let delay = TimeInterval(min(3_600, max(5, lease.renewAfterSeconds)))
        if !persistentMutationActive {
            await scheduler.scheduleLeaseMaintenance(after: delay) { [weak self] in
                await self?.maintainWriterLeaseHeartbeat(engine: engine)
            }
        }
        if lease.status == .standby {
            updateStatus(.standby, configured: true)
        }
        return lease.status == .active && (
            lease.ownershipChanged || previousStatus == .standby ||
                (previousEpoch != nil && previousEpoch != lease.epoch)
        )
    }

    private func maintainWriterLeaseHeartbeat(engine: any BridgeEngineRunning) async {
        guard desiredEnabled, self.engine != nil else { return }
        do {
            let lease = try await engine.maintainWriterLease(now: clock.now())
            let requiresCatchUp = await writerLeaseObserved(lease, engine: engine)
            if lease.status == .standby {
                if runActive {
                    pendingTrigger = false
                    runTask?.cancel()
                }
            } else if lease.status == .active, requiresCatchUp {
                await trigger(.networkAvailable)
            }
        } catch {
            guard desiredEnabled, !attentionSuspended else { return }
            if !persistentMutationActive {
                await scheduler.scheduleLeaseMaintenance(after: 60) { [weak self] in
                    await self?.maintainWriterLeaseHeartbeat(engine: engine)
                }
            }
            if !runActive {
                updateStatus(
                    .waitingRetry,
                    configured: true,
                    errorCode: Self.sanitizedCode(error)
                )
            }
        }
    }

    private func rebuildInactiveIfConfigured(allowCredentialUpdatePending: Bool = false) async {
        do {
            try await rebuildInactiveConfigured(
                allowCredentialUpdatePending: allowCredentialUpdatePending
            )
        } catch let failure as BridgeHostError where Self.isMissingConfiguration(failure) {
            updateStatus(.unconfigured, configured: false, errorCode: failure.code)
        } catch {
            updateStatus(.attention, configured: false, errorCode: Self.sanitizedCode(error))
        }
    }

    private func rebuildInactiveConfigured(
        allowCredentialUpdatePending: Bool = false
    ) async throws {
        let configuration = try await loadConfiguration(
            allowCredentialUpdatePending: allowCredentialUpdatePending
        )
        let built = try await factory.makeEngine(configuration: configuration)
        engine = built
        let local = try await built.status()
        guard !local.enabled else { throw BridgeFailure.invalidState }
        updateStatus(.disabled, local: local, configured: true)
    }

    private func rebuildInactiveAfterCredentialRollback() async throws {
        do {
            try await rebuildInactiveConfigured(allowCredentialUpdatePending: true)
        } catch let failure as BridgeHostError where Self.isMissingConfiguration(failure) {
            let summary = try await factory.stateSummary()
            guard !summary.enabled else { throw BridgeFailure.invalidState }
            updateStatus(.unconfigured, configured: false, errorCode: failure.code)
        }
    }

    private func restoreCredentials(beeperToken: String?, crmToken: String?) async throws {
        var restorationFailed = false
        do {
            if let beeperToken {
                try await settings.setBeeperToken(beeperToken)
            } else {
                try await settings.clearBeeperToken()
            }
        } catch {
            restorationFailed = true
        }
        do {
            if let crmToken {
                try await settings.setCRMToken(crmToken)
            } else {
                try await settings.clearCRMToken()
            }
        } catch {
            restorationFailed = true
        }
        do {
            let beeperMatches = try await settings.beeperToken() == beeperToken
            let crmMatches = try await settings.crmToken() == crmToken
            if !beeperMatches || !crmMatches {
                restorationFailed = true
            }
        } catch {
            restorationFailed = true
        }
        if restorationFailed { throw BridgeHostError.credentialRollbackFailed }
    }

    private func loadConfiguration(
        allowCredentialUpdatePending: Bool = false
    ) async throws -> BridgeEngineConfiguration {
        if !allowCredentialUpdatePending, try await settings.credentialUpdatePending() {
            throw BridgeHostError.credentialRecoveryRequired
        }
        guard let beeperToken = try await settings.beeperToken() else {
            throw BridgeHostError.missingBeeperCredential
        }
        guard let crmToken = try await settings.crmToken() else {
            throw BridgeHostError.missingCRMCredential
        }
        guard let value = try await factory.stateSummary().canonicalCRMOrigin else {
            throw BridgeHostError.missingDestination
        }
        try Self.validateBeeperToken(beeperToken)
        try Self.validateCRMToken(crmToken)
        let origin = try Self.canonicalOrigin(value)
        guard origin.url.absoluteString == value else { throw BridgeFailure.invalidConfiguration }
        return BridgeEngineConfiguration(beeperToken: beeperToken, crmToken: crmToken, origin: origin)
    }

    private func updateStatus(
        _ phase: BridgeOwnerPhase,
        local: BridgeLocalStatus? = nil,
        configured: Bool,
        deferredChats: Int = 0,
        errorCode: String? = nil,
        lastSuccessfulSyncAt: Date? = nil
    ) {
        statusRevision &+= 1
        ownerStatus = BridgeOwnerStatus(
            revision: statusRevision,
            phase: phase,
            enabled: desiredEnabled,
            configured: configured,
            accounts: local?.accounts ?? ownerStatus.accounts,
            deferredChats: deferredChats,
            pendingBatches: local?.pendingBatches ?? ownerStatus.pendingBatches,
            indexedMessages: local?.indexedMessages ?? ownerStatus.indexedMessages,
            activityDays: local?.activityDays ?? ownerStatus.activityDays,
            lastSuccessfulSyncAt: lastSuccessfulSyncAt ?? ownerStatus.lastSuccessfulSyncAt,
            lastErrorCode: errorCode
        )
        let snapshot = ownerStatus
        Task { await publisher.publish(snapshot) }
    }

    private static func validateBeeperToken(_ value: String) throws {
        guard (1 ... 4_096).contains(value.utf8.count),
              value.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7e })
        else { throw BridgeHostError.invalidBeeperCredential }
    }

    private static func validateCRMToken(_ value: String) throws {
        let bytes = Array(value.utf8)
        guard (32 ... 4_096).contains(bytes.count) else {
            throw BridgeHostError.invalidCRMCredential
        }
        var padding = false
        for byte in bytes {
            if byte == 0x3d { padding = true; continue }
            guard !padding,
                  (byte >= 0x41 && byte <= 0x5a) ||
                  (byte >= 0x61 && byte <= 0x7a) ||
                  (byte >= 0x30 && byte <= 0x39) ||
                  [0x2d, 0x2e, 0x5f, 0x7e, 0x2b, 0x2f].contains(byte)
            else { throw BridgeHostError.invalidCRMCredential }
        }
    }

    private static func canonicalOrigin(_ value: String) throws -> CRMOrigin {
        guard let url = URL(string: value) else { throw BridgeFailure.invalidConfiguration }
        return try CRMOrigin(url)
    }
    private static func isMissingConfiguration(_ failure: BridgeHostError) -> Bool {
        switch failure {
        case .missingBeeperCredential, .missingCRMCredential, .missingDestination: true
        default: false
        }
    }
    private static func sanitizedCode(_ error: Error) -> String {
        if let failure = error as? BridgeFailure { return failure.code }
        if let failure = error as? BridgeHostError { return failure.code }
        return BridgeHostError.internalFailure.code
    }
}
