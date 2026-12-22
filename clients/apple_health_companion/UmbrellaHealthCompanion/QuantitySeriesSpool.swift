import CryptoKit
import Foundation

enum QuantitySeriesSpoolError: Error, Equatable {
    case invalidExpectedPointCount
    case pointCountExceeded
    case incompleteSeries
    case corruptSpool
    case seriesConflict
    case writerAlreadyActive
    case invalidChunkIndex
    case seriesCapacityReached
    case spoolCapacityReached
}

struct QuantitySeriesSpoolLimits: Equatable, Sendable {
    static let production = QuantitySeriesSpoolLimits(
        maximumSeriesBytes: 240_000_000,
        maximumTotalBytes: 480_000_000,
        maximumSeriesCount: 100,
        maximumSeriesChunks: 19_000
    )

    let maximumSeriesBytes: Int
    let maximumTotalBytes: Int
    let maximumSeriesCount: Int
    let maximumSeriesChunks: Int
}

struct QuantitySeriesChunk: Equatable, Sendable {
    let index: Int
    let pointOffset: Int
    let points: [QuantitySeriesPoint]
}

protocol QuantitySeriesWriting: AnyObject {
    func append(_ point: QuantitySeriesPoint) throws
    func finish() throws -> QuantitySeriesReference
    func cancel()
}

protocol QuantitySeriesSpooling: Sendable {
    func existingReference(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> QuantitySeriesReference?

    func makeWriter(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> any QuantitySeriesWriting

    func loadChunk(
        sampleUUID: UUID,
        expectedPointCount: Int,
        index: Int
    ) throws -> QuantitySeriesChunk

    func chunkCount(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> Int

    func nextUploadChunkIndex(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> Int

    func markChunkUploaded(
        sampleUUID: UUID,
        expectedPointCount: Int,
        index: Int
    ) throws

    func resetUploadProgress(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws

    func removeAcceptedEvidence(sampleUUID: UUID) throws
    func removeAllEvidence() throws
}

final class FileQuantitySeriesSpool: QuantitySeriesSpooling, @unchecked Sendable {
    static let formatVersion = 1

    private let rootURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var activeWriters: Set<UUID> = []
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let limits: QuantitySeriesSpoolLimits
    fileprivate let durableWorkProgressReporter: any DurableWorkProgressReporting

    init(
        rootURL: URL,
        fileManager: FileManager = .default,
        limits: QuantitySeriesSpoolLimits = .production,
        durableWorkProgressReporter: any DurableWorkProgressReporting =
            NoopDurableWorkProgressReporter.shared
    ) throws {
        guard limits.maximumSeriesBytes > 0,
              limits.maximumTotalBytes >= limits.maximumSeriesBytes,
              limits.maximumSeriesCount > 0,
              limits.maximumSeriesChunks > 0,
              limits.maximumSeriesChunks
                <= Int.max / AppleHealthContract.maximumQuantitySeriesChunkPoints else {
            throw QuantitySeriesSpoolError.spoolCapacityReached
        }
        self.rootURL = rootURL
        self.fileManager = fileManager
        self.limits = limits
        self.durableWorkProgressReporter = durableWorkProgressReporter
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        self.encoder = encoder
        self.decoder = JSONDecoder()
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        try Self.protectAndExcludeFromBackup(rootURL)
    }

    static func applicationSpool(
        durableWorkProgressReporter: any DurableWorkProgressReporting =
            NoopDurableWorkProgressReporter.shared
    ) throws -> FileQuantitySeriesSpool {
        let root = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return try FileQuantitySeriesSpool(
            rootURL: root.appendingPathComponent("health-quantity-series-v1", isDirectory: true),
            durableWorkProgressReporter: durableWorkProgressReporter
        )
    }

    func existingReference(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> QuantitySeriesReference? {
        guard expectedPointCount > 1 else {
            throw QuantitySeriesSpoolError.invalidExpectedPointCount
        }
        return try withLock {
            let directory = finalDirectory(for: sampleUUID)
            if !fileManager.fileExists(atPath: directory.path) {
                let staging = stagingDirectory(for: sampleUUID)
                guard fileManager.fileExists(atPath: staging.path) else { return nil }
                do {
                    let incomplete = try validatedManifest(
                        in: staging,
                        sampleUUID: sampleUUID,
                        expectedPointCount: expectedPointCount,
                        requireComplete: false
                    )
                    try validateAllChunks(incomplete, in: staging)
                    return nil
                } catch QuantitySeriesSpoolError.seriesCapacityReached {
                    throw QuantitySeriesSpoolError.seriesCapacityReached
                } catch {
                    // A crash after marking a manifest complete but before moving
                    // it to the final directory is recovered below.
                }
                let recoverable = try validatedManifest(
                    in: staging,
                    sampleUUID: sampleUUID,
                    expectedPointCount: expectedPointCount,
                    requireComplete: true
                )
                try validateAllChunks(recoverable, in: staging)
                try fileManager.moveItem(at: staging, to: directory)
                try Self.protectAndExcludeFromBackup(directory)
            }
            let manifest = try validatedManifest(
                in: directory,
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount,
                requireComplete: true
            )
            try validateAllChunks(manifest, in: directory)
            return QuantitySeriesReference()
        }
    }

    func makeWriter(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> any QuantitySeriesWriting {
        guard expectedPointCount > 1 else {
            throw QuantitySeriesSpoolError.invalidExpectedPointCount
        }
        guard expectedPointCount <= limits.maximumSeriesChunks
                * AppleHealthContract.maximumQuantitySeriesChunkPoints else {
            throw QuantitySeriesSpoolError.seriesCapacityReached
        }
        try withLock {
            guard !activeWriters.contains(sampleUUID) else {
                throw QuantitySeriesSpoolError.writerAlreadyActive
            }
            let persisted = try persistedSeriesUUIDs()
            if !persisted.contains(sampleUUID) {
                let initialManifest = StoredSeriesManifest(
                    formatVersion: Self.formatVersion,
                    sampleUUID: sampleUUID,
                    expectedPointCount: expectedPointCount,
                    complete: false,
                    seriesDigest: nil,
                    uploadedChunkCount: 0,
                    chunks: []
                )
                let currentBytes = try storedByteCount()
                let manifestBytes = try encoder.encode(initialManifest).count
                guard persisted.union(activeWriters).count < limits.maximumSeriesCount,
                      manifestBytes <= limits.maximumTotalBytes - currentBytes else {
                    throw QuantitySeriesSpoolError.spoolCapacityReached
                }
            }
            activeWriters.insert(sampleUUID)
        }
        do {
            return try FileQuantitySeriesWriter(
                spool: self,
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount
            )
        } catch {
            releaseWriter(sampleUUID)
            throw error
        }
    }

    func loadChunk(
        sampleUUID: UUID,
        expectedPointCount: Int,
        index: Int
    ) throws -> QuantitySeriesChunk {
        try withLock {
            let directory = finalDirectory(for: sampleUUID)
            let manifest = try validatedManifest(
                in: directory,
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount,
                requireComplete: true
            )
            guard manifest.chunks.indices.contains(index) else {
                throw QuantitySeriesSpoolError.invalidChunkIndex
            }
            let points = try decodeAndValidateChunk(manifest.chunks[index], in: directory)
            return QuantitySeriesChunk(
                index: index,
                pointOffset: manifest.chunks[index].pointOffset,
                points: points
            )
        }
    }

    func chunkCount(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> Int {
        try withLock {
            let manifest = try validatedManifest(
                in: finalDirectory(for: sampleUUID),
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount,
                requireComplete: true
            )
            return manifest.chunks.count
        }
    }

    func nextUploadChunkIndex(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> Int {
        try withLock {
            let manifest = try validatedManifest(
                in: finalDirectory(for: sampleUUID),
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount,
                requireComplete: true
            )
            return manifest.uploadedChunkCount ?? 0
        }
    }

    func markChunkUploaded(
        sampleUUID: UUID,
        expectedPointCount: Int,
        index: Int
    ) throws {
        try withLock {
            let directory = finalDirectory(for: sampleUUID)
            var manifest = try validatedManifest(
                in: directory,
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount,
                requireComplete: true
            )
            let current = manifest.uploadedChunkCount ?? 0
            if index < current { return }
            guard index == current, manifest.chunks.indices.contains(index) else {
                throw QuantitySeriesSpoolError.invalidChunkIndex
            }
            manifest.uploadedChunkCount = current + 1
            try persist(manifest, in: directory)
        }
    }

    func resetUploadProgress(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws {
        try withLock {
            let directory = finalDirectory(for: sampleUUID)
            var manifest = try validatedManifest(
                in: directory,
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount,
                requireComplete: true
            )
            manifest.uploadedChunkCount = 0
            try persist(manifest, in: directory)
        }
    }

    func removeAcceptedEvidence(sampleUUID: UUID) throws {
        try withLock {
            guard !activeWriters.contains(sampleUUID) else {
                throw QuantitySeriesSpoolError.writerAlreadyActive
            }
            for directory in [finalDirectory(for: sampleUUID), stagingDirectory(for: sampleUUID)]
            where fileManager.fileExists(atPath: directory.path) {
                try fileManager.removeItem(at: directory)
            }
        }
    }

    func removeAllEvidence() throws {
        try withLock {
            guard activeWriters.isEmpty else {
                throw QuantitySeriesSpoolError.writerAlreadyActive
            }
            let children = try fileManager.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: nil,
                options: []
            )
            for child in children {
                try fileManager.removeItem(at: child)
            }
        }
    }

    fileprivate func prepareWriter(
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws -> (URL, StoredSeriesManifest) {
        try withLock {
            let directory = stagingDirectory(for: sampleUUID)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try Self.protectAndExcludeFromBackup(directory)

            let manifestURL = directory.appendingPathComponent("manifest.json")
            if fileManager.fileExists(atPath: manifestURL.path) {
                let manifest = try validatedManifest(
                    in: directory,
                    sampleUUID: sampleUUID,
                    expectedPointCount: expectedPointCount,
                    requireComplete: false
                )
                guard !manifest.complete else { throw QuantitySeriesSpoolError.corruptSpool }
                try validateAllChunks(manifest, in: directory)
                return (directory, manifest)
            }

            let manifest = StoredSeriesManifest(
                formatVersion: Self.formatVersion,
                sampleUUID: sampleUUID,
                expectedPointCount: expectedPointCount,
                complete: false,
                seriesDigest: nil,
                uploadedChunkCount: 0,
                chunks: []
            )
            try persist(manifest, in: directory)
            return (directory, manifest)
        }
    }

    fileprivate func persistChunk(
        _ points: [QuantitySeriesPoint],
        index: Int,
        pointOffset: Int,
        manifest: inout StoredSeriesManifest,
        directory: URL
    ) throws {
        try withLock {
            guard !points.isEmpty,
                  points.count <= AppleHealthContract.maximumQuantitySeriesChunkPoints,
                  index == manifest.chunks.count,
                  pointOffset == manifest.chunks.reduce(0, { $0 + $1.pointCount }) else {
                throw QuantitySeriesSpoolError.corruptSpool
            }
            let data = try encoder.encode(points)
            guard data.count <= AppleHealthContract.maximumQuantitySeriesChunkBytes else {
                throw QuantitySeriesSpoolError.corruptSpool
            }
            guard manifest.chunks.count < limits.maximumSeriesChunks,
                  try storedChunkBytes(manifest, in: directory) + data.count
                    <= limits.maximumSeriesBytes else {
                throw QuantitySeriesSpoolError.seriesCapacityReached
            }
            let fileName = String(format: "chunk-%08d.json", index)
            var candidate = manifest
            candidate.chunks.append(StoredSeriesChunk(
                index: index,
                pointOffset: pointOffset,
                pointCount: points.count,
                fileName: fileName,
                digest: Self.sha256(data)
            ))
            let candidateManifestData = try encoder.encode(candidate)
            let manifestURL = directory.appendingPathComponent("manifest.json")
            let oldManifestBytes = try fileByteCount(manifestURL)
            let currentTotalBytes = try storedByteCount()
            let projectedTotalBytes = currentTotalBytes - oldManifestBytes
                + candidateManifestData.count + data.count
            guard projectedTotalBytes <= limits.maximumTotalBytes else {
                throw QuantitySeriesSpoolError.spoolCapacityReached
            }
            try protectedWrite(data, to: directory.appendingPathComponent(fileName))
            try protectedWrite(candidateManifestData, to: manifestURL)
            manifest = candidate
        }
    }

    fileprivate func resumeChunk(
        manifest: StoredSeriesManifest,
        index: Int,
        directory: URL
    ) throws -> [QuantitySeriesPoint] {
        try withLock {
            guard manifest.chunks.indices.contains(index) else {
                throw QuantitySeriesSpoolError.invalidChunkIndex
            }
            return try decodeAndValidateChunk(manifest.chunks[index], in: directory)
        }
    }

    fileprivate func commit(
        manifest: inout StoredSeriesManifest,
        directory: URL
    ) throws -> QuantitySeriesReference {
        try withLock {
            let total = manifest.chunks.reduce(0) { $0 + $1.pointCount }
            guard total == manifest.expectedPointCount else {
                throw QuantitySeriesSpoolError.incompleteSeries
            }
            manifest.complete = true
            manifest.seriesDigest = Self.sha256(Data(
                manifest.chunks.flatMap { chunk in
                    "\(chunk.index):\(chunk.pointOffset):\(chunk.pointCount):\(chunk.digest)\n".utf8
                }
            ))
            try persist(manifest, in: directory)
            let final = finalDirectory(for: manifest.sampleUUID)
            if fileManager.fileExists(atPath: final.path) {
                let existing = try validatedManifest(
                    in: final,
                    sampleUUID: manifest.sampleUUID,
                    expectedPointCount: manifest.expectedPointCount,
                    requireComplete: true
                )
                guard existing.seriesDigest == manifest.seriesDigest else {
                    throw QuantitySeriesSpoolError.seriesConflict
                }
                try fileManager.removeItem(at: directory)
            } else {
                try fileManager.moveItem(at: directory, to: final)
                try Self.protectAndExcludeFromBackup(final)
            }
            return QuantitySeriesReference()
        }
    }

    fileprivate func releaseWriter(_ sampleUUID: UUID) {
        withLock { activeWriters.remove(sampleUUID) }
    }

    private func validatedManifest(
        in directory: URL,
        sampleUUID: UUID,
        expectedPointCount: Int,
        requireComplete: Bool
    ) throws -> StoredSeriesManifest {
        let data = try Data(contentsOf: directory.appendingPathComponent("manifest.json"))
        let manifest: StoredSeriesManifest
        do {
            manifest = try decoder.decode(StoredSeriesManifest.self, from: data)
        } catch {
            throw QuantitySeriesSpoolError.corruptSpool
        }
        guard manifest.formatVersion == Self.formatVersion,
              manifest.sampleUUID == sampleUUID,
              manifest.expectedPointCount == expectedPointCount,
              manifest.complete == requireComplete,
              (manifest.uploadedChunkCount ?? 0) >= 0,
              (manifest.uploadedChunkCount ?? 0) <= manifest.chunks.count,
              manifest.chunks.count <= limits.maximumSeriesChunks,
              manifest.chunks.enumerated().allSatisfy({ offset, chunk in
                  chunk.index == offset
                      && chunk.pointCount > 0
                      && chunk.pointCount <= AppleHealthContract.maximumQuantitySeriesChunkPoints
              }) else {
            throw QuantitySeriesSpoolError.corruptSpool
        }
        var offset = 0
        for chunk in manifest.chunks {
            guard chunk.pointOffset == offset else {
                throw QuantitySeriesSpoolError.corruptSpool
            }
            offset += chunk.pointCount
        }
        guard offset <= expectedPointCount else {
            throw QuantitySeriesSpoolError.corruptSpool
        }
        if requireComplete {
            guard offset == expectedPointCount,
                  let digest = manifest.seriesDigest,
                  digest == Self.sha256(Data(
                      manifest.chunks.flatMap { chunk in
                          "\(chunk.index):\(chunk.pointOffset):\(chunk.pointCount):\(chunk.digest)\n".utf8
                      }
                  )) else {
                throw QuantitySeriesSpoolError.corruptSpool
            }
        } else if manifest.seriesDigest != nil {
            throw QuantitySeriesSpoolError.corruptSpool
        }
        guard try storedChunkBytes(manifest, in: directory) <= limits.maximumSeriesBytes else {
            throw QuantitySeriesSpoolError.seriesCapacityReached
        }
        return manifest
    }

    private func validateAllChunks(_ manifest: StoredSeriesManifest, in directory: URL) throws {
        for chunk in manifest.chunks {
            _ = try decodeAndValidateChunk(chunk, in: directory)
        }
    }

    private func decodeAndValidateChunk(
        _ chunk: StoredSeriesChunk,
        in directory: URL
    ) throws -> [QuantitySeriesPoint] {
        let data = try Data(contentsOf: directory.appendingPathComponent(chunk.fileName))
        guard data.count <= AppleHealthContract.maximumQuantitySeriesChunkBytes,
              Self.sha256(data) == chunk.digest,
              let points = try? decoder.decode([QuantitySeriesPoint].self, from: data),
              points.count == chunk.pointCount else {
            throw QuantitySeriesSpoolError.corruptSpool
        }
        return points
    }

    private func persist(_ manifest: StoredSeriesManifest, in directory: URL) throws {
        try protectedWrite(try encoder.encode(manifest), to: directory.appendingPathComponent("manifest.json"))
    }

    private func persistedSeriesUUIDs() throws -> Set<UUID> {
        try Set(fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ).compactMap { url in
            let name = url.lastPathComponent
            if let uuid = UUID(uuidString: name) { return uuid }
            guard name.hasPrefix(".staging-") else { return nil }
            return UUID(uuidString: String(name.dropFirst(".staging-".count)))
        })
    }

    private func storedChunkBytes(
        _ manifest: StoredSeriesManifest,
        in directory: URL
    ) throws -> Int {
        try manifest.chunks.reduce(into: 0) { total, chunk in
            let size = try fileByteCount(directory.appendingPathComponent(chunk.fileName))
            guard size <= limits.maximumSeriesBytes - total else {
                throw QuantitySeriesSpoolError.seriesCapacityReached
            }
            total += size
        }
    }

    private func storedByteCount() throws -> Int {
        guard let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [],
            errorHandler: { _, _ in false }
        ) else {
            throw QuantitySeriesSpoolError.corruptSpool
        }
        var total = 0
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { continue }
            let size = values.fileSize ?? 0
            guard size <= limits.maximumTotalBytes - total else {
                throw QuantitySeriesSpoolError.spoolCapacityReached
            }
            total += size
        }
        return total
    }

    private func fileByteCount(_ url: URL) throws -> Int {
        try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    }

    private func protectedWrite(_ data: Data, to url: URL) throws {
        try data.write(
            to: url,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )
        try Self.protectAndExcludeFromBackup(url)
    }

    private func finalDirectory(for sampleUUID: UUID) -> URL {
        rootURL.appendingPathComponent(sampleUUID.uuidString.lowercased(), isDirectory: true)
    }

    private func stagingDirectory(for sampleUUID: UUID) -> URL {
        rootURL.appendingPathComponent(".staging-\(sampleUUID.uuidString.lowercased())", isDirectory: true)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func protectAndExcludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }

    @discardableResult
    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

private final class FileQuantitySeriesWriter: QuantitySeriesWriting {
    private unowned let spool: FileQuantitySeriesSpool
    private let sampleUUID: UUID
    private let expectedPointCount: Int
    private let directory: URL
    private var manifest: StoredSeriesManifest
    private let resumedPointCount: Int
    private let resumedChunkCount: Int
    private var currentResumeChunk: [QuantitySeriesPoint] = []
    private var resumeChunkIndex = 0
    private var resumePointIndex = 0
    private var seenPointCount = 0
    private var buffer: [QuantitySeriesPoint] = []
    private var closed = false

    init(
        spool: FileQuantitySeriesSpool,
        sampleUUID: UUID,
        expectedPointCount: Int
    ) throws {
        self.spool = spool
        self.sampleUUID = sampleUUID
        self.expectedPointCount = expectedPointCount
        let prepared = try spool.prepareWriter(
            sampleUUID: sampleUUID,
            expectedPointCount: expectedPointCount
        )
        self.directory = prepared.0
        self.manifest = prepared.1
        self.resumedPointCount = prepared.1.chunks.reduce(0) { $0 + $1.pointCount }
        self.resumedChunkCount = prepared.1.chunks.count
        self.buffer.reserveCapacity(AppleHealthContract.maximumQuantitySeriesChunkPoints)
    }

    deinit {
        if !closed { spool.releaseWriter(sampleUUID) }
    }

    func append(_ point: QuantitySeriesPoint) throws {
        guard !closed else { throw QuantitySeriesSpoolError.corruptSpool }
        guard seenPointCount < expectedPointCount else {
            throw QuantitySeriesSpoolError.pointCountExceeded
        }

        if seenPointCount < resumedPointCount {
            if currentResumeChunk.isEmpty {
                currentResumeChunk = try spool.resumeChunk(
                    manifest: manifest,
                    index: resumeChunkIndex,
                    directory: directory
                )
            }
            let expected = currentResumeChunk[resumePointIndex]
            guard expected == point else { throw QuantitySeriesSpoolError.seriesConflict }
            resumePointIndex += 1
            if resumePointIndex == currentResumeChunk.count {
                resumeChunkIndex += 1
                resumePointIndex = 0
                currentResumeChunk.removeAll(keepingCapacity: false)
            }
        } else {
            buffer.append(point)
            if buffer.count == AppleHealthContract.maximumQuantitySeriesChunkPoints {
                try flushBuffer()
            }
        }
        seenPointCount += 1
    }

    func finish() throws -> QuantitySeriesReference {
        guard !closed else { throw QuantitySeriesSpoolError.corruptSpool }
        guard seenPointCount == expectedPointCount,
              seenPointCount >= resumedPointCount,
              resumeChunkIndex == resumedChunkCount,
              resumePointIndex == 0 else {
            throw QuantitySeriesSpoolError.incompleteSeries
        }
        try flushBuffer()
        let reference = try spool.commit(manifest: &manifest, directory: directory)
        close()
        return reference
    }

    func cancel() {
        close()
    }

    private func flushBuffer() throws {
        guard !buffer.isEmpty else { return }
        let pointOffset = manifest.chunks.reduce(0) { $0 + $1.pointCount }
        try spool.persistChunk(
            buffer,
            index: manifest.chunks.count,
            pointOffset: pointOffset,
            manifest: &manifest,
            directory: directory
        )
        spool.durableWorkProgressReporter.reportDurableWorkCompleted()
        buffer.removeAll(keepingCapacity: true)
    }

    private func close() {
        guard !closed else { return }
        closed = true
        spool.releaseWriter(sampleUUID)
    }
}

private struct StoredSeriesManifest: Codable {
    let formatVersion: Int
    let sampleUUID: UUID
    let expectedPointCount: Int
    var complete: Bool
    var seriesDigest: String?
    var uploadedChunkCount: Int?
    var chunks: [StoredSeriesChunk]
}

private struct StoredSeriesChunk: Codable {
    let index: Int
    let pointOffset: Int
    let pointCount: Int
    let fileName: String
    let digest: String
}
