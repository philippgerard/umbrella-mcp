import Foundation
import HealthKit
import UIKit

struct CapturedPage: Equatable, Sendable {
    let records: [AppleHealthRecord]
    let candidateAnchor: Data
    let healthKitChangeCount: Int
}

enum HealthReadError: Error, Equatable {
    case healthDataUnavailable
    case protectedDataUnavailable
    case invalidAnchor
    case invalidHealthKitObject
    case incompleteQuantitySeries
    case quantitySeriesSpoolUnavailable
    case quantitySeriesSpoolCapacityReached
    case missingWorkoutActivity
    case workoutActivitiesTooLarge
    case objectNotFound
    case unsupportedComposite
}

protocol HealthDataReading: Sendable {
    func requestAuthorization() async throws
    func enableBackgroundDelivery() async throws
    func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    )
    func replaceObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    )
    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage
    func refreshComposite(_ record: AppleHealthRecord, baseRevision: Int) async throws -> AppleHealthRecord
}

extension HealthDataReading {
    func replaceObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        startObservers(handler)
    }
}

final class ObserverCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var closure: (() -> Void)?

    init(_ closure: @escaping () -> Void) {
        self.closure = closure
    }

    func call() {
        lock.lock()
        let current = closure
        closure = nil
        lock.unlock()
        current?()
    }
}

enum ObserverCallbackDisposition: Equatable {
    case deliver
    case complete
}

final class ObserverQueryRegistry<Query: AnyObject>: @unchecked Sendable {
    private let lock = NSLock()
    private var queries: [SyncLane: Query] = [:]

    func prepareInstallation(
        replacingExisting: Bool,
        makeQuery: (SyncLane) -> Query
    ) -> (queriesToStop: [Query], queriesToExecute: [Query]) {
        lock.lock()
        defer { lock.unlock() }

        let queriesToStop: [Query]
        if replacingExisting {
            queriesToStop = Array(queries.values)
            queries.removeAll()
        } else {
            queriesToStop = []
        }

        var queriesToExecute: [Query] = []
        for lane in SyncLane.allCases where queries[lane] == nil {
            let query = makeQuery(lane)
            queries[lane] = query
            queriesToExecute.append(query)
        }
        return (queriesToStop, queriesToExecute)
    }

    func callbackDisposition(
        for query: Query,
        lane: SyncLane,
        hasError: Bool
    ) -> ObserverCallbackDisposition {
        lock.lock()
        defer { lock.unlock() }

        guard !hasError, queries[lane] === query else {
            return .complete
        }
        return .deliver
    }

    func isCurrent(_ query: Query) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return queries.values.contains { $0 === query }
    }
}

final class HealthKitDataSource: HealthDataReading, @unchecked Sendable {
    private static let pageLimit = 100
    static var requestedReadTypes: Set<HKObjectType> {
        Set<HKObjectType>(SyncLane.allCases.map(\.sampleType))
    }

    private let healthStore: HKHealthStore
    private let quantitySeriesSpool: any QuantitySeriesSpooling
    private let observerRegistry = ObserverQueryRegistry<HKObserverQuery>()

    init(
        healthStore: HKHealthStore = HKHealthStore(),
        quantitySeriesSpool: any QuantitySeriesSpooling
    ) {
        self.healthStore = healthStore
        self.quantitySeriesSpool = quantitySeriesSpool
    }

    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw HealthReadError.healthDataUnavailable }
        try await healthStore.requestAuthorization(toShare: [], read: Self.requestedReadTypes)
    }

    func enableBackgroundDelivery() async throws {
        for lane in SyncLane.allCases {
            try await healthStore.enableBackgroundDelivery(for: lane.sampleType, frequency: .immediate)
        }
    }

    func startObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        installObservers(replacingExisting: false, handler: handler)
    }

    func replaceObservers(
        _ handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        installObservers(replacingExisting: true, handler: handler)
    }

    private func installObservers(
        replacingExisting: Bool,
        handler: @escaping @Sendable (SyncLane, ObserverCompletion) -> Void
    ) {
        let installation = observerRegistry.prepareInstallation(
            replacingExisting: replacingExisting
        ) { lane in
            let query = HKObserverQuery(sampleType: lane.sampleType, predicate: nil) {
                [weak self] query, completion, error in
                guard let self else {
                    completion()
                    return
                }

                switch self.observerRegistry.callbackDisposition(
                    for: query,
                    lane: lane,
                    hasError: error != nil
                ) {
                case .complete:
                    completion()
                case .deliver:
                    handler(lane, ObserverCompletion(completion))
                }
            }
            return query
        }

        for query in installation.queriesToStop {
            healthStore.stop(query)
        }
        for query in installation.queriesToExecute {
            if observerRegistry.isCurrent(query) {
                healthStore.execute(query)
            }
        }
    }

    func readPage(
        lane: SyncLane,
        after anchorData: Data?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        let protectedDataAvailable = await MainActor.run {
            UIApplication.shared.isProtectedDataAvailable
        }
        guard protectedDataAvailable else {
            throw HealthReadError.protectedDataUnavailable
        }
        let anchor = try decodeAnchor(anchorData)

        switch lane {
        case .heartRate, .bodyMass, .hrvSDNN:
            return try await quantityPage(lane: lane, anchor: anchor)
        case .workouts:
            return try await workoutPage(anchor: anchor, revisions: revisions)
        case .sleepSamples:
            return try await sleepPage(anchor: anchor)
        }
    }

    func refreshComposite(_ record: AppleHealthRecord, baseRevision: Int) async throws -> AppleHealthRecord {
        guard case .workout(let stale) = record else {
            throw HealthReadError.unsupportedComposite
        }
        let predicate = HKQuery.predicateForObject(with: stale.uuid)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.workout(predicate)],
            sortDescriptors: [],
            limit: 1
        )
        guard let workout = try await descriptor.result(for: healthStore).first else {
            throw HealthReadError.objectNotFound
        }
        return .workout(try workoutRecord(workout, baseRevision: baseRevision))
    }

    private func quantityPage(lane: SyncLane, anchor: HKQueryAnchor?) async throws -> CapturedPage {
        guard let quantityType = lane.sampleType as? HKQuantityType else {
            throw HealthReadError.invalidHealthKitObject
        }
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [HKSamplePredicate.quantitySample(type: quantityType)],
            anchor: anchor,
            limit: Self.pageLimit
        )
        let result = try await descriptor.result(for: healthStore)
        let deleted = Set(result.deletedObjects.map(\.uuid))
        var records: [AppleHealthRecord] = []
        records.reserveCapacity(result.addedSamples.count + result.deletedObjects.count)

        for sample in result.addedSamples where !deleted.contains(sample.uuid) {
            records.append(.quantity(try await quantityRecord(sample, lane: lane)))
        }
        records.append(contentsOf: result.deletedObjects.map {
            .deleted(DeletedRecord(uuid: $0.uuid, objectKind: .quantity))
        })
        return CapturedPage(
            records: records,
            candidateAnchor: try encodeAnchor(result.newAnchor),
            healthKitChangeCount: result.addedSamples.count + result.deletedObjects.count
        )
    }

    private func workoutPage(
        anchor: HKQueryAnchor?,
        revisions: [String: Int]
    ) async throws -> CapturedPage {
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [HKSamplePredicate.workout()],
            anchor: anchor,
            limit: Self.pageLimit
        )
        let result = try await descriptor.result(for: healthStore)
        let deleted = Set(result.deletedObjects.map(\.uuid))
        var records: [AppleHealthRecord] = []

        for workout in result.addedSamples where !deleted.contains(workout.uuid) {
            let identity = RecordIdentity(kind: .workout, uuid: workout.uuid)
            records.append(.workout(try workoutRecord(
                workout,
                baseRevision: revisions[identity.storageKey] ?? 0
            )))
        }
        records.append(contentsOf: result.deletedObjects.map {
            .deleted(DeletedRecord(uuid: $0.uuid, objectKind: .workout))
        })
        return CapturedPage(
            records: records,
            candidateAnchor: try encodeAnchor(result.newAnchor),
            healthKitChangeCount: result.addedSamples.count + result.deletedObjects.count
        )
    }

    private func sleepPage(anchor: HKQueryAnchor?) async throws -> CapturedPage {
        guard let type = SyncLane.sleepSamples.sampleType as? HKCategoryType else {
            throw HealthReadError.invalidHealthKitObject
        }
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [HKSamplePredicate.categorySample(type: type)],
            anchor: anchor,
            limit: Self.pageLimit
        )
        let result = try await descriptor.result(for: healthStore)
        let deleted = Set(result.deletedObjects.map(\.uuid))
        var records = try result.addedSamples
            .filter { !deleted.contains($0.uuid) }
            .map { AppleHealthRecord.sleepSample(try sleepSampleRecord($0)) }
        records.append(contentsOf: result.deletedObjects.map {
            .deleted(DeletedRecord(uuid: $0.uuid, objectKind: .sleepSample))
        })
        return CapturedPage(
            records: records,
            candidateAnchor: try encodeAnchor(result.newAnchor),
            healthKitChangeCount: result.addedSamples.count + result.deletedObjects.count
        )
    }

    private func quantityRecord(_ sample: HKQuantitySample, lane: SyncLane) async throws -> QuantityRecord {
        let metadata = try metadataRecord(sample.metadata)
        let timeZone = Self.wireTimeZone(metadata)
        let unit = lane.unit
        let seriesReference: QuantitySeriesReference?
        if sample.count > 1 {
            seriesReference = try await quantitySeriesReference(
                sample,
                unit: unit,
                timeZone: timeZone
            )
        } else {
            seriesReference = nil
        }

        let value = sample.quantity.doubleValue(for: unit)
        guard value.isFinite else { throw HealthReadError.invalidHealthKitObject }
        return QuantityRecord(
            uuid: sample.uuid,
            type: lane.healthKitIdentifier,
            value: value,
            unit: lane.wireUnit,
            count: sample.count,
            startAt: WireDate.string(sample.startDate, timeZone: timeZone),
            endAt: WireDate.string(sample.endDate, timeZone: timeZone),
            source: try sourceRecord(sample.sourceRevision),
            device: deviceRecord(sample.device),
            metadata: metadata,
            series: nil,
            seriesRef: seriesReference
        )
    }

    private func quantitySeriesReference(
        _ sample: HKQuantitySample,
        unit: HKUnit,
        timeZone: TimeZone?
    ) async throws -> QuantitySeriesReference {
        do {
            if let existing = try quantitySeriesSpool.existingReference(
                sampleUUID: sample.uuid,
                expectedPointCount: sample.count
            ) {
                return existing
            }
        } catch QuantitySeriesSpoolError.seriesCapacityReached {
            throw HealthReadError.quantitySeriesSpoolCapacityReached
        } catch QuantitySeriesSpoolError.spoolCapacityReached {
            throw HealthReadError.quantitySeriesSpoolCapacityReached
        } catch {
            throw HealthReadError.quantitySeriesSpoolUnavailable
        }

        let type = sample.quantityType
        let predicate = HKQuery.predicateForObject(with: sample.uuid)
        let descriptor = HKQuantitySeriesSampleQueryDescriptor(
            predicate: .quantitySample(type: type, predicate: predicate),
            options: [.orderByQuantitySampleStartDate]
        )
        let writer: any QuantitySeriesWriting
        do {
            writer = try quantitySeriesSpool.makeWriter(
                sampleUUID: sample.uuid,
                expectedPointCount: sample.count
            )
        } catch QuantitySeriesSpoolError.seriesCapacityReached {
            throw HealthReadError.quantitySeriesSpoolCapacityReached
        } catch QuantitySeriesSpoolError.spoolCapacityReached {
            throw HealthReadError.quantitySeriesSpoolCapacityReached
        } catch {
            throw HealthReadError.quantitySeriesSpoolUnavailable
        }

        do {
            for try await result in descriptor.results(for: healthStore) {
                let value = result.quantity.doubleValue(for: unit)
                guard value.isFinite else { throw HealthReadError.invalidHealthKitObject }
                try writer.append(QuantitySeriesPoint(
                    value: value,
                    startAt: WireDate.string(result.dateInterval.start, timeZone: timeZone),
                    endAt: WireDate.string(result.dateInterval.end, timeZone: timeZone)
                ))
            }
            return try writer.finish()
        } catch let error as HealthReadError {
            writer.cancel()
            throw error
        } catch QuantitySeriesSpoolError.incompleteSeries {
            writer.cancel()
            throw HealthReadError.incompleteQuantitySeries
        } catch QuantitySeriesSpoolError.seriesCapacityReached {
            writer.cancel()
            throw HealthReadError.quantitySeriesSpoolCapacityReached
        } catch QuantitySeriesSpoolError.spoolCapacityReached {
            writer.cancel()
            throw HealthReadError.quantitySeriesSpoolCapacityReached
        } catch {
            writer.cancel()
            throw HealthReadError.quantitySeriesSpoolUnavailable
        }
    }

    private func workoutRecord(_ workout: HKWorkout, baseRevision: Int) throws -> WorkoutRecord {
        let metadata = try metadataRecord(workout.metadata)
        let timeZone = Self.wireTimeZone(metadata)
        let activityType = workoutActivityIdentifier(workout.workoutActivityType)
        guard !workout.workoutActivities.isEmpty else { throw HealthReadError.missingWorkoutActivity }
        guard workout.workoutActivities.count <= AppleHealthContract.maximumWorkoutActivities else {
            throw HealthReadError.workoutActivitiesTooLarge
        }

        let activities = Self.canonicalWorkoutActivities(try workout.workoutActivities.map { activity in
            guard let end = activity.endDate else { throw HealthReadError.missingWorkoutActivity }
            return WorkoutActivityRecord(
                uuid: activity.uuid,
                activityType: workoutActivityIdentifier(activity.workoutConfiguration.activityType),
                startAt: WireDate.string(activity.startDate, timeZone: timeZone),
                endAt: WireDate.string(end, timeZone: timeZone)
            )
        })

        return WorkoutRecord(
            uuid: workout.uuid,
            baseRevision: baseRevision,
            activityType: activityType,
            startAt: WireDate.string(workout.startDate, timeZone: timeZone),
            endAt: WireDate.string(workout.endDate, timeZone: timeZone),
            source: try sourceRecord(workout.sourceRevision),
            device: deviceRecord(workout.device),
            metadata: metadata,
            statisticsSource: "not_collected",
            activities: activities,
            totalEnergy: nil,
            totalDistance: nil
        )
    }

    private func sleepSampleRecord(_ sample: HKCategorySample) throws -> SleepSampleRecord {
        let metadata = try metadataRecord(sample.metadata)
        let timeZone = Self.wireTimeZone(metadata)
        return SleepSampleRecord(
            uuid: sample.uuid,
            value: sleepValueIdentifier(sample.value),
            startAt: WireDate.string(sample.startDate, timeZone: timeZone),
            endAt: WireDate.string(sample.endDate, timeZone: timeZone),
            source: try sourceRecord(sample.sourceRevision),
            device: deviceRecord(sample.device),
            metadata: metadata
        )
    }

    private func sourceRecord(_ revision: HKSourceRevision) throws -> SourceRecord {
        let bundleID = revision.source.bundleIdentifier
        guard Self.valid(bundleID, maximumBytes: 200) else {
            throw HealthReadError.invalidHealthKitObject
        }
        let version = Self.optionalBounded(revision.version, bytes: 80)
        let productType = Self.optionalBounded(revision.productType, bytes: 120)
        let os = revision.operatingSystemVersion
        let osVersion = os.majorVersion == 0 && os.minorVersion == 0 && os.patchVersion == 0
            ? nil
            : "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return SourceRecord(
            bundleID: bundleID,
            version: version,
            productType: productType,
            osVersion: osVersion
        )
    }

    private func deviceRecord(_ device: HKDevice?) -> DeviceRecord? {
        guard let device else { return nil }
        return DeviceRecord(
            localIdentifier: nil,
            udiDeviceIdentifier: Self.optionalBounded(device.udiDeviceIdentifier, bytes: 256),
            manufacturer: Self.optionalBounded(device.manufacturer, bytes: 120),
            model: Self.optionalBounded(device.model, bytes: 120),
            hardwareVersion: Self.optionalBounded(device.hardwareVersion, bytes: 80),
            firmwareVersion: Self.optionalBounded(device.firmwareVersion, bytes: 80),
            softwareVersion: Self.optionalBounded(device.softwareVersion, bytes: 80)
        )
    }

    private func metadataRecord(_ metadata: [String: Any]?) throws -> MetadataRecord? {
        guard let metadata else { return nil }
        let syncIdentifier = metadata[HKMetadataKeySyncIdentifier] as? String
        let syncVersion = (metadata[HKMetadataKeySyncVersion] as? NSNumber)?.intValue
        let userEntered = (metadata[HKMetadataKeyWasUserEntered] as? NSNumber)?.boolValue
        return Self.normalizedMetadataRecord(
            syncIdentifier: syncIdentifier,
            syncVersion: syncVersion,
            externalUUID: metadata[HKMetadataKeyExternalUUID] as? String,
            timeZone: metadata[HKMetadataKeyTimeZone] as? String,
            wasUserEntered: userEntered
        )
    }

    static func normalizedMetadataRecord(
        syncIdentifier: String?,
        syncVersion: Int?,
        externalUUID: String?,
        timeZone: String?,
        wasUserEntered: Bool?
    ) -> MetadataRecord? {
        let validSyncPair = syncIdentifier.map {
            !$0.isEmpty && $0.utf8.count <= 256
        } == true && syncVersion.map {
            $0 >= 0 && $0 <= Int(Int32.max)
        } == true
        let boundedSync = validSyncPair ? syncIdentifier : nil
        let boundedVersion = validSyncPair ? syncVersion : nil
        let external = Self.optionalBoundedNonempty(externalUUID, bytes: 256)
        let boundedTimeZone = Self.optionalBoundedNonempty(timeZone, bytes: 80)
        let canonicalTimeZone = Self.canonicalMetadataTimeZone(boundedTimeZone)
        if boundedSync == nil,
           external == nil,
           boundedTimeZone == nil,
           canonicalTimeZone == nil,
           wasUserEntered == nil { return nil }
        return MetadataRecord(
            syncIdentifier: boundedSync,
            syncVersion: boundedVersion,
            externalUUID: external,
            wasUserEntered: wasUserEntered,
            timeZone: canonicalTimeZone,
            rawTimeZone: boundedTimeZone
        )
    }

    static func wireTimeZone(_ metadata: MetadataRecord?) -> TimeZone? {
        guard let metadata else { return nil }
        return metadata.rawTimeZone.flatMap(TimeZone.init(identifier:))
            ?? metadata.timeZone.flatMap(TimeZone.init(identifier:))
    }

    static func canonicalMetadataTimeZone(_ value: String?) -> String? {
        guard let value else { return nil }
        if value == "UTC" || value == "Etc/UTC" { return "Etc/UTC" }
        guard value.contains("/"), TimeZone.knownTimeZoneIdentifiers.contains(value) else {
            return nil
        }
        return value
    }

    static func canonicalWorkoutActivities(
        _ activities: [WorkoutActivityRecord]
    ) -> [WorkoutActivityRecord] {
        activities.sorted { left, right in
            if left.startAt != right.startAt { return left.startAt < right.startAt }
            if left.endAt != right.endAt { return left.endAt < right.endAt }
            return left.uuid.uuidString.lowercased() < right.uuid.uuidString.lowercased()
        }
    }

    private func decodeAnchor(_ data: Data?) throws -> HKQueryAnchor? {
        guard let data else { return nil }
        do {
            return try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
        } catch {
            throw HealthReadError.invalidAnchor
        }
    }

    private func encodeAnchor(_ anchor: HKQueryAnchor) throws -> Data {
        do {
            return try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
        } catch {
            throw HealthReadError.invalidAnchor
        }
    }

    private func workoutActivityIdentifier(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .walking: "HKWorkoutActivityTypeWalking"
        case .running: "HKWorkoutActivityTypeRunning"
        case .cycling: "HKWorkoutActivityTypeCycling"
        case .swimming: "HKWorkoutActivityTypeSwimming"
        case .hiking: "HKWorkoutActivityTypeHiking"
        case .rowing: "HKWorkoutActivityTypeRowing"
        case .paddleSports: "HKWorkoutActivityTypePaddleSports"
        case .crossCountrySkiing: "HKWorkoutActivityTypeCrossCountrySkiing"
        case .downhillSkiing: "HKWorkoutActivityTypeDownhillSkiing"
        case .skatingSports: "HKWorkoutActivityTypeSkatingSports"
        case .wheelchairWalkPace: "HKWorkoutActivityTypeWheelchairWalkPace"
        case .wheelchairRunPace: "HKWorkoutActivityTypeWheelchairRunPace"
        case .swimBikeRun: "HKWorkoutActivityTypeSwimBikeRun"
        case .elliptical: "HKWorkoutActivityTypeElliptical"
        case .yoga: "HKWorkoutActivityTypeYoga"
        case .traditionalStrengthTraining: "HKWorkoutActivityTypeTraditionalStrengthTraining"
        case .functionalStrengthTraining: "HKWorkoutActivityTypeFunctionalStrengthTraining"
        case .highIntensityIntervalTraining: "HKWorkoutActivityTypeHighIntensityIntervalTraining"
        case .coreTraining: "HKWorkoutActivityTypeCoreTraining"
        case .flexibility: "HKWorkoutActivityTypeFlexibility"
        case .other: "HKWorkoutActivityTypeOther"
        default: "HKWorkoutActivityTypeRaw_\(type.rawValue)"
        }
    }

    private func sleepValueIdentifier(_ value: Int) -> String {
        switch HKCategoryValueSleepAnalysis(rawValue: value) {
        case .inBed: "HKCategoryValueSleepAnalysisInBed"
        case .asleepUnspecified: "HKCategoryValueSleepAnalysisAsleepUnspecified"
        case .awake: "HKCategoryValueSleepAnalysisAwake"
        case .asleepCore: "HKCategoryValueSleepAnalysisAsleepCore"
        case .asleepDeep: "HKCategoryValueSleepAnalysisAsleepDeep"
        case .asleepREM: "HKCategoryValueSleepAnalysisAsleepREM"
        default: "HKCategoryValueSleepAnalysisRaw_\(value)"
        }
    }

    private static func valid(_ bundleID: String, maximumBytes: Int) -> Bool {
        guard !bundleID.isEmpty, bundleID.utf8.count <= maximumBytes else { return false }
        return bundleID.range(
            of: #"^[A-Za-z0-9][A-Za-z0-9.\-]*$"#,
            options: .regularExpression
        ) != nil
    }

    private static func optionalBounded(_ value: String?, bytes: Int) -> String? {
        guard let value, value.utf8.count <= bytes else { return nil }
        return value
    }

    private static func optionalBoundedNonempty(_ value: String?, bytes: Int) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= bytes else { return nil }
        return value
    }
}

private extension SyncLane {
    var sampleType: HKSampleType {
        switch self {
        case .heartRate: HKQuantityType(.heartRate)
        case .bodyMass: HKQuantityType(.bodyMass)
        case .hrvSDNN: HKQuantityType(.heartRateVariabilitySDNN)
        case .workouts: HKObjectType.workoutType()
        case .sleepSamples: HKCategoryType(.sleepAnalysis)
        }
    }

    var healthKitIdentifier: String {
        switch self {
        case .heartRate: "HKQuantityTypeIdentifierHeartRate"
        case .bodyMass: "HKQuantityTypeIdentifierBodyMass"
        case .hrvSDNN: "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"
        case .workouts, .sleepSamples: ""
        }
    }

    var unit: HKUnit {
        switch self {
        case .heartRate: HKUnit.count().unitDivided(by: .minute())
        case .bodyMass: .gramUnit(with: .kilo)
        case .hrvSDNN: .secondUnit(with: .milli)
        case .workouts, .sleepSamples: .count()
        }
    }

    var wireUnit: String {
        switch self {
        case .heartRate: "count/min"
        case .bodyMass: "kg"
        case .hrvSDNN: "ms"
        case .workouts, .sleepSamples: "count"
        }
    }
}

enum WireDate {
    static func string(_ date: Date, timeZone: TimeZone?) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = timeZone ?? TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
