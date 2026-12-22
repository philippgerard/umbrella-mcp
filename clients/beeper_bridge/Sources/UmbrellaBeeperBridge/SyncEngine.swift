import CryptoKit
import Foundation

public struct BridgeSyncPolicy: Equatable, Sendable {
    public let historyDays: Int
    public let reconciliationDays: Int
    public let maxChatPages: Int
    public let maxMessagePagesPerChat: Int
    public let maxChatsPerRun: Int
    public let maxMessagesPerChat: Int

    public init(
        historyDays: Int = 365,
        reconciliationDays: Int = 30,
        maxChatPages: Int = 50,
        maxMessagePagesPerChat: Int = 500,
        maxChatsPerRun: Int = 5_000,
        maxMessagesPerChat: Int = 50_000
    ) throws {
        guard historyDays > 0, historyDays <= 7_305,
              reconciliationDays > 0, reconciliationDays <= historyDays,
              maxChatPages > 0, maxChatPages <= 100,
              maxMessagePagesPerChat > 0, maxMessagePagesPerChat <= 500,
              maxChatsPerRun > 0, maxChatsPerRun <= BridgeState.maxChats,
              maxMessagesPerChat > 0,
              maxMessagesPerChat <= BridgeState.maxMessageIndexItems
        else { throw BridgeFailure.invalidConfiguration }
        self.historyDays = historyDays
        self.reconciliationDays = reconciliationDays
        self.maxChatPages = maxChatPages
        self.maxMessagePagesPerChat = maxMessagePagesPerChat
        self.maxChatsPerRun = maxChatsPerRun
        self.maxMessagesPerChat = maxMessagesPerChat
    }

    public static var standard: Self { try! Self() }
}

public struct BridgeSyncReport: Equatable, Sendable {
    public var accounts = 0
    public var chats = 0
    public var deferredChats = 0
    public var countedMessages = 0
    public var removedMessages = 0
    public var skippedMessages = 0
    public var acceptedBatches = 0
    public var writerStatus: CRMWriterLeaseStatus?
    public var renewAfterSeconds: Int = 60
}

public struct BridgeWriterLeaseState: Equatable, Sendable {
    public let status: CRMWriterLeaseStatus
    public let epoch: Int
    public let renewAfterSeconds: Int
    public let ownershipChanged: Bool

    public init(
        status: CRMWriterLeaseStatus,
        epoch: Int,
        renewAfterSeconds: Int,
        ownershipChanged: Bool = false
    ) {
        self.status = status
        self.epoch = epoch
        self.renewAfterSeconds = renewAfterSeconds
        self.ownershipChanged = ownershipChanged
    }
}

public struct BridgeLocalStatus: Equatable, Sendable {
    public let enabled: Bool
    public let accounts: Int
    public let pendingBatches: Int
    public let indexedMessages: Int
    public let activityDays: Int
}

public actor BridgeSyncEngine {
    private let beeper: any BeeperAPI
    private let crm: any CRMAPI
    private let store: any BridgeStatePersistence
    private let indexKey: SymmetricKey
    private let indexKeyBinding: String
    private let destinationBinding: String
    private let canonicalDestination: String
    private let policy: BridgeSyncPolicy
    private let retryClock: any BridgeClock
    private let applicationLease: BridgeApplicationLease?
    private let cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter
    private var latestWriterGrant: DurableWriterGrant?
    private var writerGrantLoaded = false

    public init(
        beeper: any BeeperAPI,
        crm: any CRMAPI,
        store: any BridgeStatePersistence,
        stateKey: Data,
        destination: CRMOrigin,
        policy: BridgeSyncPolicy = .standard,
        retryClock: any BridgeClock = SystemBridgeClock()
    ) throws {
        guard stateKey.count == 32 else { throw BridgeFailure.invalidConfiguration }
        let applicationLease = try BridgeApplicationLease.acquireApplicationSupport()
        self.beeper = beeper
        self.crm = crm
        self.store = store
        self.indexKey = BridgeIdentity.indexKey(from: stateKey)
        self.indexKeyBinding = BridgeIdentity.stateKeyBinding(from: stateKey)
        self.destinationBinding = try BridgeIdentity.stateBinding(for: destination.url)
        self.canonicalDestination = destination.url.absoluteString
        self.policy = policy
        self.retryClock = retryClock
        self.applicationLease = applicationLease
        self.cursorDiagnosticEmitter = .osLog
    }

    init(
        ownedLease applicationLease: BridgeApplicationLease,
        beeper: any BeeperAPI,
        crm: any CRMAPI,
        store: any BridgeStatePersistence,
        stateKey: Data,
        destination: CRMOrigin,
        policy: BridgeSyncPolicy = .standard,
        retryClock: any BridgeClock = SystemBridgeClock()
    ) throws {
        guard stateKey.count == 32 else { throw BridgeFailure.invalidConfiguration }
        self.beeper = beeper
        self.crm = crm
        self.store = store
        self.indexKey = BridgeIdentity.indexKey(from: stateKey)
        self.indexKeyBinding = BridgeIdentity.stateKeyBinding(from: stateKey)
        self.destinationBinding = try BridgeIdentity.stateBinding(for: destination.url)
        self.canonicalDestination = destination.url.absoluteString
        self.policy = policy
        self.retryClock = retryClock
        self.applicationLease = applicationLease
        self.cursorDiagnosticEmitter = .osLog
    }

    init(
        testingBeeper beeper: any BeeperAPI,
        crm: any CRMAPI,
        store: any BridgeStatePersistence,
        stateKey: Data,
        destination: CRMOrigin,
        policy: BridgeSyncPolicy = .standard,
        unsafeWithoutProcessLockForTests: Bool,
        retryClock: any BridgeClock = SystemBridgeClock(),
        cursorDiagnosticEmitter: MessageCursorDiagnosticEmitter = .osLog
    ) throws {
        guard unsafeWithoutProcessLockForTests, stateKey.count == 32 else {
            throw BridgeFailure.invalidConfiguration
        }
        self.beeper = beeper
        self.crm = crm
        self.store = store
        self.indexKey = BridgeIdentity.indexKey(from: stateKey)
        self.indexKeyBinding = BridgeIdentity.stateKeyBinding(from: stateKey)
        self.destinationBinding = try BridgeIdentity.stateBinding(for: destination.url)
        self.canonicalDestination = destination.url.absoluteString
        self.policy = policy
        self.retryClock = retryClock
        self.applicationLease = nil
        self.cursorDiagnosticEmitter = cursorDiagnosticEmitter
    }

    init(
        testingLockedBeeper beeper: any BeeperAPI,
        crm: any CRMAPI,
        store: any BridgeStatePersistence,
        stateKey: Data,
        destination: CRMOrigin,
        policy: BridgeSyncPolicy = .standard,
        testingLockFileURL: URL,
        retryClock: any BridgeClock = SystemBridgeClock()
    ) throws {
        guard stateKey.count == 32 else { throw BridgeFailure.invalidConfiguration }
        let applicationLease = try BridgeApplicationLease.acquire(testingFileURL: testingLockFileURL)
        self.beeper = beeper
        self.crm = crm
        self.store = store
        self.indexKey = BridgeIdentity.indexKey(from: stateKey)
        self.indexKeyBinding = BridgeIdentity.stateKeyBinding(from: stateKey)
        self.destinationBinding = try BridgeIdentity.stateBinding(for: destination.url)
        self.canonicalDestination = destination.url.absoluteString
        self.policy = policy
        self.retryClock = retryClock
        self.applicationLease = applicationLease
        self.cursorDiagnosticEmitter = .osLog
    }

    public func activate(consent: BridgeActivationConsent) async throws {
        guard consent.securityModelIdentifier == BridgeSecurityModel.identifier,
              consent.hostBuildIdentifier == BridgeSecurityModel.hostBuildIdentifier
        else {
            throw BridgeFailure.invalidConfiguration
        }
        var state = try await loadState()
        try requireDestination(state, allowUnset: true)
        try requireIndexKey(state, allowUnset: true)
        if state.destinationBinding == nil {
            state.destinationBinding = destinationBinding
            state.configuration = BridgeDurableConfiguration(
                canonicalCRMOrigin: canonicalDestination
            )
        }
        if state.indexKeyBinding == nil { state.indexKeyBinding = indexKeyBinding }
        guard var configuration = state.configuration else {
            throw BridgeFailure.invalidConfiguration
        }
        configuration.revision += 1
        configuration.acceptedSecurityModelIdentifier = consent.securityModelIdentifier
        configuration.acceptedHostBuildIdentifier = consent.hostBuildIdentifier
        configuration.loopbackSourceAccepted = true
        configuration.writerCoordinationAccepted = true
        state.configuration = configuration
        state.syncEnabled = true
        try await saveState(&state)
    }

    public func deactivate() async throws {
        var state = try await loadState()
        try requireDestination(state, allowUnset: true)
        try requireIndexKey(state)
        await releaseWriterLease(using: state)
        state.syncEnabled = false
        state.configuration?.revision += 1
        state.configuration?.clearActivationAcceptance()
        try await saveState(&state)
    }

    public func maintainWriterLease(now: Date = Date()) async throws -> BridgeWriterLeaseState {
        try Task.checkCancellation()
        var state = try await loadState()
        try state.validate()
        try requireDestination(state)
        try requireIndexKey(state)
        guard state.syncEnabled else { throw BridgeFailure.inactive }

        if state.writerGrant == nil {
            try setLatestWriterGrant(
                DurableWriterGrant(grantID: UUID().uuidString.lowercased()),
                in: &state
            )
            try await saveState(&state)
        }
        guard let durable = state.writerGrant else { throw BridgeFailure.invalidState }

        let response: CRMWriterLeaseResponse
        if let epoch = durable.ownedEpoch {
            do {
                response = try await crm.writerLease(CRMWriterLeaseRequest(
                    operation: .renew,
                    grantID: durable.grantID,
                    epoch: epoch
                ))
            } catch BridgeFailure.writerSuperseded {
                try Task.checkCancellation()
                let refreshed = try await loadState()
                guard refreshed.syncEnabled,
                      refreshed.writerGrant?.grantID == durable.grantID
                else { throw BridgeFailure.inactive }
                response = try await crm.writerLease(CRMWriterLeaseRequest(
                    operation: .acquire,
                    grantID: durable.grantID
                ))
            }
        } else {
            response = try await crm.writerLease(CRMWriterLeaseRequest(
                operation: .acquire,
                grantID: durable.grantID
            ))
        }
        try CRMContractValidator.validate(response)

        do {
            let cancelledAfterResponse = Task.isCancelled
            state = try await loadState()
            try state.validate()
            guard var current = state.writerGrant, current.grantID == durable.grantID else {
                throw BridgeFailure.invalidState
            }
            var ownershipChanged = false
            if response.status == .active {
                if let currentEpoch = current.ownedEpoch, response.epoch < currentEpoch {
                    throw BridgeFailure.writerSuperseded
                }
                if current.ownedEpoch != response.epoch {
                    current.ownedEpoch = response.epoch
                    current.reconciliationRequired = true
                    ownershipChanged = true
                }
                try setLatestWriterGrant(current, in: &state)
                try await saveState(&state)
            }
            if cancelledAfterResponse || !state.syncEnabled {
                if cancelledAfterResponse { throw CancellationError() }
                throw BridgeFailure.inactive
            }
            _ = now
            return BridgeWriterLeaseState(
                status: response.status,
                epoch: response.epoch,
                renewAfterSeconds: response.renewAfterSeconds,
                ownershipChanged: ownershipChanged
            )
        } catch {
            if response.status == .active {
                await releaseWriterLease(grantID: durable.grantID, epoch: response.epoch)
            }
            throw error
        }
    }

    public func releaseWriterLease() async {
        guard let state = try? await loadState() else { return }
        await releaseWriterLease(using: state)
    }

    private func releaseWriterLease(using state: BridgeState) async {
        guard let durable = state.writerGrant, let epoch = durable.ownedEpoch else { return }
        await releaseWriterLease(grantID: durable.grantID, epoch: epoch)
    }

    private func releaseWriterLease(grantID: String, epoch: Int) async {
        let crm = self.crm
        await Task.detached {
            _ = try? await crm.writerLease(CRMWriterLeaseRequest(
                operation: .release,
                grantID: grantID,
                epoch: epoch
            ))
        }.value
    }

    public func status() async throws -> BridgeLocalStatus {
        let state = try await loadState()
        try state.validate()
        try requireDestination(state, allowUnset: true)
        try requireIndexKey(state, allowUnset: true)
        return BridgeLocalStatus(
            enabled: state.syncEnabled,
            accounts: state.accounts.count,
            pendingBatches: state.accounts.values.reduce(0) {
                $0 + $1.outbox.count + $1.supersededOutbox.count
            },
            indexedMessages: state.accounts.values.reduce(0) { $0 + $1.messageIndex.count },
            activityDays: state.accounts.values.reduce(0) { $0 + $1.days.count }
        )
    }

    /// After an explicit destination reset, discovers only account metadata and
    /// recovers the server-owned sequence for pristine lanes before any crawl.
    public func prepareForSynchronization() async throws {
        var state = try await loadState()
        try state.validate()
        try requireDestination(state)
        try requireIndexKey(state)
        guard state.syncEnabled else { throw BridgeFailure.inactive }
        guard state.sequenceRecoveryRequired else { return }
        let original = state
        try Task.checkCancellation()
        let selectedAccounts = SourceSelection.accounts(try await beeper.accounts())
        try Task.checkCancellation()
        guard !selectedAccounts.isEmpty else { throw BridgeFailure.retryable(retryAfterSeconds: 60) }

        var changed = false
        for selected in selectedAccounts {
            let account = state.accounts[selected.accountLaneID] ?? AccountSyncState()
            if account.preflightEstablished { continue }
            guard account.days.isEmpty,
                  account.messageIndex.isEmpty,
                  account.chats.isEmpty,
                  account.outbox.isEmpty,
                  account.supersededOutbox.isEmpty,
                  !account.preflightEstablished
            else { throw BridgeFailure.invalidState }
            let remote = try await crm.preflight(accountID: selected.accountLaneID)
            try CRMContractValidator.validate(remote)
            guard TimeZone(identifier: remote.timezone) != nil else {
                throw BridgeFailure.invalidTimezone
            }
            state.accounts[selected.accountLaneID] = AccountSyncState(
                nextSequence: remote.expectedSequence,
                preflightEstablished: true,
                timezoneID: remote.timezone
            )
            changed = true
        }

        guard changed else { return }
        let current = try await loadState()
        guard current == original else { throw BridgeFailure.invalidState }
        // Keep recovery mode durable: disconnected accounts are absent from the
        // metadata discovery result and must be recovered if they appear later.
        try await saveState(&state)
    }

    /// Explicit owner-driven recovery only. It never changes an account that
    /// has local metadata or durable outbox bytes.
    public func recoverEmptyAccountSequence(accountLaneID: String) async throws {
        var state = try await loadState()
        try state.validate()
        try requireDestination(state)
        try requireIndexKey(state)
        let original = state
        let existing = state.accounts[accountLaneID] ?? AccountSyncState()
        guard existing.days.isEmpty,
              existing.messageIndex.isEmpty,
              existing.chats.isEmpty,
              existing.outbox.isEmpty,
              existing.supersededOutbox.isEmpty,
              !existing.preflightEstablished
        else { throw BridgeFailure.invalidState }

        let remote = try await crm.preflight(accountID: accountLaneID)
        try CRMContractValidator.validate(remote)
        state = try await loadState()
        guard state == original else { throw BridgeFailure.invalidState }
        var account = state.accounts[accountLaneID] ?? AccountSyncState()
        guard account.days.isEmpty,
              account.messageIndex.isEmpty,
              account.chats.isEmpty,
              account.outbox.isEmpty,
              account.supersededOutbox.isEmpty,
              !account.preflightEstablished
        else { throw BridgeFailure.invalidState }
        account.nextSequence = remote.expectedSequence
        account.preflightEstablished = true
        account.timezoneID = remote.timezone
        state.accounts[accountLaneID] = account
        try await saveState(&state)
    }

    public func synchronize(now: Date = Date()) async throws -> BridgeSyncReport {
        var report = BridgeSyncReport()
        let initialLease = try await maintainWriterLease(now: now)
        report.writerStatus = initialLease.status
        report.renewAfterSeconds = initialLease.renewAfterSeconds
        guard initialLease.status == .active else { return report }

        var state = try await loadState()
        let initialFence = try activeFence(state, expectedEpoch: initialLease.epoch)
        let initialFlush = try await flushOutboxes(
            state,
            now: now,
            report: &report
        )
        state = initialFlush.state

        if state.writerGrant?.reconciliationRequired == true || initialFlush.requiresReconciliation {
            return try await reconcileAndPublish(
                state: state,
                now: now,
                report: report
            )
        }

        _ = initialFence

        try Task.checkCancellation()
        let sourceAccounts = try await beeper.accounts()
        try Task.checkCancellation()
        let selectedAccounts = SourceSelection.accounts(sourceAccounts)
        report.accounts = selectedAccounts.count

        guard let historyStart = Calendar(identifier: .gregorian).date(
            byAdding: .day,
            value: -policy.historyDays,
            to: now
        ) else { throw BridgeFailure.invalidTimestamp }

        for selected in selectedAccounts {
            let preflight = try await crm.preflight(accountID: selected.accountLaneID)
            var account = state.accounts[selected.accountLaneID] ?? AccountSyncState()
            try establishSequence(account: &account, remote: preflight)
            guard let timezoneID = account.timezoneID,
                  let timezone = TimeZone(identifier: timezoneID)
            else { throw BridgeFailure.invalidTimezone }

            let crawl = try await crawl(
                selected: selected,
                account: account,
                historyStart: historyStart,
                timezone: timezone,
                now: now
            )
            account = crawl.account
            report.chats += crawl.chats
            report.deferredChats += crawl.deferredChats
            report.countedMessages += crawl.summary.counted
            report.removedMessages += crawl.summary.removed
            report.skippedMessages += crawl.summary.skipped
            state.accounts[selected.accountLaneID] = account
            try await saveState(&state)

            let currentLease = try await maintainWriterLease(now: retryClock.now())
            report.writerStatus = currentLease.status
            report.renewAfterSeconds = currentLease.renewAfterSeconds
            guard currentLease.status == .active else { return report }
            state = try await loadState()
            if state.writerGrant?.reconciliationRequired == true {
                return try await reconcileAndPublish(
                    state: state,
                    now: now,
                    report: report
                )
            }
            let fence = try activeFence(state, expectedEpoch: currentLease.epoch)

            while true {
                var current = state.accounts[selected.accountLaneID]!
                let pending = try BatchQueue.enqueueNext(
                    accountLaneID: selected.accountLaneID,
                    timezone: timezone,
                    limits: preflight.limits,
                    fence: fence,
                    excludingDayKeys: crawl.deferredDayKeys,
                    state: &current,
                    now: now
                )
                state.accounts[selected.accountLaneID] = current
                try await saveState(&state)
                guard pending != nil else { break }
                let flush = try await flushOutboxes(state, now: now, report: &report)
                state = flush.state
                if flush.requiresReconciliation {
                    return try await reconcileAndPublish(
                        state: state,
                        now: now,
                        report: report
                    )
                }
            }

            try await saveState(&state)
        }

        state = try await loadState()
        if state.writerGrant?.reconciliationRequired == true {
            return try await reconcileAndPublish(
                state: state,
                now: now,
                report: report
            )
        }
        return report
    }

    private func reconcileAndPublish(
        state input: BridgeState,
        now: Date,
        report inputReport: BridgeSyncReport
    ) async throws -> BridgeSyncReport {
        var state = input
        var report = inputReport
        report.deferredChats = 0
        guard state.writerGrant?.reconciliationRequired == true,
              let reconciliationEpoch = state.writerGrant?.ownedEpoch
        else {
            throw BridgeFailure.invalidState
        }
        try Task.checkCancellation()
        let selectedAccounts = SourceSelection.accounts(try await beeper.accounts())
        try Task.checkCancellation()
        report.accounts = selectedAccounts.count
        guard !selectedAccounts.isEmpty else {
            throw BridgeFailure.retryable(retryAfterSeconds: 60)
        }
        let selectedLanes = Set(selectedAccounts.map(\.accountLaneID))
        let unresolvedLanes = Set(state.accounts.compactMap { lane, account in
            account.sequenceRebaseRequired || !account.supersededOutbox.isEmpty ? lane : nil
        })
        guard unresolvedLanes.isSubset(of: selectedLanes) else {
            throw BridgeFailure.retryable(retryAfterSeconds: 60)
        }
        guard let historyStart = Calendar(identifier: .gregorian).date(
            byAdding: .day,
            value: -policy.historyDays,
            to: now
        ) else { throw BridgeFailure.invalidTimestamp }

        var preflights: [String: CRMPreflightResponse] = [:]
        var reconciliationDeferredChats = 0
        var deferredDayKeysByLane: [String: Set<String>] = [:]
        for selected in selectedAccounts {
            let preflight = try await crm.preflight(accountID: selected.accountLaneID)
            var account = state.accounts[selected.accountLaneID] ?? AccountSyncState()
            try establishSequence(account: &account, remote: preflight)
            guard let timezoneID = account.timezoneID,
                  let timezone = TimeZone(identifier: timezoneID)
            else { throw BridgeFailure.invalidTimezone }
            let crawl = try await crawl(
                selected: selected,
                account: account,
                historyStart: historyStart,
                timezone: timezone,
                now: now
            )
            reconciliationDeferredChats += crawl.deferredChats
            deferredDayKeysByLane[selected.accountLaneID] = crawl.deferredDayKeys
            account = crawl.account
            report.chats += crawl.chats
            report.deferredChats += crawl.deferredChats
            report.countedMessages += crawl.summary.counted
            report.removedMessages += crawl.summary.removed
            report.skippedMessages += crawl.summary.skipped
            state.accounts[selected.accountLaneID] = account
            preflights[selected.accountLaneID] = preflight
            try await saveState(&state)
        }

        let lease = try await maintainWriterLease(now: retryClock.now())
        report.writerStatus = lease.status
        report.renewAfterSeconds = lease.renewAfterSeconds
        guard lease.status == .active else { return report }
        guard lease.epoch == reconciliationEpoch else {
            throw BridgeFailure.retryable(retryAfterSeconds: 5)
        }
        state = try await loadState()
        let fence = try activeFence(state, expectedEpoch: lease.epoch)
        guard state.writerGrant?.reconciliationRequired == true else {
            throw BridgeFailure.invalidState
        }

        for selected in selectedAccounts {
            guard let preflight = preflights[selected.accountLaneID],
                  let timezone = TimeZone(identifier: preflight.timezone)
            else { throw BridgeFailure.invalidState }
            while true {
                var current = state.accounts[selected.accountLaneID] ?? AccountSyncState()
                let pending = try BatchQueue.enqueueNext(
                    accountLaneID: selected.accountLaneID,
                    timezone: timezone,
                    limits: preflight.limits,
                    fence: fence,
                    excludingDayKeys: deferredDayKeysByLane[selected.accountLaneID] ?? [],
                    state: &current,
                    now: now
                )
                state.accounts[selected.accountLaneID] = current
                try await saveState(&state)
                guard pending != nil else { break }
                let flush = try await flushOutboxes(state, now: now, report: &report)
                state = flush.state
                if flush.requiresReconciliation {
                    throw BridgeFailure.retryable(retryAfterSeconds: 5)
                }
            }
        }
        // Completed chats may publish their incomplete-coverage updates, but a
        // deferred peer's aggregate rows remain dirty: two source chat IDs can
        // contribute to one CRM identity/day, so publishing the completed chat
        // alone could replace a fuller row from the previous writer. Keep the
        // durable flag set so every later run retries the missing chat before
        // this writer claims a fully reconciled handoff.
        if reconciliationDeferredChats > 0 {
            for (lane, account) in state.accounts {
                let unresolvedDayKeys = Set(
                    account.supersededOutbox.flatMap(\.remainingDayKeys)
                )
                guard unresolvedDayKeys.isSubset(of: deferredDayKeysByLane[lane] ?? []) else {
                    throw BridgeFailure.retryable(retryAfterSeconds: 5)
                }
            }
            guard state.writerGrant?.ownedEpoch == reconciliationEpoch,
                  state.writerGrant?.reconciliationRequired == true
            else { throw BridgeFailure.retryable(retryAfterSeconds: 5) }
            return report
        }
        guard state.accounts.values.allSatisfy({ $0.supersededOutbox.isEmpty }) else {
            throw BridgeFailure.retryable(retryAfterSeconds: 5)
        }
        try mergeLatestWriterGrant(into: &state)
        guard var grant = state.writerGrant else { throw BridgeFailure.invalidState }
        guard grant.ownedEpoch == reconciliationEpoch,
              grant.reconciliationRequired
        else { throw BridgeFailure.retryable(retryAfterSeconds: 5) }
        grant.reconciliationRequired = false
        try setLatestWriterGrant(grant, in: &state)
        try await saveState(&state)
        return report
    }

    private func activeFence(_ state: BridgeState, expectedEpoch: Int) throws -> CRMWriterFence {
        guard let grant = state.writerGrant,
              grant.ownedEpoch == expectedEpoch,
              !grant.grantID.isEmpty
        else { throw BridgeFailure.writerSuperseded }
        return CRMWriterFence(grantID: grant.grantID, epoch: expectedEpoch)
    }

    private func establishSequence(
        account: inout AccountSyncState,
        remote: CRMPreflightResponse
    ) throws {
        try CRMContractValidator.validate(remote)
        guard TimeZone(identifier: remote.timezone) != nil else {
            throw BridgeFailure.invalidTimezone
        }
        if let pinned = account.timezoneID {
            guard pinned == remote.timezone else { throw BridgeFailure.invalidTimezone }
        } else {
            guard account.sequenceRebaseRequired ||
                (account.days.isEmpty && account.messageIndex.isEmpty && account.outbox.isEmpty &&
                    account.supersededOutbox.isEmpty)
            else {
                throw BridgeFailure.invalidTimezone
            }
            account.timezoneID = remote.timezone
        }
        if account.sequenceRebaseRequired {
            guard account.outbox.isEmpty else { throw BridgeFailure.invalidState }
            account.nextSequence = remote.expectedSequence
            account.preflightEstablished = true
            account.sequenceRebaseRequired = false
            return
        }
        if account.preflightEstablished {
            guard remote.expectedSequence == account.nextSequence else {
                throw BridgeFailure.sequenceConflict
            }
            return
        }

        guard account.nextSequence == 1,
              account.days.isEmpty,
              account.messageIndex.isEmpty,
              account.chats.isEmpty,
              account.outbox.isEmpty,
              account.supersededOutbox.isEmpty,
              remote.expectedSequence == 1
        else { throw BridgeFailure.sequenceConflict }
        account.preflightEstablished = true
    }

    /// The full crawl deliberately yields while reading Beeper, while the
    /// lightweight heartbeat may acquire a newer epoch in the meantime. Keep
    /// the newest grant observation actor-local and merge it into every
    /// whole-state save so a stale crawl snapshot cannot erase fencing state.
    private func loadState() async throws -> BridgeState {
        var state = try await store.load()
        try mergeLatestWriterGrant(into: &state)
        return state
    }

    private func saveState(_ state: inout BridgeState) async throws {
        try mergeLatestWriterGrant(into: &state)
        try state.validate()
        try await store.save(state)
    }

    private func mergeLatestWriterGrant(into state: inout BridgeState) throws {
        guard writerGrantLoaded else {
            latestWriterGrant = state.writerGrant
            writerGrantLoaded = true
            return
        }

        switch (latestWriterGrant, state.writerGrant) {
        case (nil, nil):
            break
        case let (latest?, persisted?):
            guard latest.grantID == persisted.grantID else {
                throw BridgeFailure.invalidState
            }
            state.writerGrant = latest
        case let (latest?, nil):
            state.writerGrant = latest
        case (nil, _?):
            throw BridgeFailure.invalidState
        }
    }

    private func setLatestWriterGrant(
        _ grant: DurableWriterGrant,
        in state: inout BridgeState
    ) throws {
        if let latest = latestWriterGrant {
            guard latest.grantID == grant.grantID else { throw BridgeFailure.invalidState }
            if let latestEpoch = latest.ownedEpoch, let nextEpoch = grant.ownedEpoch {
                guard nextEpoch >= latestEpoch else { throw BridgeFailure.writerSuperseded }
            }
        }
        latestWriterGrant = grant
        writerGrantLoaded = true
        state.writerGrant = grant
    }

    private func requireDestination(_ state: BridgeState, allowUnset: Bool = false) throws {
        let configured = state.destinationBinding == destinationBinding &&
            state.configuration?.canonicalCRMOrigin == canonicalDestination
        let pristine = allowUnset && state.destinationBinding == nil && state.configuration == nil &&
            state.accounts.isEmpty && !state.syncEnabled
        guard configured || pristine
        else {
            throw BridgeFailure.invalidConfiguration
        }
    }

    private func requireIndexKey(_ state: BridgeState, allowUnset: Bool = false) throws {
        guard state.indexKeyBinding == indexKeyBinding ||
            (allowUnset && state.indexKeyBinding == nil && state.accounts.isEmpty)
        else { throw BridgeFailure.invalidState }
    }

    private struct FlushResult {
        var state: BridgeState
        var requiresReconciliation: Bool
    }

    private func flushOutboxes(
        _ input: BridgeState,
        now: Date,
        report: inout BridgeSyncReport
    ) async throws -> FlushResult {
        var state = input
        var requiresReconciliation = false
        for accountLaneID in state.accounts.keys.sorted() {
            while var account = state.accounts[accountLaneID], let head = account.outbox.first {
                if let retryAt = head.retryNotBefore, retryAt > now {
                    let seconds = min(3_600, max(1, Int(retryAt.timeIntervalSince(now).rounded(.up))))
                    throw BridgeFailure.retryable(retryAfterSeconds: seconds)
                }

                do {
                    let frozenFence: CRMWriterFence?
                    if let grantID = head.writerGrantID, let epoch = head.writerEpoch {
                        frozenFence = CRMWriterFence(grantID: grantID, epoch: epoch)
                    } else {
                        frozenFence = nil
                    }
                    let receipt = try await crm.submit(body: head.body, fence: frozenFence)
                    try BatchQueue.accept(receipt, state: &account)
                    state.accounts[accountLaneID] = account
                    try await saveState(&state)
                    report.acceptedBatches += 1
                } catch let failure as BridgeFailure {
                    if failure == .writerFenceRequired || failure == .invalidWriterFence ||
                        failure == .writerSuperseded {
                        account.outbox.removeFirst()
                        guard state.accounts.values.reduce(0, {
                            $0 + $1.supersededOutbox.count
                        }) < BridgeState.maxOutboxItems else {
                            throw BridgeFailure.stateCapacity
                        }
                        account.supersededOutbox.append(SupersededBatch(pending: head))
                        account.sequenceRebaseRequired = true
                        for key in head.affectedDayRevisions.keys {
                            account.days[key]?.dirty = true
                            account.days[key]?.exported = true
                        }
                        state.accounts[accountLaneID] = account
                        try mergeLatestWriterGrant(into: &state)
                        guard var grant = state.writerGrant else {
                            throw BridgeFailure.invalidState
                        }
                        grant.reconciliationRequired = true
                        try setLatestWriterGrant(grant, in: &state)
                        try await saveState(&state)
                        requiresReconciliation = true
                        break
                    }
                    guard case let .retryable(hint) = failure else { throw failure }
                    var retrying = head
                    retrying.attemptCount = min(100, retrying.attemptCount + 1)
                    let exponent = min(9, max(0, retrying.attemptCount - 1))
                    let backoff = min(3_600, 5 * (1 << exponent))
                    let delay = max(backoff, hint ?? 0)
                    let failedAt = retryClock.now()
                    retrying.retryNotBefore = failedAt.addingTimeInterval(TimeInterval(delay))
                    account.outbox[0] = retrying
                    state.accounts[accountLaneID] = account
                    try await saveState(&state)
                    throw BridgeFailure.retryable(retryAfterSeconds: delay)
                }
            }
        }
        return FlushResult(state: state, requiresReconciliation: requiresReconciliation)
    }

    private struct ActivityIdentityLane: Hashable {
        let network: String
        let peerID: String
    }

    private struct CrawlResult {
        var account: AccountSyncState
        var chats: Int
        var deferredChats: Int
        var deferredDayKeys: Set<String>
        var summary: AggregationSummary
    }

    private struct ChatDiscovery {
        var candidateIDs = Set<String>()
        var chatIDs = Set<String>()
        var details: [String: BeeperChat] = [:]
        var mergedParents: [String: Set<String>] = [:]

        mutating func reserve(_ chatID: String, maximum: Int) throws {
            guard BridgeValidation.boundedOpaqueSourceID(chatID) != nil else {
                throw BridgeFailure.unexpectedResponse
            }
            candidateIDs.insert(chatID)
            guard candidateIDs.count <= maximum else {
                throw BridgeFailure.sourceCrawl(.chatCountCapacity)
            }
        }
    }

    private func discoverChats(
        accountID: String,
        historyStart: Date
    ) async throws -> ChatDiscovery {
        var discovery = ChatDiscovery()
        var cursor: String?
        var seenCursors = Set<Data>()

        for pageNumber in 0 ..< policy.maxChatPages {
            try Task.checkCancellation()
            let page = try await beeper.searchDirectChats(
                accountID: accountID,
                activeAfter: historyStart,
                cursor: cursor
            )
            try Task.checkCancellation()
            for chat in page.items {
                try Task.checkCancellation()
                try await discoverChat(chat, accountID: accountID, discovery: &discovery)
            }
            guard page.hasMore else { break }
            let next = try requiredCursor(
                page.oldestCursor,
                missing: .chatCursorMissing,
                capacity: .chatCursorCapacity
            )
            guard seenCursors.insert(Data(next.utf8)).inserted else {
                throw BridgeFailure.sourceCrawl(.chatCursorStalled)
            }
            guard pageNumber + 1 < policy.maxChatPages else {
                throw BridgeFailure.sourceCrawl(.chatPageCapacity)
            }
            cursor = next
        }
        return discovery
    }

    private func discoverChat(
        _ chat: BeeperChat,
        accountID: String,
        discovery: inout ChatDiscovery
    ) async throws {
        try discovery.reserve(chat.id, maximum: policy.maxChatsPerRun)
        guard chat.type == "single" else { throw BridgeFailure.unexpectedResponse }
        guard let merge = chat.merge else {
            guard chat.accountID == accountID,
                  discovery.mergedParents[chat.id] == nil
            else { throw BridgeFailure.unexpectedResponse }
            discovery.chatIDs.insert(chat.id)
            return
        }

        // Search replaces member chats with their merged parent even when the
        // parent belongs to another account. The parent has no messages; only
        // its explicitly linked, same-account direct members may be scanned.
        guard chat.mergedIntoChatID == nil,
              !merge.chatIDs.isEmpty,
              !merge.chatIDs.contains(chat.id),
              !discovery.chatIDs.contains(chat.id),
              discovery.details[chat.id] == nil
        else { throw BridgeFailure.unexpectedResponse }
        guard merge.chatIDs.count <= policy.maxChatsPerRun else {
            throw BridgeFailure.sourceCrawl(.chatCountCapacity)
        }
        let memberIDs = Set(merge.chatIDs)
        for memberID in memberIDs {
            try Task.checkCancellation()
            try discovery.reserve(memberID, maximum: policy.maxChatsPerRun)
            guard discovery.mergedParents[memberID] == nil else {
                throw BridgeFailure.unexpectedResponse
            }
        }
        if let previous = discovery.mergedParents[chat.id] {
            guard previous == memberIDs else { throw BridgeFailure.unexpectedResponse }
            return
        }
        discovery.mergedParents[chat.id] = memberIDs

        for memberID in memberIDs.sorted() {
            try Task.checkCancellation()
            let member: BeeperChat
            if let cached = discovery.details[memberID] {
                member = cached
            } else {
                member = try await beeper.chat(id: memberID)
                try Task.checkCancellation()
                discovery.details[memberID] = member
            }
            guard member.id == memberID,
                  member.merge == nil,
                  member.mergedIntoChatID == chat.id
            else { throw BridgeFailure.unexpectedResponse }
            if member.accountID == accountID, member.type == "single" {
                discovery.chatIDs.insert(memberID)
            }
        }
    }

    private func crawl(
        selected: SelectedBeeperAccount,
        account input: AccountSyncState,
        historyStart: Date,
        timezone: TimeZone,
        now: Date
    ) async throws -> CrawlResult {
        var account = input
        guard account.outbox.isEmpty else { throw BridgeFailure.invalidState }
        let discovery = try await discoverChats(
            accountID: selected.account.accountID,
            historyStart: historyStart
        )

        var totalSummary = AggregationSummary()
        var processedChats = 0
        var deferredChats = 0
        var deferredIdentityLanes = Set<ActivityIdentityLane>()
        for chatID in discovery.chatIDs.sorted() {
            try Task.checkCancellation()
            let chat: BeeperChat
            if let cached = discovery.details[chatID] {
                chat = cached
            } else {
                chat = try await beeper.chat(id: chatID)
            }
            try Task.checkCancellation()
            guard chat.id == chatID,
                  chat.accountID == selected.account.accountID,
                  chat.type == "single",
                  chat.merge == nil
            else { throw BridgeFailure.unexpectedResponse }
            let peer: PeerProfile
            do {
                peer = try SourceSelection.directPeer(chat: chat, account: selected.account)
            } catch BridgeFailure.ambiguousPeer {
                continue
            }
            let locatorKey = BridgeIdentity.chatFingerprint(
                accountLaneID: selected.accountLaneID,
                chatID: chat.id,
                indexKey: indexKey
            )
            let stored = account.chats[locatorKey]
            let previous = stored?.routingAccountID == selected.account.accountID ? stored : nil
            let scan = try await scanMessages(
                chat: chat,
                selected: selected,
                peer: peer,
                locator: previous,
                historyStart: historyStart,
                timezone: timezone,
                now: now,
                account: account
            )
            if scan.historyDeferred {
                deferredChats += 1
                deferredIdentityLanes.insert(ActivityIdentityLane(
                    network: selected.network.rawValue,
                    peerID: peer.id
                ))
                continue
            }
            account = scan.account
            totalSummary.counted += scan.summary.counted
            totalSummary.removed += scan.summary.removed
            totalSummary.skipped += scan.summary.skipped
            account.chats[locatorKey] = ChatSyncLocator(
                chatID: chat.id,
                routingAccountID: selected.account.accountID,
                newestCursor: scan.newestCursor,
                lastScannedAtUTC: BridgeDates.iso8601(now)
            )
            guard account.chats.count <= BridgeState.maxChats else {
                throw BridgeFailure.sourceCrawl(.chatCountCapacity)
            }
            guard account.messageIndex.count <= BridgeState.maxMessageIndexItems else {
                throw BridgeFailure.sourceCrawl(.messageIndexCapacity)
            }
            processedChats += 1
        }

        let deferredDayKeys = Set(account.days.compactMap { dayKey, day in
            deferredIdentityLanes.contains(ActivityIdentityLane(
                network: day.network,
                peerID: day.peerID
            )) ? dayKey : nil
        })
        return CrawlResult(
            account: account,
            chats: processedChats,
            deferredChats: deferredChats,
            deferredDayKeys: deferredDayKeys,
            summary: totalSummary
        )
    }

    private struct MessageScanResult {
        var account: AccountSyncState
        var newestCursor: String?
        var summary: AggregationSummary
        var historyDeferred: Bool
    }

    private func scanMessages(
        chat: BeeperChat,
        selected: SelectedBeeperAccount,
        peer: PeerProfile,
        locator: ChatSyncLocator?,
        historyStart: Date,
        timezone: TimeZone,
        now: Date,
        account input: AccountSyncState
    ) async throws -> MessageScanResult {
        if locator?.newestCursor != nil, validCursor(locator?.newestCursor) == nil {
            throw BridgeFailure.invalidState
        }
        let first = try await scanPass(
            chat: chat,
            selected: selected,
            peer: peer,
            startingCursor: locator?.newestCursor,
            direction: locator?.newestCursor == nil ? nil : "after",
            diagnosticPass: locator?.newestCursor == nil ? .initialHistory : .incrementalAfter,
            cutoff: locator?.newestCursor == nil ? historyStart : nil,
            timezone: timezone,
            now: now,
            maximumMessages: policy.maxMessagesPerChat,
            maximumPages: policy.maxMessagePagesPerChat,
            account: input
        )
        guard locator?.newestCursor != nil else {
            return MessageScanResult(
                account: first.account,
                newestCursor: first.newestCursor,
                summary: first.summary,
                historyDeferred: first.historyDeferred
            )
        }

        let unanchoredStart: Date
        let unanchoredPass: MessageCursorDiagnosticPass
        if first.requiresHistoryRebase {
            unanchoredStart = historyStart
            unanchoredPass = .initialHistory
        } else {
            guard let overlapStart = Calendar(identifier: .gregorian).date(
                byAdding: .day,
                value: -policy.reconciliationDays,
                to: now
            ) else { throw BridgeFailure.invalidTimestamp }
            unanchoredStart = overlapStart
            unanchoredPass = .reconciliationBefore
        }
        let remaining = policy.maxMessagesPerChat - first.messageCount
        guard remaining > 0 else {
            throw BridgeFailure.sourceCrawl(.messageCountCapacity)
        }
        let remainingPages = policy.maxMessagePagesPerChat - first.pageCount
        guard remainingPages > 0 else {
            throw BridgeFailure.sourceCrawl(.messagePageCapacity)
        }
        let unanchored = try await scanPass(
            chat: chat,
            selected: selected,
            peer: peer,
            startingCursor: nil,
            direction: nil,
            diagnosticPass: unanchoredPass,
            cutoff: unanchoredStart,
            timezone: timezone,
            now: now,
            maximumMessages: remaining,
            maximumPages: remainingPages,
            account: first.account
        )
        if unanchored.historyDeferred {
            return MessageScanResult(
                account: input,
                newestCursor: locator?.newestCursor,
                summary: AggregationSummary(),
                historyDeferred: true
            )
        }
        var combined = first.summary
        combined.counted += unanchored.summary.counted
        combined.removed += unanchored.summary.removed
        combined.skipped += unanchored.summary.skipped
        return MessageScanResult(
            account: unanchored.account,
            newestCursor: unanchored.newestCursor ?? first.newestCursor,
            summary: combined,
            historyDeferred: false
        )
    }

    private struct MessagePassResult {
        var account: AccountSyncState
        var newestCursor: String?
        var summary: AggregationSummary
        var messageCount: Int
        var pageCount: Int
        var requiresHistoryRebase: Bool
        var historyDeferred: Bool
    }

    private func scanPass(
        chat: BeeperChat,
        selected: SelectedBeeperAccount,
        peer: PeerProfile,
        startingCursor: String?,
        direction initialDirection: String?,
        diagnosticPass: MessageCursorDiagnosticPass,
        cutoff: Date?,
        timezone: TimeZone,
        now: Date,
        maximumMessages: Int,
        maximumPages: Int,
        account input: AccountSyncState
    ) async throws -> MessagePassResult {
        var account = input
        var requestCursor = startingCursor
        var direction = initialDirection
        var newestCursor = startingCursor
        var summary = AggregationSummary()
        var messageCount = 0
        var pageCount = 0
        var requiresHistoryRebase = false
        var historyDeferred = false
        var seenCursors = Set<Data>()
        if let startingCursor { seenCursors.insert(Data(startingCursor.utf8)) }

        for pageNumber in 0 ..< maximumPages {
            try Task.checkCancellation()
            var page = try await beeper.messages(
                chatID: chat.id,
                cursor: requestCursor,
                direction: direction
            )
            try Task.checkCancellation()
            pageCount += 1
            // Beeper can return the empty-page anomaly anywhere in a backward
            // history or reconciliation traversal. Retry the exact request once;
            // if it remains contradictory, defer this chat without advancing its
            // saved state. Other chats can continue while a later run retries it.
            if isEmptyBackwardPage(
                page,
                pass: diagnosticPass,
                pageIndex: pageNumber,
                requestCursor: requestCursor,
                direction: direction
            ) {
                guard pageCount < maximumPages else {
                    throw BridgeFailure.sourceCrawl(.messagePageCapacity)
                }
                try Task.checkCancellation()
                page = try await beeper.messages(
                    chatID: chat.id,
                    cursor: requestCursor,
                    direction: direction
                )
                try Task.checkCancellation()
                pageCount += 1
                if isEmptyBackwardPage(
                    page,
                    pass: diagnosticPass,
                    pageIndex: pageNumber,
                    requestCursor: requestCursor,
                    direction: direction
                ) {
                    historyDeferred = true
                    break
                }
            }
            // Beeper can report older backfill as hasMore on an empty after page.
            // Retry once. A fresh continuation has a verified checkpoint; only
            // an empty first request needs the legacy-anchor history rebase.
            if isEmptyIncrementalAfterPage(
                page,
                pass: diagnosticPass,
                requestCursor: requestCursor,
                direction: direction
            ) {
                guard pageCount < maximumPages else {
                    throw BridgeFailure.sourceCrawl(.messagePageCapacity)
                }
                try Task.checkCancellation()
                page = try await beeper.messages(
                    chatID: chat.id,
                    cursor: requestCursor,
                    direction: direction
                )
                try Task.checkCancellation()
                pageCount += 1
                if isEmptyIncrementalAfterPage(
                    page,
                    pass: diagnosticPass,
                    requestCursor: requestCursor,
                    direction: direction
                ) {
                    requiresHistoryRebase = pageNumber == 0
                    break
                }
            }
            messageCount += page.items.count
            guard messageCount <= maximumMessages else {
                throw BridgeFailure.sourceCrawl(.messageCountCapacity)
            }
            guard page.items.allSatisfy({
                $0.accountID == selected.account.accountID && $0.chatID == chat.id
            }) else { throw BridgeFailure.unexpectedResponse }

            let projected = cutoff.map { boundary in
                page.items.filter { message in
                    guard let timestamp = BridgeDates.parse(message.timestamp) else { return true }
                    return timestamp >= boundary
                }
            } ?? page.items
            let pageSummary = MessageAggregator.apply(
                messages: projected,
                chatID: chat.id,
                account: selected.account,
                accountLaneID: selected.accountLaneID,
                network: selected.network,
                peer: peer,
                timezone: timezone,
                indexKey: indexKey,
                now: now,
                state: &account
            )
            summary.counted += pageSummary.counted
            summary.removed += pageSummary.removed
            summary.skipped += pageSummary.skipped

            let needsCheckpoint = (initialDirection == "after" || pageNumber == 0) &&
                (!page.items.isEmpty || page.hasMore)
            if needsCheckpoint {
                let fallback = initialDirection == "after"
                    ? page.items.last?.sortKey
                    : page.items.first?.sortKey
                newestCursor = try resolveMessageCursor(
                    explicit: page.newestCursor,
                    fallback: fallback,
                    pass: diagnosticPass,
                    site: .checkpoint,
                    pageIndex: pageNumber,
                    requestCursor: requestCursor,
                    page: page
                )
            }
            let crossedBoundary = cutoff.map { boundary in
                page.items.contains { message in
                    guard let timestamp = BridgeDates.parse(message.timestamp) else { return false }
                    return timestamp < boundary
                }
            } ?? false
            if !page.hasMore || crossedBoundary { break }

            let explicit = direction == "after" ? page.newestCursor : page.oldestCursor
            let validated = try resolveMessageCursor(
                explicit: explicit,
                fallback: page.items.last?.sortKey,
                pass: diagnosticPass,
                site: .continuation,
                pageIndex: pageNumber,
                requestCursor: requestCursor,
                page: page
            )
            guard seenCursors.insert(Data(validated.utf8)).inserted else {
                emitMessageCursorDiagnostic(
                    failure: .stalled,
                    pass: diagnosticPass,
                    site: .continuation,
                    pageIndex: pageNumber,
                    requestCursor: requestCursor,
                    page: page
                )
                throw BridgeFailure.sourceCrawl(.messageCursorStalled)
            }
            guard pageCount < maximumPages else {
                throw BridgeFailure.sourceCrawl(.messagePageCapacity)
            }
            requestCursor = validated
            direction = direction == "after" ? "after" : "before"
        }

        return MessagePassResult(
            account: account,
            newestCursor: newestCursor,
            summary: summary,
            messageCount: messageCount,
            pageCount: pageCount,
            requiresHistoryRebase: requiresHistoryRebase,
            historyDeferred: historyDeferred
        )
    }

    private func isEmptyBackwardPage(
        _ page: BeeperMessagePage,
        pass: MessageCursorDiagnosticPass,
        pageIndex: Int,
        requestCursor: String?,
        direction: String?
    ) -> Bool {
        guard pass == .initialHistory || pass == .reconciliationBefore,
              page.items.isEmpty,
              page.hasMore,
              page.oldestCursor?.isEmpty != false,
              page.newestCursor?.isEmpty != false
        else { return false }
        if pageIndex == 0 {
            return requestCursor == nil && direction == nil
        }
        guard direction == "before",
              let requestCursor,
              BridgeValidation.cursor(requestCursor) != nil
        else { return false }
        return true
    }

    private func isEmptyIncrementalAfterPage(
        _ page: BeeperMessagePage,
        pass: MessageCursorDiagnosticPass,
        requestCursor: String?,
        direction: String?
    ) -> Bool {
        guard pass == .incrementalAfter,
              direction == "after",
              let requestCursor,
              BridgeValidation.cursor(requestCursor) != nil,
              page.items.isEmpty,
              page.hasMore,
              page.oldestCursor?.isEmpty != false,
              page.newestCursor?.isEmpty != false
        else { return false }
        return true
    }

    private func validCursor(_ value: String?) -> String? {
        guard let value,
              BridgeValidation.cursor(value) != nil
        else { return nil }
        return value
    }

    private func requiredCursor(
        _ value: String?,
        missing: BridgeSourceCrawlFailure,
        capacity: BridgeSourceCrawlFailure
    ) throws -> String {
        guard let value, !value.isEmpty else {
            throw BridgeFailure.sourceCrawl(missing)
        }
        guard BridgeValidation.cursor(value) != nil else {
            throw BridgeFailure.sourceCrawl(capacity)
        }
        return value
    }

    private func requiredMessageCursor(explicit: String?, fallback: String?) throws -> String {
        if let explicit, !explicit.isEmpty {
            return try requiredCursor(
                explicit,
                missing: .messageCursorMissing,
                capacity: .messageCursorCapacity
            )
        }
        return try requiredCursor(
            fallback,
            missing: .messageCursorMissing,
            capacity: .messageCursorCapacity
        )
    }

    private func resolveMessageCursor(
        explicit: String?,
        fallback: String?,
        pass: MessageCursorDiagnosticPass,
        site: MessageCursorDiagnosticSite,
        pageIndex: Int,
        requestCursor: String?,
        page: BeeperMessagePage
    ) throws -> String {
        do {
            return try requiredMessageCursor(explicit: explicit, fallback: fallback)
        } catch {
            if let bridgeFailure = error as? BridgeFailure,
               let failure = MessageCursorDiagnosticFailure(bridgeFailure)
            {
                emitMessageCursorDiagnostic(
                    failure: failure,
                    pass: pass,
                    site: site,
                    pageIndex: pageIndex,
                    requestCursor: requestCursor,
                    page: page
                )
            }
            throw error
        }
    }

    private func emitMessageCursorDiagnostic(
        failure: MessageCursorDiagnosticFailure,
        pass: MessageCursorDiagnosticPass,
        site: MessageCursorDiagnosticSite,
        pageIndex: Int,
        requestCursor: String?,
        page: BeeperMessagePage
    ) {
        cursorDiagnosticEmitter.emit(.make(
            failure: failure,
            pass: pass,
            site: site,
            pageIndex: pageIndex,
            requestCursor: requestCursor,
            page: page
        ))
    }

}
