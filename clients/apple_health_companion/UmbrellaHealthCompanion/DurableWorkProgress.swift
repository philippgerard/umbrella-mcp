import Foundation

struct DurableWorkProgressSession: Equatable, Sendable {
    fileprivate let id: UUID
}

struct DurableWorkProgressUpdate: Equatable, Sendable {
    let session: DurableWorkProgressSession
    let completedUnitCount: Int64
}

protocol DurableWorkProgressReporting: Sendable {
    /// Reports one completed unit whose durable local checkpoint has already succeeded.
    func reportDurableWorkCompleted()
}

struct NoopDurableWorkProgressReporter: DurableWorkProgressReporting {
    static let shared = NoopDurableWorkProgressReporter()

    func reportDurableWorkCompleted() {}
}

final class DurableWorkProgressRelay: DurableWorkProgressReporting, @unchecked Sendable {
    typealias Observer = @Sendable (DurableWorkProgressUpdate) -> Void

    private struct Observation {
        let session: DurableWorkProgressSession
        let observer: Observer
        var completedUnitCount: Int64
    }

    // Observer delivery is part of the same recursive critical section as the
    // counter update. This keeps cumulative callbacks strictly ordered even
    // when durable checkpoints complete concurrently. Recursive locking keeps
    // the small internal observer contract safe if an observer synchronously
    // inspects or ends its own session.
    private let lock = NSRecursiveLock()
    private var observation: Observation?

    /// Starts a fresh counter and atomically replaces any previous observer.
    /// Starting and ending sessions do not emit synthetic progress callbacks.
    @discardableResult
    func beginSession(observer: @escaping Observer) -> DurableWorkProgressSession {
        let session = DurableWorkProgressSession(id: UUID())
        lock.withLock {
            observation = Observation(
                session: session,
                observer: observer,
                completedUnitCount: 0
            )
        }
        return session
    }

    /// Ends only the matching session so a stale cleanup cannot detach a newer observer.
    @discardableResult
    func endSession(_ session: DurableWorkProgressSession) -> Int64? {
        lock.withLock {
            guard observation?.session == session else { return nil }
            let completedUnitCount = observation?.completedUnitCount
            observation = nil
            return completedUnitCount
        }
    }

    func completedUnitCount(for session: DurableWorkProgressSession) -> Int64? {
        lock.withLock {
            guard observation?.session == session else { return nil }
            return observation?.completedUnitCount
        }
    }

    func reportDurableWorkCompleted() {
        lock.withLock {
            guard var current = observation,
                  current.completedUnitCount < Int64.max else { return }
            current.completedUnitCount += 1
            observation = current
            current.observer(
                DurableWorkProgressUpdate(
                    session: current.session,
                    completedUnitCount: current.completedUnitCount
                )
            )
        }
    }
}
