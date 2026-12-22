import Foundation

public enum BatchQueue {
    public static func enqueueNext(
        accountLaneID: String,
        timezone: TimeZone,
        limits: CRMIntakeLimits,
        fence: CRMWriterFence,
        excludingDayKeys: Set<String> = [],
        state: inout AccountSyncState,
        now: Date = Date(),
        batchID: String = UUID().uuidString.lowercased()
    ) throws -> PendingBatch? {
        guard state.outbox.isEmpty,
              BridgeValidation.opaqueID(accountLaneID, maxBytes: 256) != nil,
              BridgeValidation.opaqueID(batchID, maxBytes: 128) != nil,
              BridgeState.validWriterGrantID(fence.grantID),
              fence.epoch > 0,
              limits.maxBatchBytes > 0,
              limits.maxIdentities > 0,
              limits.maxActivityDays > 0,
              limits.maxDailyCount > 0,
              limits.maxCoverageDays > 0
        else { throw BridgeFailure.invalidState }

        for key in state.days.keys {
            if let day = state.days[key], day.dirty, day.totalCount == 0, !day.exported {
                state.days.removeValue(forKey: key)
            }
        }

        let dirtyCandidates = state.days
            .filter {
                $0.value.dirty &&
                    ($0.value.totalCount > 0 || $0.value.exported) &&
                    !excludingDayKeys.contains($0.key)
            }
            .sorted {
                ($0.value.localDate, $0.value.network, $0.value.peerID, $0.key) <
                    ($1.value.localDate, $1.value.network, $1.value.peerID, $1.key)
            }
        guard !dirtyCandidates.isEmpty else { return nil }

        let candidates = try dirtyCandidates.filter {
            let bounds = try BridgeDates.dayBounds($0.value.localDate, timezone: timezone)
            return bounds.1 <= now.addingTimeInterval(86_400)
        }
        guard !candidates.isEmpty else { return nil }

        var selected: [(key: String, value: DailyAggregate)] = []
        var lanes = Set<String>()
        let firstDate = try localDate(candidates[0].value.localDate)

        for candidate in candidates {
            let candidateDate = try localDate(candidate.value.localDate)
            let coverageDays = Calendar(identifier: .gregorian)
                .dateComponents([.day], from: firstDate, to: candidateDate).day ?? Int.max
            if coverageDays >= limits.maxCoverageDays { break }

            let lane = "\(candidate.value.network)\0\(candidate.value.peerID)"
            let addsLane = !lanes.contains(lane)
            if selected.count >= limits.maxActivityDays ||
                (addsLane && lanes.count >= limits.maxIdentities) {
                break
            }
            guard candidate.value.inboundCount >= 0,
                  candidate.value.outboundCount >= 0,
                  candidate.value.inboundCount <= limits.maxDailyCount,
                  candidate.value.outboundCount <= limits.maxDailyCount,
                  candidate.value.totalCount <= limits.maxDailyCount
            else { throw BridgeFailure.invalidState }

            selected.append(candidate)
            lanes.insert(lane)
        }
        guard !selected.isEmpty else { throw BridgeFailure.stateCapacity }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var chosen = selected

        while !chosen.isEmpty {
            let batch = try makeBatch(
                accountLaneID: accountLaneID,
                batchID: batchID,
                sequence: state.nextSequence,
                timezone: timezone,
                selected: chosen
            )
            let body: Data
            do {
                body = try encoder.encode(batch)
            } catch {
                throw BridgeFailure.invalidState
            }

            if body.count <= limits.maxBatchBytes {
                let revisions = Dictionary(uniqueKeysWithValues: chosen.map {
                    ($0.key, $0.value.revision)
                })
                let pending = PendingBatch(
                    accountLaneID: accountLaneID,
                    batchID: batchID,
                    sequence: state.nextSequence,
                    body: body,
                    identityCount: batch.identities.count,
                    activityDayCount: batch.activityDays.count,
                    affectedDayRevisions: revisions,
                    writerGrantID: fence.grantID,
                    writerEpoch: fence.epoch
                )
                state.outbox.append(pending)
                for key in revisions.keys { state.days[key]?.dirty = false }
                return pending
            }
            chosen.removeLast()
        }

        throw BridgeFailure.stateCapacity
    }

    public static func accept(_ receipt: CRMReceipt, state: inout AccountSyncState) throws {
        guard let head = state.outbox.first,
              receipt.accepted,
              receipt.sequence == head.sequence,
              receipt.identityCount == head.identityCount,
              receipt.activityDayCount == head.activityDayCount,
              receipt.operation == "accepted" || receipt.operation == "duplicate",
              UUID(uuidString: receipt.receiptID) != nil
        else { throw BridgeFailure.unexpectedResponse }

        state.outbox.removeFirst()
        state.nextSequence = head.sequence + 1
        for (key, exportedRevision) in head.affectedDayRevisions {
            guard var day = state.days[key] else { continue }
            if day.revision == exportedRevision, day.totalCount == 0 {
                state.days.removeValue(forKey: key)
            } else if day.revision == exportedRevision {
                day.exported = true
                day.dirty = false
                state.days[key] = day
            } else {
                day.exported = true
                day.dirty = true
                state.days[key] = day
            }
        }
        let replacementCoverage = Set(head.affectedDayRevisions.keys)
        state.supersededOutbox = state.supersededOutbox.compactMap { superseded in
            var remaining = superseded
            remaining.remainingDayKeys.subtract(replacementCoverage)
            return remaining.remainingDayKeys.isEmpty ? nil : remaining
        }
    }

    private static func makeBatch(
        accountLaneID: String,
        batchID: String,
        sequence: Int,
        timezone: TimeZone,
        selected: [(key: String, value: DailyAggregate)]
    ) throws -> CRMChatBatch {
        var identityByLane: [String: CRMIdentity] = [:]
        var activity: [CRMActivityDay] = []
        var coverageStart: Date?
        var coverageEnd: Date?

        for (_, day) in selected {
            guard SupportedNetwork(rawValue: day.network) != nil,
                  BridgeValidation.opaqueID(day.peerID, maxBytes: 256) != nil
            else { throw BridgeFailure.invalidState }

            let lane = "\(day.network)\0\(day.peerID)"
            identityByLane[lane] = CRMIdentity(
                network: day.network,
                peerID: day.peerID,
                displayName: day.displayName,
                phoneE164: day.phoneE164,
                email: day.email,
                username: day.username
            )

            let bounds = try BridgeDates.dayBounds(day.localDate, timezone: timezone)
            coverageStart = min(coverageStart ?? bounds.0, bounds.0)
            coverageEnd = max(coverageEnd ?? bounds.1, bounds.1)

            if day.totalCount == 0 {
                activity.append(.deleted(
                    network: day.network,
                    peerID: day.peerID,
                    localDate: day.localDate
                ))
            } else {
                guard let first = day.firstAtUTC, let last = day.lastAtUTC else {
                    throw BridgeFailure.invalidState
                }
                activity.append(.active(
                    network: day.network,
                    peerID: day.peerID,
                    localDate: day.localDate,
                    firstAtUTC: first,
                    lastAtUTC: last,
                    inboundCount: day.inboundCount,
                    outboundCount: day.outboundCount
                ))
            }
        }

        guard let coverageStart, let coverageEnd else { throw BridgeFailure.invalidState }
        let identities = identityByLane.values.sorted {
            ($0.network, $0.peerID) < ($1.network, $1.peerID)
        }
        activity.sort { ($0.localDate, $0.network, $0.peerID) < ($1.localDate, $1.network, $1.peerID) }
        return CRMChatBatch(
            accountID: accountLaneID,
            batchID: batchID,
            sequence: sequence,
            timezone: timezone.identifier,
            coverage: CRMCoverage(
                fromUTC: BridgeDates.iso8601(coverageStart),
                toUTC: BridgeDates.iso8601(coverageEnd),
                complete: false
            ),
            identities: identities,
            activityDays: activity
        )
    }

    private static func localDate(_ value: String) throws -> Date {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: value), formatter.string(from: date) == value
        else { throw BridgeFailure.invalidTimestamp }
        return date
    }
}
