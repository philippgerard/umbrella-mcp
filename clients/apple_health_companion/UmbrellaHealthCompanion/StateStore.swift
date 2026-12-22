import Foundation
import CryptoKit
import Security

enum SyncLane: String, Codable, CaseIterable, Hashable, Sendable {
    case heartRate = "v2.quantity.heart-rate"
    case bodyMass = "v2.quantity.body-mass"
    case hrvSDNN = "v2.quantity.hrv-sdnn"
    case workouts = "v2.workouts"
    case sleepSamples = "v2.sleep-samples"
}

struct LaneState: Codable, Equatable, Sendable {
    var capturedAnchor: Data?
    var acknowledgedAnchor: Data?
    var outbox: [PendingPage]
    var lastSuccessfulUploadAt: Date?
    var lastErrorCode: String?
    var importProgress: LaneImportProgress?

    static let empty = LaneState(
        capturedAnchor: nil,
        acknowledgedAnchor: nil,
        outbox: [],
        lastSuccessfulUploadAt: nil,
        lastErrorCode: nil,
        importProgress: .fresh
    )
}

struct LaneImportProgress: Codable, Equatable, Sendable {
    var baselineAvailable: Bool
    var discoveredRecordCount: Int
    var serverConfirmedRecordCount: Int
    var knownOpenRecordCount: Int
    var resolvedWithoutConfirmationRecordCount: Int
    var catchUpComplete: Bool

    static let fresh = LaneImportProgress(
        baselineAvailable: true,
        discoveredRecordCount: 0,
        serverConfirmedRecordCount: 0,
        knownOpenRecordCount: 0,
        resolvedWithoutConfirmationRecordCount: 0,
        catchUpComplete: false
    )

    static func unavailableBaseline(
        discoveredRecordCount: Int,
        serverConfirmedRecordCount: Int,
        knownOpenRecordCount: Int
    ) -> LaneImportProgress {
        LaneImportProgress(
            baselineAvailable: false,
            discoveredRecordCount: discoveredRecordCount,
            serverConfirmedRecordCount: serverConfirmedRecordCount,
            knownOpenRecordCount: knownOpenRecordCount,
            resolvedWithoutConfirmationRecordCount: 0,
            catchUpComplete: false
        )
    }
}

extension LaneImportProgress {
    private enum CodingKeys: String, CodingKey {
        case baselineAvailable
        case discoveredRecordCount
        case serverConfirmedRecordCount
        case knownOpenRecordCount
        case resolvedWithoutConfirmationRecordCount
        case catchUpComplete
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let discovered = try container.decode(Int.self, forKey: .discoveredRecordCount)
        let confirmed = try container.decode(Int.self, forKey: .serverConfirmedRecordCount)
        let open = try container.decode(Int.self, forKey: .knownOpenRecordCount)
        let resolved = try container.decodeIfPresent(
            Int.self,
            forKey: .resolvedWithoutConfirmationRecordCount
        ) ?? 0
        guard discovered >= 0,
              confirmed >= 0,
              open >= 0,
              resolved >= 0,
              confirmed <= discovered,
              open <= discovered - confirmed,
              resolved <= discovered - confirmed - open else {
            throw DecodingError.dataCorruptedError(
                forKey: .discoveredRecordCount,
                in: container,
                debugDescription: "Import progress counters are inconsistent"
            )
        }
        self.init(
            baselineAvailable: try container.decode(Bool.self, forKey: .baselineAvailable),
            discoveredRecordCount: discovered,
            serverConfirmedRecordCount: confirmed,
            knownOpenRecordCount: open,
            resolvedWithoutConfirmationRecordCount: resolved,
            catchUpComplete: try container.decode(Bool.self, forKey: .catchUpComplete)
        )
    }
}

struct PendingPage: Codable, Equatable, Sendable {
    let pageID: UUID
    let partIndex: Int
    let partCount: Int
    var batch: AppleHealthBatch
    let candidateAnchor: Data
    var attemptCount: Int
    let stagedAt: Date
    var retryNotBefore: Date?
    var lastErrorCode: String?
    var retryDisposition: String? = nil
    var conflictHints: [RevisionHint]? = nil
    var conflictConfirmationToken: UUID? = nil
    var conflictDetectedAt: Date? = nil
    var conflictResolutionConfirmedAt: Date? = nil
    // nil identifies an outbox entry written before durable import progress existed.
    var serverAcceptanceRecorded: Bool? = nil
}

struct SeriesCleanupReference: Codable, Equatable, Hashable, Sendable {
    let sampleUUID: UUID
    let expectedPointCount: Int?

    static func == (left: SeriesCleanupReference, right: SeriesCleanupReference) -> Bool {
        left.sampleUUID == right.sampleUUID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(sampleUUID)
    }
}

struct CompanionState: Codable, Equatable, Sendable {
    static let formatVersion = 1

    let formatVersion: Int
    let installationID: UUID
    var syncEnabled: Bool
    var destinationID: String?
    var lanes: [SyncLane: LaneState]
    var serverRevisions: [String: Int]
    var terminalObjects: Set<String>
    var pendingSeriesCleanup: Set<SeriesCleanupReference>
    var seriesCleanupErrorCode: String?

    enum CodingKeys: String, CodingKey {
        case formatVersion
        case installationID
        case syncEnabled
        case destinationID
        case lanes
        case serverRevisions
        case terminalObjects
        case pendingSeriesCleanup
        case seriesCleanupErrorCode
    }

    init(
        formatVersion: Int,
        installationID: UUID,
        syncEnabled: Bool,
        destinationID: String? = nil,
        lanes: [SyncLane: LaneState],
        serverRevisions: [String: Int],
        terminalObjects: Set<String>,
        pendingSeriesCleanup: Set<SeriesCleanupReference> = [],
        seriesCleanupErrorCode: String? = nil
    ) {
        self.formatVersion = formatVersion
        self.installationID = installationID
        self.syncEnabled = syncEnabled
        self.destinationID = destinationID
        self.lanes = lanes
        self.serverRevisions = serverRevisions
        self.terminalObjects = terminalObjects
        self.pendingSeriesCleanup = pendingSeriesCleanup
        self.seriesCleanupErrorCode = seriesCleanupErrorCode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let revisions = try container.decode([String: Int].self, forKey: .serverRevisions)
        let terminal = try container.decode(Set<String>.self, forKey: .terminalObjects)
        self.init(
            formatVersion: try container.decode(Int.self, forKey: .formatVersion),
            installationID: try container.decode(UUID.self, forKey: .installationID),
            syncEnabled: try container.decodeIfPresent(Bool.self, forKey: .syncEnabled) ?? false,
            destinationID: try container.decodeIfPresent(String.self, forKey: .destinationID),
            lanes: try container.decode([SyncLane: LaneState].self, forKey: .lanes),
            serverRevisions: revisions.filter { Self.requiresTrackingKey($0.key) },
            terminalObjects: Set(terminal.filter(Self.requiresTrackingKey)),
            pendingSeriesCleanup: try container.decodeIfPresent(
                Set<SeriesCleanupReference>.self,
                forKey: .pendingSeriesCleanup
            ) ?? [],
            seriesCleanupErrorCode: try container.decodeIfPresent(
                String.self,
                forKey: .seriesCleanupErrorCode
            )
        )
    }

    static func empty(installationID: UUID = UUID()) -> CompanionState {
        CompanionState(
            formatVersion: formatVersion,
            installationID: installationID,
            syncEnabled: false,
            destinationID: nil,
            lanes: Dictionary(uniqueKeysWithValues: SyncLane.allCases.map { ($0, .empty) }),
            serverRevisions: [:],
            terminalObjects: [],
            pendingSeriesCleanup: [],
            seriesCleanupErrorCode: nil
        )
    }

    func revision(for identity: RecordIdentity) -> Int {
        serverRevisions[identity.storageKey] ?? 0
    }

    var isDestinationPristine: Bool {
        !syncEnabled
            && serverRevisions.isEmpty
            && terminalObjects.isEmpty
            && pendingSeriesCleanup.isEmpty
            && seriesCleanupErrorCode == nil
            && lanes.values.allSatisfy {
                $0.capturedAnchor == nil
                    && $0.acknowledgedAnchor == nil
                    && $0.outbox.isEmpty
                    && $0.lastSuccessfulUploadAt == nil
            }
    }

    private static func requiresTrackingKey(_ key: String) -> Bool {
        key.hasPrefix("workout|") || key.hasPrefix("sleep_session|")
    }
}

enum StateStoreError: Error, Equatable {
    case unsupportedVersion
    case corruptState
}

protocol CompanionStateStoring: Sendable {
    func load() async throws -> CompanionState
    func save(_ state: CompanionState) async throws
    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws
}

actor FileCompanionStateStore: CompanionStateStoring {
    private let fileURL: URL
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(fileURL: URL, fileManager: FileManager = .default) {
        self.fileURL = fileURL
        self.fileManager = fileManager

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    static func applicationStore() throws -> FileCompanionStateStore {
        let root = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return FileCompanionStateStore(fileURL: root.appendingPathComponent("health-sync-state-v1.json"))
    }

    func load() async throws -> CompanionState {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            let state = CompanionState.empty()
            try persist(state)
            return state
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let state = try decoder.decode(CompanionState.self, from: data)
            guard state.formatVersion == CompanionState.formatVersion else {
                throw StateStoreError.unsupportedVersion
            }
            return state
        } catch let error as StateStoreError {
            throw error
        } catch {
            throw StateStoreError.corruptState
        }
    }

    func save(_ state: CompanionState) async throws {
        guard state.formatVersion == CompanionState.formatVersion else {
            throw StateStoreError.unsupportedVersion
        }
        try persist(state)
    }

    func update(
        _ mutation: @Sendable (inout CompanionState) throws -> Void
    ) async throws {
        var state = try loadState()
        try mutation(&state)
        guard state.formatVersion == CompanionState.formatVersion else {
            throw StateStoreError.unsupportedVersion
        }
        try persist(state)
    }

    private func loadState() throws -> CompanionState {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return CompanionState.empty()
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let state = try decoder.decode(CompanionState.self, from: data)
            guard state.formatVersion == CompanionState.formatVersion else {
                throw StateStoreError.unsupportedVersion
            }
            return state
        } catch let error as StateStoreError {
            throw error
        } catch {
            throw StateStoreError.corruptState
        }
    }

    private func persist(_ state: CompanionState) throws {
        let directory = fileURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try encoder.encode(state)
        try data.write(
            to: fileURL,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        )

        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = fileURL
        try mutableURL.setResourceValues(values)
    }
}

struct CompanionCredential: Codable, Equatable, Sendable {
    let endpoint: URL
    let bearerToken: String

    enum CodingKeys: String, CodingKey {
        case endpoint
        case bearerToken
    }

    init(endpoint: URL, bearerToken: String) throws {
        guard Self.validEndpoint(endpoint) else { throw CredentialError.invalidEndpoint }
        guard Self.intakeEndpoint(base: endpoint) != nil else { throw CredentialError.invalidEndpoint }
        guard Self.validBearerToken(bearerToken) else { throw CredentialError.invalidToken }
        self.endpoint = endpoint
        self.bearerToken = bearerToken
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            endpoint: container.decode(URL.self, forKey: .endpoint),
            bearerToken: container.decode(String.self, forKey: .bearerToken)
        )
    }

    static func validEndpoint(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host != nil,
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil else { return false }
        return true
    }

    static func validBearerToken(_ token: String) -> Bool {
        guard token.utf8.count >= 32 else { return false }
        let pattern = #"^[A-Za-z0-9._~+/\-]+=*$"#
        return token.range(of: pattern, options: .regularExpression) != nil
    }

    var intakeEndpoint: URL {
        // Construction was validated by init and decoding reuses init.
        Self.intakeEndpoint(base: endpoint)!
    }

    var destinationID: String {
        let digest = SHA256.hash(data: Data(intakeEndpoint.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    var quantitySeriesChunkEndpoint: URL? {
        guard var components = URLComponents(
            url: intakeEndpoint,
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        guard components.path.hasSuffix("/batches") else { return nil }
        components.path.removeLast("/batches".count)
        components.path += "/series/chunks"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Write-only side channel for unverified scan progress, derived from the
    /// same canonical intake endpoint so it can never point somewhere else.
    var scanStatusEndpoint: URL? {
        guard var components = URLComponents(
            url: intakeEndpoint,
            resolvingAgainstBaseURL: false
        ) else {
            return nil
        }
        guard components.path.hasSuffix("/batches") else { return nil }
        components.path.removeLast("/batches".count)
        components.path += AppleHealthContract.scanStatusSuffix
        components.query = nil
        components.fragment = nil
        return components.url
    }

    static func intakeEndpoint(base: URL) -> URL? {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false),
              let host = components.host else { return nil }
        components.scheme = "https"
        components.host = host.lowercased()
        if components.port == 443 { components.port = nil }
        while components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        let prefix = components.path == "/" ? "" : components.path
        components.path = prefix + AppleHealthContract.endpointPath
        components.query = nil
        components.fragment = nil
        return components.url
    }
}

enum CredentialError: Error, Equatable {
    case invalidEndpoint
    case invalidToken
    case keychain(Int32)
    case corruptCredential
}

protocol CredentialStoring: Sendable {
    func load() async throws -> CompanionCredential?
    func save(_ credential: CompanionCredential) async throws
    func remove() async throws
}

actor KeychainCredentialStore: CredentialStoring {
    private let service: String
    private let account = "apple-health-ingest"

    init(service: String? = nil) {
        self.service = service ?? Bundle.main.bundleIdentifier ?? "UmbrellaHealthCompanion"
    }

    func load() async throws -> CompanionCredential? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw CredentialError.keychain(status)
        }
        do {
            return try JSONDecoder().decode(CompanionCredential.self, from: data)
        } catch {
            throw CredentialError.corruptCredential
        }
    }

    func save(_ credential: CompanionCredential) async throws {
        let data = try JSONEncoder().encode(credential)
        var attributes = baseQuery
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(
                baseQuery as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
            guard updateStatus == errSecSuccess else { throw CredentialError.keychain(updateStatus) }
        } else if addStatus != errSecSuccess {
            throw CredentialError.keychain(addStatus)
        }
    }

    func remove() async throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialError.keychain(status)
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
