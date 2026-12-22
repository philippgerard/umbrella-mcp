import CryptoKit
import Darwin
import Foundation
import Security

@_silgen_name("flock")
private func bridgeFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

public enum KeychainSlot: String, CaseIterable, Sendable {
    case beeperAPIToken = "beeper-api-token"
    case crmIngestToken = "crm-ingest-token"
    case credentialUpdatePending = "credential-update-pending-v1"
    case stateEncryptionKey = "state-encryption-key"
    case installationID = "installation-id"
    case stateInitialized = "state-initialized-v1"
}

public enum KeychainQueryBuilder {
    public static let defaultService = "com.umbrella.beeper-bridge"

    public static func add(
        service: String = defaultService,
        slot: KeychainSlot,
        data: Data
    ) -> [String: Any] {
        var query = base(service: service, slot: slot)
        query[kSecValueData as String] = data
        return query
    }

    public static func read(
        service: String = defaultService,
        slot: KeychainSlot
    ) -> [String: Any] {
        var query = base(service: service, slot: slot)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return query
    }

    public static func updateQuery(
        service: String = defaultService,
        slot: KeychainSlot
    ) -> [String: Any] {
        base(service: service, slot: slot)
    }

    public static func delete(
        service: String = defaultService,
        slot: KeychainSlot
    ) -> [String: Any] {
        base(service: service, slot: slot)
    }

    private static func base(service: String, slot: KeychainSlot) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: slot.rawValue,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
    }
}

public struct KeychainVault: @unchecked Sendable {
    public let service: String

    public init(service: String = KeychainQueryBuilder.defaultService) {
        self.service = service
    }

    public func data(for slot: KeychainSlot) throws -> Data? {
        let query = KeychainQueryBuilder.read(service: service, slot: slot)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw BridgeFailure.stateCrypto }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw BridgeFailure.keychain(status)
        }
    }

    public func string(for slot: KeychainSlot) throws -> String? {
        guard let data = try data(for: slot) else { return nil }
        guard let value = String(data: data, encoding: .utf8) else {
            throw BridgeFailure.invalidState
        }
        return value
    }

    public func set(_ data: Data, for slot: KeychainSlot) throws {
        let add = KeychainQueryBuilder.add(service: service, slot: slot, data: data)
        let status = SecItemAdd(add as CFDictionary, nil)

        if status == errSecDuplicateItem {
            let update = KeychainQueryBuilder.updateQuery(service: service, slot: slot)
            let attributes: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let updateStatus = SecItemUpdate(
                update as CFDictionary,
                attributes as CFDictionary
            )
            guard updateStatus == errSecSuccess else {
                throw BridgeFailure.keychain(updateStatus)
            }
        } else if status != errSecSuccess {
            throw BridgeFailure.keychain(status)
        }
    }

    public func set(_ value: String, for slot: KeychainSlot) throws {
        try set(Data(value.utf8), for: slot)
    }

    @discardableResult
    public func insertIfAbsent(_ data: Data, for slot: KeychainSlot) throws -> Bool {
        let query = KeychainQueryBuilder.add(service: service, slot: slot, data: data)
        let status = SecItemAdd(query as CFDictionary, nil)

        switch status {
        case errSecSuccess:
            return true
        case errSecDuplicateItem:
            return false
        default:
            throw BridgeFailure.keychain(status)
        }
    }

    public func delete(_ slot: KeychainSlot) throws {
        let query = KeychainQueryBuilder.delete(service: service, slot: slot)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw BridgeFailure.keychain(status)
        }
    }
}

public protocol StateKeyProviding: Sendable {
    func existingStateKey() throws -> Data?
    func createStateKeyIfMissing() throws -> Data
    func replaceStateKey(with data: Data) throws
    func hasStateInitializationWitness() throws -> Bool
    func markStateInitialized() throws
    func clearStateInitializationWitness() throws
    func deleteStateKey() throws
}

public extension StateKeyProviding {
    func hasStateInitializationWitness() throws -> Bool { false }
    func markStateInitialized() throws {}
    func clearStateInitializationWitness() throws {}
}

public struct KeychainStateKeyProvider: StateKeyProviding, Sendable {
    private static let keyByteCount = 32
    private let vault: KeychainVault

    public init(vault: KeychainVault = KeychainVault()) {
        self.vault = vault
    }

    public func existingStateKey() throws -> Data? {
        guard let data = try vault.data(for: .stateEncryptionKey) else { return nil }
        guard data.count == Self.keyByteCount else { throw BridgeFailure.stateCrypto }
        return data
    }

    public func createStateKeyIfMissing() throws -> Data {
        if let existing = try existingStateKey() { return existing }

        let generatedKey = SymmetricKey(size: .bits256)
        let generated = generatedKey.withUnsafeBytes { Data($0) }
        if try vault.insertIfAbsent(generated, for: .stateEncryptionKey) {
            return generated
        }

        guard let winner = try existingStateKey() else { throw BridgeFailure.stateCrypto }
        return winner
    }

    public func replaceStateKey(with data: Data) throws {
        guard data.count == Self.keyByteCount else { throw BridgeFailure.stateCrypto }
        try vault.set(data, for: .stateEncryptionKey)
    }

    public func hasStateInitializationWitness() throws -> Bool {
        guard let witness = try vault.data(for: .stateInitialized) else { return false }
        guard witness == Data("initialized-v1".utf8) else {
            throw BridgeFailure.invalidState
        }
        return true
    }

    public func markStateInitialized() throws {
        try vault.set(Data("initialized-v1".utf8), for: .stateInitialized)
    }

    public func clearStateInitializationWitness() throws {
        try vault.delete(.stateInitialized)
    }

    public func deleteStateKey() throws {
        try vault.delete(.stateEncryptionKey)
    }
}

public struct KeychainInstallationIDProvider: Sendable {
    private let vault: KeychainVault

    public init(vault: KeychainVault = KeychainVault()) {
        self.vault = vault
    }

    public func existing() throws -> UUID? {
        guard let value = try vault.string(for: .installationID) else { return nil }
        guard let identifier = UUID(uuidString: value), identifier.uuidString == value else {
            throw BridgeFailure.invalidState
        }
        return identifier
    }

    public func loadOrCreate() throws -> UUID {
        if let existing = try existing() { return existing }

        let generated = UUID()
        if try vault.insertIfAbsent(Data(generated.uuidString.utf8), for: .installationID) {
            return generated
        }

        guard let winner = try existing() else { throw BridgeFailure.invalidState }
        return winner
    }
}

public enum BridgePaths {
    public static let applicationSupportComponent = "UmbrellaBeeperBridge"

    public static func applicationSupportDirectory(
        fileManager: FileManager = .default
    ) throws -> URL {
        guard let root = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else { throw BridgeFailure.invalidConfiguration }
        return root.appendingPathComponent(applicationSupportComponent, isDirectory: true)
    }

    public static func stateFileURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("state-v1.aesgcm", isDirectory: false)
    }

    public static func processLockURL(fileManager: FileManager = .default) throws -> URL {
        try applicationSupportDirectory(fileManager: fileManager)
            .appendingPathComponent("bridge.lock", isDirectory: false)
    }
}

public protocol BridgeStatePersistence: Sendable {
    func load() async throws -> BridgeState
    func save(_ state: BridgeState) async throws
}

public enum StateResetResult: Equatable, Sendable {
    case alreadyPristine
    case rotatedKeyRequiresEngineRecreation
}

public actor EncryptedStateStore: BridgeStatePersistence {
    public static let defaultMaximumBytes = 64 * 1_024 * 1_024

    private static let envelopePrefix = Data("UBSTATE1".utf8)
    private static let authenticatedContext = Data("umbrella-beeper-state:v1".utf8)

    public let fileURL: URL
    public let maximumBytes: Int
    private let keyProvider: any StateKeyProviding
    private var freshStateAuthorized = false

    public init(
        fileURL: URL,
        maximumBytes: Int = defaultMaximumBytes,
        keyProvider: any StateKeyProviding = KeychainStateKeyProvider()
    ) throws {
        guard maximumBytes > Self.envelopePrefix.count + 28 else {
            throw BridgeFailure.invalidConfiguration
        }
        self.fileURL = try LocalFileSecurity.validatedFileURL(fileURL)
        self.maximumBytes = maximumBytes
        self.keyProvider = keyProvider
    }

    public static func applicationSupport(
        maximumBytes: Int = defaultMaximumBytes,
        keyProvider: any StateKeyProviding = KeychainStateKeyProvider(),
        fileManager: FileManager = .default
    ) throws -> EncryptedStateStore {
        try EncryptedStateStore(
            fileURL: BridgePaths.stateFileURL(fileManager: fileManager),
            maximumBytes: maximumBytes,
            keyProvider: keyProvider
        )
    }

    public func load() async throws -> BridgeState {
        let stagedURL = resetStagingURL
        let stateExists = FileManager.default.fileExists(atPath: fileURL.path)
        let stagedExists = FileManager.default.fileExists(atPath: stagedURL.path)
        guard stateExists || stagedExists else {
            guard try !keyProvider.hasStateInitializationWitness() else {
                freshStateAuthorized = false
                throw BridgeFailure.invalidState
            }
            freshStateAuthorized = true
            return BridgeState()
        }

        freshStateAuthorized = false
        if stateExists {
            try LocalFileSecurity.assertPrivateFile(fileURL)
            try LocalFileSecurity.assertWithinSizeLimit(fileURL, maximumBytes: maximumBytes)
        } else {
            try LocalFileSecurity.assertPrivateFile(stagedURL)
            try LocalFileSecurity.assertWithinSizeLimit(stagedURL, maximumBytes: maximumBytes)
        }
        guard let keyData = try keyProvider.existingStateKey(), keyData.count == 32 else {
            throw BridgeFailure.stateCrypto
        }

        if stagedExists {
            let stagedState: BridgeState
            do {
                stagedState = try decodeState(at: stagedURL, using: keyData)
            } catch {
                guard stateExists else { throw error }
                let currentState = try decodeState(at: fileURL, using: keyData)
                try FileManager.default.removeItem(at: stagedURL)
                if try !keyProvider.hasStateInitializationWitness() {
                    try keyProvider.markStateInitialized()
                }
                return currentState
            }
            try LocalFileSecurity.replaceAtomically(stagedURL, destination: fileURL)
            try keyProvider.markStateInitialized()
            return stagedState
        }

        let state = try decodeState(at: fileURL, using: keyData)
        if try !keyProvider.hasStateInitializationWitness() {
            try keyProvider.markStateInitialized()
        }
        return state
    }

    public func save(_ input: BridgeState) async throws {
        var state = input
        try DecodedStateLimits.validate(state, maximumBodyBytes: maximumBytes)
        try LocalFileSecurity.rejectSymbolicLinkIfPresent(fileURL)
        guard !FileManager.default.fileExists(atPath: resetStagingURL.path) else {
            throw BridgeFailure.invalidState
        }

        let fileExists = FileManager.default.fileExists(atPath: fileURL.path)
        let keyData: Data
        if fileExists {
            try LocalFileSecurity.assertPrivateFile(fileURL)
            guard let existing = try keyProvider.existingStateKey(), existing.count == 32 else {
                throw BridgeFailure.stateCrypto
            }
            keyData = existing
        } else {
            guard freshStateAuthorized else { throw BridgeFailure.invalidState }
            keyData = try keyProvider.createStateKeyIfMissing()
            guard keyData.count == 32 else { throw BridgeFailure.stateCrypto }
        }

        let keyBinding = BridgeIdentity.stateKeyBinding(from: keyData)
        if state.indexKeyBinding == nil, state.accounts.isEmpty {
            state.indexKeyBinding = keyBinding
        }
        guard state.indexKeyBinding == keyBinding else { throw BridgeFailure.invalidState }

        let blob = try encryptedBlob(for: state, using: keyData)
        try LocalFileSecurity.writeAtomically(blob, to: fileURL)
        try keyProvider.markStateInitialized()
        freshStateAuthorized = false
    }

    /// Replaces initialized state with an encrypted empty state under a new key.
    /// A `.rotatedKeyRequiresEngineRecreation` result means any live
    /// `BridgeSyncEngine` must be destroyed and rebuilt with the replacement key.
    @discardableResult
    public func resetIfOutboxEmpty() async throws -> StateResetResult {
        let state = try await load()
        guard state.accounts.values.allSatisfy({
            $0.outbox.isEmpty && $0.supersededOutbox.isEmpty
        }) else {
            throw BridgeFailure.invalidState
        }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return .alreadyPristine
        }

        let replacementKey = Self.randomKeyData()
        let freshState = BridgeState(
            indexKeyBinding: BridgeIdentity.stateKeyBinding(from: replacementKey)
        )
        let replacementBlob = try encryptedBlob(for: freshState, using: replacementKey)
        try LocalFileSecurity.writeAtomically(replacementBlob, to: resetStagingURL)
        try keyProvider.replaceStateKey(with: replacementKey)
        try LocalFileSecurity.replaceAtomically(resetStagingURL, destination: fileURL)
        try keyProvider.markStateInitialized()
        freshStateAuthorized = false
        return .rotatedKeyRequiresEngineRecreation
    }

    private var resetStagingURL: URL {
        fileURL.appendingPathExtension("reset-pending")
    }

    private func decodeState(at url: URL, using keyData: Data) throws -> BridgeState {
        try LocalFileSecurity.assertPrivateFile(url)
        let blob = try LocalFileSecurity.readBounded(url, maximumBytes: maximumBytes)
        guard blob.starts(with: Self.envelopePrefix),
              blob.count > Self.envelopePrefix.count
        else { throw BridgeFailure.stateCrypto }

        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.SealedBox(combined: blob.dropFirst(Self.envelopePrefix.count))
        } catch {
            throw BridgeFailure.stateCrypto
        }

        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(
                sealedBox,
                using: SymmetricKey(data: keyData),
                authenticating: Self.authenticatedContext
            )
        } catch {
            throw BridgeFailure.stateCrypto
        }
        guard plaintext.count <= maximumBytes else { throw BridgeFailure.stateCapacity }

        let state: BridgeState
        do {
            state = try Self.makeDecoder().decode(BridgeState.self, from: plaintext)
        } catch {
            throw BridgeFailure.invalidState
        }
        guard state.indexKeyBinding == BridgeIdentity.stateKeyBinding(from: keyData) else {
            throw BridgeFailure.invalidState
        }
        try DecodedStateLimits.validate(state, maximumBodyBytes: maximumBytes)
        return state
    }

    private func encryptedBlob(for state: BridgeState, using keyData: Data) throws -> Data {
        try DecodedStateLimits.validate(state, maximumBodyBytes: maximumBytes)
        guard keyData.count == 32 else { throw BridgeFailure.stateCrypto }
        let plaintext = try Self.makeEncoder().encode(state)
        guard plaintext.count <= maximumBytes else { throw BridgeFailure.stateCapacity }

        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(
                plaintext,
                using: SymmetricKey(data: keyData),
                authenticating: Self.authenticatedContext
            )
        } catch {
            throw BridgeFailure.stateCrypto
        }
        guard let combined = sealed.combined else { throw BridgeFailure.stateCrypto }
        var blob = Self.envelopePrefix
        blob.append(combined)
        guard blob.count <= maximumBytes else { throw BridgeFailure.stateCapacity }
        return blob
    }

    private static func randomKeyData() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

final class ProcessLock: @unchecked Sendable {
    let fileURL: URL
    private let mutex = NSLock()
    private var descriptor: Int32 = -1

    init(fileURL: URL) throws {
        self.fileURL = try LocalFileSecurity.validatedFileURL(fileURL)
    }

    static func applicationSupport(
        fileManager: FileManager = .default
    ) throws -> ProcessLock {
        try ProcessLock(fileURL: BridgePaths.processLockURL(fileManager: fileManager))
    }

    func acquire() throws {
        mutex.lock()
        defer { mutex.unlock() }
        if descriptor >= 0 { throw BridgeFailure.lockUnavailable }

        try LocalFileSecurity.prepareParentDirectory(for: fileURL)
        try LocalFileSecurity.rejectSymbolicLinkIfPresent(fileURL)

        let opened = fileURL.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        }
        guard opened >= 0 else { throw BridgeFailure.lockUnavailable }

        guard bridgeFlock(opened, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(opened)
            throw BridgeFailure.lockUnavailable
        }

        guard LocalFileSecurity.chmod(fileURL, permissions: 0o600) else {
            _ = bridgeFlock(opened, LOCK_UN)
            Darwin.close(opened)
            throw BridgeFailure.lockUnavailable
        }
        do {
            try LocalFileSecurity.excludeFromBackup(fileURL)
        } catch {
            _ = bridgeFlock(opened, LOCK_UN)
            Darwin.close(opened)
            throw BridgeFailure.lockUnavailable
        }
        descriptor = opened
    }

    func release() {
        mutex.lock()
        let opened = descriptor
        descriptor = -1
        mutex.unlock()

        guard opened >= 0 else { return }
        _ = bridgeFlock(opened, LOCK_UN)
        Darwin.close(opened)
    }

    deinit {
        release()
    }
}

/// Opaque ownership lease acquired before the application may read or mutate
/// credentials or encrypted bridge configuration. Retain it for the complete
/// lifetime of the host process.
public final class BridgeApplicationLease: @unchecked Sendable {
    fileprivate let processLock: ProcessLock

    private init(processLock: ProcessLock) {
        self.processLock = processLock
    }

    public static func acquireApplicationSupport(
        fileManager: FileManager = .default
    ) throws -> BridgeApplicationLease {
        let processLock = try ProcessLock.applicationSupport(fileManager: fileManager)
        try processLock.acquire()
        return BridgeApplicationLease(processLock: processLock)
    }

    static func acquire(testingFileURL: URL) throws -> BridgeApplicationLease {
        let processLock = try ProcessLock(fileURL: testingFileURL)
        try processLock.acquire()
        return BridgeApplicationLease(processLock: processLock)
    }
}

private enum LocalFileSecurity {
    static func validatedFileURL(_ url: URL) throws -> URL {
        guard url.isFileURL, url.path.hasPrefix("/") else {
            throw BridgeFailure.invalidConfiguration
        }
        let standardized = url.standardizedFileURL
        guard standardized.path != "/",
              !standardized.lastPathComponent.isEmpty,
              standardized.deletingLastPathComponent().lastPathComponent ==
                  BridgePaths.applicationSupportComponent
        else {
            throw BridgeFailure.invalidConfiguration
        }
        return standardized
    }

    static func prepareParentDirectory(for fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw BridgeFailure.invalidConfiguration }
            let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true else {
                throw BridgeFailure.invalidConfiguration
            }
        } else {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)]
            )
        }
        guard chmod(directory, permissions: 0o700) else {
            throw BridgeFailure.invalidConfiguration
        }
        try excludeFromBackup(directory)
    }

    static func rejectSymbolicLinkIfPresent(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try rejectSymbolicLink(url)
    }

    static func rejectSymbolicLink(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values.isSymbolicLink != true, values.isRegularFile == true else {
            throw BridgeFailure.invalidConfiguration
        }
    }

    static func assertPrivateFile(_ url: URL) throws {
        try rejectSymbolicLink(url)
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: url.deletingLastPathComponent().path
        )
        guard privateMode(fileAttributes, expected: 0o600),
              privateMode(directoryAttributes, expected: 0o700)
        else { throw BridgeFailure.invalidConfiguration }
    }

    static func readBounded(_ url: URL, maximumBytes: Int) throws -> Data {
        try assertWithinSizeLimit(url, maximumBytes: maximumBytes)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw BridgeFailure.stateCapacity }
        return data
    }

    static func assertWithinSizeLimit(_ url: URL, maximumBytes: Int) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attributes[.size] as? NSNumber, size.uint64Value > UInt64(maximumBytes) {
            throw BridgeFailure.stateCapacity
        }
    }

    static func writeAtomically(_ data: Data, to url: URL) throws {
        try prepareParentDirectory(for: url)
        try data.write(to: url, options: .atomic)
        guard chmod(url, permissions: 0o600) else { throw BridgeFailure.invalidState }
        try excludeFromBackup(url)
    }

    static func replaceAtomically(_ staged: URL, destination: URL) throws {
        try assertPrivateFile(staged)
        try rejectSymbolicLinkIfPresent(destination)
        let result: Int32 = staged.withUnsafeFileSystemRepresentation { stagedPath -> Int32 in
            destination.withUnsafeFileSystemRepresentation { destinationPath -> Int32 in
                guard let stagedPath, let destinationPath else { return -1 }
                return Darwin.rename(stagedPath, destinationPath)
            }
        }
        guard result == 0 else { throw BridgeFailure.invalidState }
        guard chmod(destination, permissions: 0o600) else {
            throw BridgeFailure.invalidState
        }
        try excludeFromBackup(destination)
    }

    @discardableResult
    static func chmod(_ url: URL, permissions: mode_t) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return Darwin.chmod(path, permissions) == 0
        }
    }

    static func excludeFromBackup(_ url: URL) throws {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }

    private static func privateMode(
        _ attributes: [FileAttributeKey: Any],
        expected: Int
    ) -> Bool {
        guard let number = attributes[.posixPermissions] as? NSNumber else { return false }
        return number.intValue & 0o777 == expected
    }
}

private enum DecodedStateLimits {
    private static let maxShortStringBytes = 512
    private static let maxProfileStringBytes = 1_024
    private static let maxCursorBytes = BridgeValidation.maximumCursorBytes
    private static let maxDayCount = 250_000

    static func validate(_ state: BridgeState, maximumBodyBytes: Int) throws {
        try state.validate()
        guard bounded(state.destinationBinding, by: maxShortStringBytes) else {
            throw BridgeFailure.invalidState
        }
        guard bounded(state.writerGrant?.grantID, by: maxShortStringBytes) else {
            throw BridgeFailure.invalidState
        }

        var dayCount = 0
        var bodyBytes = 0
        for (accountID, account) in state.accounts {
            guard bounded(accountID, by: maxShortStringBytes),
                  bounded(account.timezoneID, by: maxShortStringBytes),
                  account.nextSequence > 0
            else {
                throw BridgeFailure.invalidState
            }
            dayCount += account.days.count

            for (dayKey, day) in account.days {
                guard bounded(dayKey, by: maxShortStringBytes),
                      dayKey == BridgeIdentity.dayKey(
                          network: day.network,
                          peerID: day.peerID,
                          localDate: day.localDate
                      ),
                      bounded(day.network, by: maxShortStringBytes),
                      bounded(day.peerID, by: maxProfileStringBytes),
                      bounded(day.displayName, by: maxProfileStringBytes),
                      bounded(day.phoneE164, by: maxProfileStringBytes),
                      bounded(day.email, by: maxProfileStringBytes),
                      bounded(day.username, by: maxProfileStringBytes),
                      bounded(day.localDate, by: maxShortStringBytes),
                      bounded(day.firstAtUTC, by: maxShortStringBytes),
                      bounded(day.lastAtUTC, by: maxShortStringBytes),
                      day.revision >= 0,
                      day.inboundCount >= 0,
                      day.outboundCount >= 0,
                      day.inboundCount <= 100_000,
                      day.outboundCount <= 100_000,
                      day.totalCount <= 100_000,
                      (day.totalCount == 0 || (day.firstAtUTC != nil && day.lastAtUTC != nil))
                else { throw BridgeFailure.invalidState }
            }

            var ledgerCounts: [String: (inbound: Int, outbound: Int)] = [:]
            for (fingerprint, ledger) in account.messageIndex {
                guard bounded(fingerprint, by: maxShortStringBytes),
                      bounded(ledger.dayKey, by: maxShortStringBytes),
                      bounded(ledger.timestampUTC, by: maxShortStringBytes),
                      account.days[ledger.dayKey] != nil
                else { throw BridgeFailure.invalidState }
                var counts = ledgerCounts[ledger.dayKey] ?? (0, 0)
                if ledger.direction == .inbound {
                    counts.inbound += 1
                } else {
                    counts.outbound += 1
                }
                ledgerCounts[ledger.dayKey] = counts
            }

            for (dayKey, day) in account.days {
                let counts = ledgerCounts[dayKey] ?? (0, 0)
                guard day.inboundCount == counts.inbound,
                      day.outboundCount == counts.outbound
                else { throw BridgeFailure.invalidState }
            }

            for (chatKey, chat) in account.chats {
                guard canonicalLowercaseHexDigest(chatKey),
                      bounded(chat.chatID, by: maxProfileStringBytes),
                      bounded(chat.routingAccountID, by: maxProfileStringBytes),
                      bounded(chat.newestCursor, by: maxCursorBytes),
                      bounded(chat.lastScannedAtUTC, by: maxShortStringBytes)
                else { throw BridgeFailure.invalidState }
            }

            let retainedPending = account.outbox + account.supersededOutbox.map(\.pending)
            var requiredLiveDayRevisions: [String: Int] = [:]
            for pending in account.outbox {
                for (dayKey, revision) in pending.affectedDayRevisions {
                    requiredLiveDayRevisions[dayKey] = max(
                        requiredLiveDayRevisions[dayKey] ?? 0,
                        revision
                    )
                }
            }
            for superseded in account.supersededOutbox {
                for dayKey in superseded.remainingDayKeys {
                    guard let revision = superseded.pending.affectedDayRevisions[dayKey] else {
                        throw BridgeFailure.invalidState
                    }
                    requiredLiveDayRevisions[dayKey] = max(
                        requiredLiveDayRevisions[dayKey] ?? 0,
                        revision
                    )
                }
            }
            guard account.supersededOutbox.allSatisfy({ superseded in
                superseded.remainingDayKeys.count <= 500 &&
                    superseded.remainingDayKeys.allSatisfy({
                        bounded($0, by: maxShortStringBytes)
                    })
            }) else { throw BridgeFailure.invalidState }
            for pending in retainedPending {
                bodyBytes += pending.body.count
                guard bounded(pending.accountLaneID, by: maxShortStringBytes),
                      bounded(pending.batchID, by: maxShortStringBytes),
                      bounded(pending.writerGrantID, by: maxShortStringBytes),
                      pending.sequence > 0,
                      pending.attemptCount >= 0,
                      pending.attemptCount <= 100,
                      pending.identityCount >= 0,
                      pending.identityCount <= 200,
                      pending.activityDayCount >= 0,
                      pending.activityDayCount <= 500,
                      pending.body.count <= 512_000,
                      pending.affectedDayRevisions.count <= 500,
                      pending.affectedDayRevisions.allSatisfy({ entry in
                          bounded(entry.key, by: maxShortStringBytes) &&
                              entry.value > 0
                      })
                else { throw BridgeFailure.invalidState }
            }
            guard requiredLiveDayRevisions.allSatisfy({ entry in
                account.days[entry.key].map({ $0.revision >= entry.value }) == true
            }) else { throw BridgeFailure.invalidState }
        }

        guard dayCount <= maxDayCount, bodyBytes <= maximumBodyBytes else {
            throw BridgeFailure.stateCapacity
        }
    }

    private static func bounded(_ value: String?, by maximumBytes: Int) -> Bool {
        guard let value else { return true }
        return !value.isEmpty && value.utf8.count <= maximumBytes
    }

    private static func canonicalLowercaseHexDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) ||
                (UInt8(ascii: "a") ... UInt8(ascii: "f")).contains($0)
        }
    }
}
