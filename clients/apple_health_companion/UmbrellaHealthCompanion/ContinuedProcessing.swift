import BackgroundTasks
import Foundation

struct ContinuedProcessingProgressTracker: Equatable, Sendable {
    static let minimumInProgressFraction = 0.001
    static let maximumInProgressFraction = 0.999
    static let maximumQueueOnlyFraction = 0.9

    private let initialPendingRecordCount: Int
    private let initialPendingBatchCount: Int
    private let requiresLegacyQueueRecoveryPhase: Bool
    private var completedLegacyQueueRecoveryPhase: Bool
    private(set) var fractionCompleted: Double

    init(startingAt status: SyncStatusSnapshot) {
        initialPendingRecordCount = max(0, status.pendingRecordCount)
        initialPendingBatchCount = max(0, status.pendingBatchCount)
        requiresLegacyQueueRecoveryPhase = (initialPendingRecordCount > 0
            || initialPendingBatchCount > 0)
            && status.determinateImportProgress == nil
            && status.importOpportunityCompletedUnitCount == 0
        completedLegacyQueueRecoveryPhase = false
        fractionCompleted = Self.minimumInProgressFraction
        _ = update(with: status)
    }

    mutating func update(with status: SyncStatusSnapshot) -> Double {
        let queueRecovery = localQueueRecoveryFraction(status)
        let importProgress = truthfulImportProgress(status)
        let truthfulCandidate: Double
        if let queueRecovery {
            if let importProgress {
                truthfulCandidate = min(queueRecovery, importProgress)
            } else {
                truthfulCandidate = min(queueRecovery, Self.maximumQueueOnlyFraction)
            }
        } else {
            truthfulCandidate = importProgress
                ?? Self.minimumInProgressFraction
        }
        fractionCompleted = max(fractionCompleted, Self.clamp(truthfulCandidate))
        if requiresLegacyQueueRecoveryPhase,
           !completedLegacyQueueRecoveryPhase,
           queueRecovery == 1 {
            completedLegacyQueueRecoveryPhase = true
        }
        return fractionCompleted
    }

    private func localQueueRecoveryFraction(_ status: SyncStatusSnapshot) -> Double? {
        var fractions: [Double] = []
        if initialPendingRecordCount > 0 {
            let remaining = min(max(0, status.pendingRecordCount), initialPendingRecordCount)
            fractions.append(
                Double(initialPendingRecordCount - remaining)
                    / Double(initialPendingRecordCount)
            )
        }
        if initialPendingBatchCount > 0 {
            let remaining = min(max(0, status.pendingBatchCount), initialPendingBatchCount)
            fractions.append(
                Double(initialPendingBatchCount - remaining)
                    / Double(initialPendingBatchCount)
            )
        }
        // Requiring progress on both available queue dimensions is deliberately
        // conservative. Newly captured work can hide an older drain, but it can
        // never turn a growing queue into invented forward progress.
        return fractions.min()
    }

    private func truthfulImportProgress(_ status: SyncStatusSnapshot) -> Double? {
        if let determinate = status.determinateImportProgress {
            return determinate
        }
        if requiresLegacyQueueRecoveryPhase, !completedLegacyQueueRecoveryPhase {
            return nil
        }
        // A zero opportunity count cannot distinguish a fresh import from a
        // legacy state whose per-lane progress did not exist yet. Once a lane
        // has durable evidence, however, the fixed lane denominator is real
        // and must conservatively gate recovery of any queue present at start.
        guard status.importOpportunityCompletedUnitCount > 0 else { return nil }
        return status.importOpportunityProgress
    }

    private static func clamp(_ fraction: Double) -> Double {
        guard fraction.isFinite else { return minimumInProgressFraction }
        return min(
            max(fraction, minimumInProgressFraction),
            maximumInProgressFraction
        )
    }
}

final class ContinuedProcessingCompletionGate: @unchecked Sendable {
    private enum State {
        case active
        case expired
        case completed(expired: Bool)
    }

    private let lock = NSLock()
    private var state = State.active

    var isExpired: Bool {
        lock.withLock {
            switch state {
            case .expired, .completed(expired: true): true
            case .active, .completed(expired: false): false
            }
        }
    }

    var isCompleted: Bool {
        lock.withLock {
            if case .completed = state { return true }
            return false
        }
    }

    @discardableResult
    func expire() -> Bool {
        lock.withLock {
            guard case .active = state else { return false }
            state = .expired
            return true
        }
    }

    /// Returns the effective result, or nil when completion already happened.
    func complete(requestedSuccess: Bool) -> Bool? {
        lock.withLock {
            switch state {
            case .active:
                state = .completed(expired: false)
                return requestedSuccess
            case .expired:
                state = .completed(expired: true)
                return false
            case .completed:
                return nil
            }
        }
    }
}

@MainActor
protocol ContinuedProcessingSession: AnyObject {
    var isExpired: Bool { get }

    func setExpirationHandler(_ handler: @escaping @MainActor () -> Void)
    func update(fractionCompleted: Double)
    func advance(completedUnitCount: Int64)
    func complete(success: Bool)
}

@MainActor
protocol ContinuedProcessingScheduling: AnyObject {
    @discardableResult
    func register(
        handler: @escaping @MainActor (any ContinuedProcessingSession) async -> Void
    ) -> Bool

    /// Returns true only when the system accepted a continued-processing request.
    func submit(title: String, subtitle: String) throws -> Bool
    func cancelPending()
}

@MainActor
final class SystemContinuedProcessingScheduler: ContinuedProcessingScheduling {
    private var registered = false
    private var handler: (@MainActor (any ContinuedProcessingSession) async -> Void)?

    private var identifierPrefix: String? {
        Bundle.main.bundleIdentifier.map { "\($0).health-import" }
    }

    private var requestIdentifier: String? {
        identifierPrefix.map { "\($0).manual" }
    }

    @discardableResult
    func register(
        handler: @escaping @MainActor (any ContinuedProcessingSession) async -> Void
    ) -> Bool {
        if registered {
            self.handler = handler
            return true
        }
        self.handler = handler
        guard #available(iOS 26.0, *), let requestIdentifier else {
            registered = true
            return true
        }

        let didRegister = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: requestIdentifier,
            using: .main
        ) { [weak self] task in
            MainActor.assumeIsolated {
                guard let continuedTask = task as? BGContinuedProcessingTask,
                      let self,
                      let handler = self.handler else {
                    task.setTaskCompleted(success: false)
                    return
                }
                let session = SystemContinuedProcessingSession(task: continuedTask)
                Task { @MainActor in
                    await handler(session)
                }
            }
        }
        registered = didRegister
        return didRegister
    }

    func submit(title: String, subtitle: String) throws -> Bool {
        guard #available(iOS 26.0, *), registered, let requestIdentifier else {
            return false
        }
        let request = BGContinuedProcessingTaskRequest(
            identifier: requestIdentifier,
            title: title,
            subtitle: subtitle
        )
        request.strategy = .queue
        try BGTaskScheduler.shared.submit(request)
        return true
    }

    func cancelPending() {
        guard #available(iOS 26.0, *), let requestIdentifier else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: requestIdentifier)
    }
}

@available(iOS 26.0, *)
@MainActor
private final class SystemContinuedProcessingSession: ContinuedProcessingSession {
    private static let totalUnitCount: Int64 = 1_000_000

    private let task: BGContinuedProcessingTask
    private let completionGate = ContinuedProcessingCompletionGate()
    private var expirationHandler: (@MainActor () -> Void)?
    private var maximumCompletedUnitCount: Int64 = 1

    var isExpired: Bool { completionGate.isExpired }

    init(task: BGContinuedProcessingTask) {
        self.task = task
        task.progress.totalUnitCount = Self.totalUnitCount
        task.progress.completedUnitCount = 1
        let completionGate = self.completionGate
        task.expirationHandler = { [weak self, completionGate] in
            guard completionGate.expire() else { return }
            Task { @MainActor [weak self] in
                self?.deliverExpiration()
            }
        }
    }

    func setExpirationHandler(_ handler: @escaping @MainActor () -> Void) {
        expirationHandler = handler
        if isExpired { handler() }
    }

    func update(fractionCompleted: Double) {
        guard !completionGate.isCompleted, fractionCompleted.isFinite else { return }
        let bounded = min(max(fractionCompleted, 0), 0.999)
        let semanticUnitCount = Int64(
            bounded * Double(Self.totalUnitCount)
        )
        maximumCompletedUnitCount = max(maximumCompletedUnitCount, semanticUnitCount)
        task.progress.completedUnitCount = maximumCompletedUnitCount
    }

    func advance(completedUnitCount: Int64) {
        guard !completionGate.isCompleted, completedUnitCount > 0 else { return }
        let maximumInProgress = Self.totalUnitCount - 1
        let available = maximumInProgress - maximumCompletedUnitCount
        guard available > 0 else { return }
        maximumCompletedUnitCount += min(completedUnitCount, available)
        task.progress.completedUnitCount = maximumCompletedUnitCount
    }

    func complete(success: Bool) {
        guard let effectiveSuccess = completionGate.complete(requestedSuccess: success) else {
            return
        }
        if effectiveSuccess {
            task.progress.completedUnitCount = task.progress.totalUnitCount
        }
        task.expirationHandler = nil
        expirationHandler = nil
        task.setTaskCompleted(success: effectiveSuccess)
    }

    private func deliverExpiration() {
        guard completionGate.isExpired else { return }
        expirationHandler?()
    }
}
