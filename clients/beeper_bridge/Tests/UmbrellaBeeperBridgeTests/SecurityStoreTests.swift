import Foundation
import Security
import XCTest
@testable import UmbrellaBeeperBridge

@MainActor
final class SecurityStoreTests: XCTestCase {
    func testAppEntitlementsDeclareBuildBoundDefaultKeychainAccessGroup() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let entitlementsURL = packageRoot
            .appendingPathComponent("AppHost", isDirectory: true)
            .appendingPathComponent("UmbrellaBeeperBridgeApp.entitlements", isDirectory: false)
        let data = try Data(contentsOf: entitlementsURL)
        let entitlements = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        XCTAssertEqual(
            entitlements["keychain-access-groups"] as? [String],
            ["$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)"]
        )
        XCTAssertEqual(entitlements["com.apple.security.app-sandbox"] as? Bool, true)
        XCTAssertEqual(entitlements["com.apple.security.network.client"] as? Bool, true)
        XCTAssertEqual(
            Set(entitlements.keys),
            Set([
                "keychain-access-groups",
                "com.apple.security.app-sandbox",
                "com.apple.security.network.client",
            ])
        )
    }

    func testEveryKeychainOperationQueryUsesLocalDataProtectionKeychain() {
        let service = "com.example.bridge-tests"
        let operations = [
            KeychainQueryBuilder.add(
                service: service,
                slot: .beeperAPIToken,
                data: Data("secret".utf8)
            ),
            KeychainQueryBuilder.read(service: service, slot: .beeperAPIToken),
            KeychainQueryBuilder.updateQuery(service: service, slot: .beeperAPIToken),
            KeychainQueryBuilder.delete(service: service, slot: .beeperAPIToken),
        ]

        for query in operations {
            XCTAssertEqual(query[kSecUseDataProtectionKeychain as String] as? Bool, true)
            XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
            XCTAssertEqual(
                query[kSecAttrAccessible as String] as? String,
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
            )
            XCTAssertEqual(query[kSecAttrService as String] as? String, service)
            XCTAssertEqual(
                query[kSecAttrAccount as String] as? String,
                KeychainSlot.beeperAPIToken.rawValue
            )
        }
    }

    func testKeychainSlotsAreIndependent() {
        XCTAssertEqual(Set(KeychainSlot.allCases.map(\.rawValue)).count, KeychainSlot.allCases.count)
        XCTAssertNotEqual(KeychainSlot.beeperAPIToken, .crmIngestToken)
        XCTAssertNotEqual(KeychainSlot.crmIngestToken, .credentialUpdatePending)
        XCTAssertNotEqual(KeychainSlot.credentialUpdatePending, .stateEncryptionKey)
        XCTAssertNotEqual(KeychainSlot.crmIngestToken, .stateEncryptionKey)
        XCTAssertNotEqual(KeychainSlot.stateEncryptionKey, .installationID)
    }

    func testDurableConfigurationRejectsOversizedCanonicalOrigin() throws {
        let oversizedOrigin = "https://" + String(repeating: "a", count: 2_050)
        let state = BridgeState(
            configuration: BridgeDurableConfiguration(
                canonicalCRMOrigin: oversizedOrigin
            ),
            destinationBinding: String(repeating: "a", count: 64)
        )
        XCTAssertGreaterThan(state.configuration!.canonicalCRMOrigin.utf8.count, 2_048)
        XCTAssertThrowsError(try state.validate()) { error in
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }
    }

    func testVersionOneStateWithLegacyPendingBodyMigratesWithoutInventingFenceMetadata() throws {
        let original = try stateWithPendingBatch(indexKeyBinding: String(repeating: "a", count: 64))
        let encoded = try JSONEncoder().encode(original)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object["version"] = 1
        object.removeValue(forKey: "writerGrant")
        var accounts = try XCTUnwrap(object["accounts"] as? [String: Any])
        let lane = try XCTUnwrap(accounts.keys.first)
        var account = try XCTUnwrap(accounts[lane] as? [String: Any])
        account.removeValue(forKey: "supersededOutbox")
        account.removeValue(forKey: "sequenceRebaseRequired")
        accounts[lane] = account
        object["accounts"] = accounts

        let legacyBytes = try JSONSerialization.data(withJSONObject: object)
        let migrated = try JSONDecoder().decode(BridgeState.self, from: legacyBytes)

        XCTAssertEqual(migrated.version, BridgeState.currentVersion)
        XCTAssertNil(migrated.writerGrant)
        let pending = try XCTUnwrap(migrated.accounts[lane]?.outbox.first)
        XCTAssertNil(pending.writerGrantID)
        XCTAssertNil(pending.writerEpoch)
        XCTAssertEqual(pending.body, original.accounts[lane]?.outbox.first?.body)
        XCTAssertTrue(migrated.accounts[lane]?.supersededOutbox.isEmpty == true)
        XCTAssertNoThrow(try migrated.validate())
    }

    func testVersionOneActivationAcceptanceMigratesToWriterCoordination() throws {
        let encoded = try JSONEncoder().encode(enabledState())
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        object["version"] = 1
        var configuration = try XCTUnwrap(object["configuration"] as? [String: Any])
        configuration.removeValue(forKey: "writerCoordinationAccepted")
        configuration["singleInstallationConfirmed"] = true
        object["configuration"] = configuration

        let legacyBytes = try JSONSerialization.data(withJSONObject: object)
        let migrated = try JSONDecoder().decode(BridgeState.self, from: legacyBytes)

        XCTAssertTrue(migrated.configuration?.writerCoordinationAccepted == true)
        XCTAssertNoThrow(try migrated.validate())
    }

    func testCoveredDeletionCanDisappearWhileExactSupersededBodyRetainsOtherCoverage() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let stateKey = try provider.createStateKeyIfMissing()
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()

        let lane = "beeper-account-v1-" + String(repeating: "b", count: 64)
        let network = "whatsapp"
        let peerID = "peer-deletion"
        let dates = ["2026-08-09", "2026-08-10"]
        let dayKeys = dates.map {
            BridgeIdentity.dayKey(network: network, peerID: peerID, localDate: $0)
        }
        let days = Dictionary(uniqueKeysWithValues: zip(dayKeys, dates).map { key, date in
            (key, DailyAggregate(
                network: network,
                peerID: peerID,
                displayName: nil,
                phoneE164: nil,
                email: nil,
                username: nil,
                localDate: date,
                revision: 1,
                dirty: true,
                exported: true
            ))
        })
        let oldBatchID = UUID().uuidString.lowercased()
        let oldBatch = CRMChatBatch(
            accountID: lane,
            batchID: oldBatchID,
            sequence: 1,
            timezone: "Europe/Berlin",
            coverage: CRMCoverage(
                fromUTC: "2026-08-08T22:00:00.000Z",
                toUTC: "2026-08-10T22:00:00.000Z",
                complete: false
            ),
            identities: [CRMIdentity(network: network, peerID: peerID)],
            activityDays: dates.map {
                .deleted(network: network, peerID: peerID, localDate: $0)
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let oldPending = PendingBatch(
            accountLaneID: lane,
            batchID: oldBatchID,
            sequence: 1,
            body: try encoder.encode(oldBatch),
            identityCount: 1,
            activityDayCount: 2,
            affectedDayRevisions: Dictionary(uniqueKeysWithValues: dayKeys.map { ($0, 1) })
        )
        let exactOldBody = oldPending.body
        let grantID = UUID().uuidString.lowercased()
        var account = AccountSyncState(
            nextSequence: 1,
            preflightEstablished: true,
            timezoneID: "Europe/Berlin",
            days: days,
            supersededOutbox: [SupersededBatch(pending: oldPending)]
        )
        let replacement = try XCTUnwrap(BatchQueue.enqueueNext(
            accountLaneID: lane,
            timezone: try XCTUnwrap(TimeZone(identifier: "Europe/Berlin")),
            limits: CRMIntakeLimits(
                maxBatchBytes: 512_000,
                maxIdentities: 1,
                maxActivityDays: 1,
                maxDailyCount: 100_000,
                maxCoverageDays: 7_305
            ),
            fence: CRMWriterFence(grantID: grantID, epoch: 2),
            state: &account,
            now: try XCTUnwrap(BridgeDates.parse("2026-08-10T12:00:00.000Z"))
        ))
        try BatchQueue.accept(CRMReceipt(
            accepted: true,
            receiptID: UUID().uuidString,
            operation: "accepted",
            sequence: replacement.sequence,
            identityCount: replacement.identityCount,
            activityDayCount: replacement.activityDayCount
        ), state: &account)

        let remaining = try XCTUnwrap(account.supersededOutbox.first)
        XCTAssertEqual(remaining.pending.body, exactOldBody)
        XCTAssertEqual(remaining.remainingDayKeys.count, 1)
        XCTAssertEqual(account.days.count, 1)
        let state = BridgeState(
            indexKeyBinding: BridgeIdentity.stateKeyBinding(from: stateKey),
            writerGrant: DurableWriterGrant(
                grantID: grantID,
                ownedEpoch: 2,
                reconciliationRequired: true
            ),
            accounts: [lane: account]
        )

        try await store.save(state)
        let reloaded = try await store.load()
        let retained = try XCTUnwrap(reloaded.accounts[lane]?.supersededOutbox.first)
        XCTAssertEqual(retained.pending.body, exactOldBody)
        XCTAssertEqual(retained.remainingDayKeys, remaining.remainingDayKeys)
    }

    func testEncryptedStateRoundTripsAndUsesPrivateFilesystemModes() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)

        let initial = try await store.load()
        XCTAssertEqual(initial, BridgeState())

        let expected = try enabledState()
        try await store.save(expected)
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, try stateBoundToProviderKey(expected, provider: provider))

        let directoryAttributes = try FileManager.default.attributesOfItem(
            atPath: stateURL.deletingLastPathComponent().path
        )
        let fileAttributes = try FileManager.default.attributesOfItem(atPath: stateURL.path)
        XCTAssertEqual(mode(from: directoryAttributes), 0o700)
        XCTAssertEqual(mode(from: fileAttributes), 0o600)
        XCTAssertEqual(
            try stateURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            true
        )
        XCTAssertEqual(
            try stateURL.deletingLastPathComponent()
                .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            true
        )

        let storedBytes = try Data(contentsOf: stateURL)
        XCTAssertFalse(storedBytes.contains(Data("destinationBinding".utf8)))
        XCTAssertFalse(storedBytes.contains(Data(expected.destinationBinding!.utf8)))
    }

    func testTamperedCiphertextFailsClosed() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)

        _ = try await store.load()
        try await store.save(try enabledState())
        var blob = try Data(contentsOf: stateURL)
        blob[blob.index(before: blob.endIndex)] ^= 0x01
        try blob.write(to: stateURL, options: .atomic)
        try setPrivatePermissions(directory: stateURL.deletingLastPathComponent(), file: stateURL)

        do {
            _ = try await store.load()
            XCTFail("tampered ciphertext was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .stateCrypto)
        }
    }

    func testExistingCiphertextWithoutStateKeyFailsClosed() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        try Data("UBSTATE1not-a-valid-box".utf8).write(to: stateURL)
        try setPrivatePermissions(directory: stateURL.deletingLastPathComponent(), file: stateURL)
        let store = try EncryptedStateStore(
            fileURL: stateURL,
            keyProvider: TestStateKeyProvider(key: nil)
        )

        do {
            _ = try await store.load()
            XCTFail("missing state key was treated as a fresh install")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .stateCrypto)
        }
    }

    func testMissingStateWithInitializationWitnessRequiresRecovery() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let store = try EncryptedStateStore(
            fileURL: stateURL,
            keyProvider: TestStateKeyProvider(key: nil, stateInitializationWitness: true)
        )

        do {
            _ = try await store.load()
            XCTFail("prior installation was treated as a fresh install")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }
    }

    func testInstallationIdentityMayPrecedeFirstStateLoad() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider(
            key: nil,
            installationIdentityExists: true
        )
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)

        let initial = try await store.load()
        XCTAssertEqual(initial, BridgeState())
        try await store.save(try enabledState())
        let reloaded = try await store.load()
        XCTAssertEqual(
            reloaded,
            try stateBoundToProviderKey(try enabledState(), provider: provider)
        )
    }

    func testPrecreatedStateKeyWithoutInitializationWitnessRemainsFreshInstall() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let originalKey = Data(repeating: 0x37, count: 32)
        let provider = TestStateKeyProvider(key: originalKey)
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)

        let initial = try await store.load()
        XCTAssertEqual(initial, BridgeState())
        try await store.save(try enabledState())
        XCTAssertEqual(try provider.existingStateKey(), originalKey)
    }

    func testOversizedCiphertextIsRejectedBeforeDecryption() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        try Data(repeating: 0x41, count: 257).write(to: stateURL)
        try setPrivatePermissions(directory: stateURL.deletingLastPathComponent(), file: stateURL)
        let store = try EncryptedStateStore(
            fileURL: stateURL,
            maximumBytes: 256,
            keyProvider: TestStateKeyProvider()
        )

        do {
            _ = try await store.load()
            XCTFail("oversized state was read")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .stateCapacity)
        }
    }

    func testHMACKeyedChatLocatorPersistsWithoutExposingItAsRawChatID() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let stateKey = try provider.createStateKeyIfMissing()
        let store = try EncryptedStateStore(
            fileURL: stateURL,
            keyProvider: provider
        )
        _ = try await store.load()
        let fingerprint = String(repeating: "a", count: 64)
        let locator = ChatSyncLocator(
            chatID: "raw-chat-id",
            routingAccountID: "raw-routing-account-id",
            newestCursor: "opaque-cursor",
            lastScannedAtUTC: "2026-08-10T10:00:00.000Z"
        )
        let state = BridgeState(
            indexKeyBinding: BridgeIdentity.stateKeyBinding(from: stateKey),
            accounts: [
                "lane": AccountSyncState(chats: [fingerprint: locator]),
            ]
        )

        try await store.save(state)
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, state)
    }

    func testEncryptedLocatorAcceptsFourKiBCursorAndRejectsOneByteMore() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let stateKey = try provider.createStateKeyIfMissing()
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()

        let maximumCursor = String(repeating: "x", count: 4_091) + "\n🧭"
        XCTAssertEqual(maximumCursor.utf8.count, 4_096)
        let fingerprint = String(repeating: "a", count: 64)
        let locator = ChatSyncLocator(
            chatID: "raw-chat-id",
            routingAccountID: "raw-routing-account-id",
            newestCursor: maximumCursor,
            lastScannedAtUTC: "2026-08-10T10:00:00.000Z"
        )
        let accepted = BridgeState(
            indexKeyBinding: BridgeIdentity.stateKeyBinding(from: stateKey),
            accounts: [
                "lane": AccountSyncState(chats: [fingerprint: locator]),
            ]
        )

        try await store.save(accepted)
        let acceptedReloaded = try await store.load()
        XCTAssertEqual(acceptedReloaded, accepted)

        let oversizedLocator = ChatSyncLocator(
            chatID: locator.chatID,
            routingAccountID: locator.routingAccountID,
            newestCursor: maximumCursor + "x",
            lastScannedAtUTC: locator.lastScannedAtUTC
        )
        let oversized = BridgeState(
            indexKeyBinding: accepted.indexKeyBinding,
            accounts: [
                "lane": AccountSyncState(chats: [fingerprint: oversizedLocator]),
            ]
        )

        do {
            try await store.save(oversized)
            XCTFail("over-capacity persisted cursor was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }
        let preserved = try await store.load()
        XCTAssertEqual(preserved, accepted)
    }

    func testResetRefusesToRotateKeyWithPendingOutbox() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()
        let stateKey = try provider.createStateKeyIfMissing()
        let state = try stateWithPendingBatch(
            indexKeyBinding: BridgeIdentity.stateKeyBinding(from: stateKey)
        )
        try await store.save(state)
        let originalKey = try XCTUnwrap(provider.existingStateKey())

        do {
            try await store.resetIfOutboxEmpty()
            XCTFail("state key was rotated while the outbox was nonempty")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .invalidState)
        }
        XCTAssertEqual(try provider.existingStateKey(), originalKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateURL.path))
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, state)
    }

    func testResetRotatesKeyAndPersistsFreshState() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider(installationIdentityExists: true)
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)

        _ = try await store.load()
        try await store.save(try enabledState())
        let originalKey = try XCTUnwrap(provider.existingStateKey())
        let result = try await store.resetIfOutboxEmpty()

        XCTAssertEqual(result, .rotatedKeyRequiresEngineRecreation)
        XCTAssertNotEqual(try provider.existingStateKey(), originalKey)
        XCTAssertTrue(try provider.hasStateInitializationWitness())
        let replacementKey = try XCTUnwrap(provider.existingStateKey())
        let resetExpected = stateBoundToKey(BridgeState(), key: replacementKey)
        let resetState = try await store.load()
        XCTAssertEqual(resetState, resetExpected)
        try await store.save(BridgeState(syncEnabled: false))
        let reloaded = try await store.load()
        XCTAssertEqual(
            reloaded,
            stateBoundToKey(BridgeState(syncEnabled: false), key: replacementKey)
        )
        XCTAssertNotEqual(resetState.indexKeyBinding, BridgeIdentity.stateKeyBinding(from: originalKey))
        XCTAssertTrue(provider.hasInstallationIdentity)
    }

    func testResetOnPristineStoreIsNoOpEvenWhenReplacementWouldFail() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider(replacementFailure: .beforeUpdate)
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)

        let result = try await store.resetIfOutboxEmpty()

        XCTAssertEqual(result, .alreadyPristine)
        XCTAssertNil(try provider.existingStateKey())
        XCTAssertFalse(try provider.hasStateInitializationWitness())
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: stateURL.appendingPathExtension("reset-pending").path
        ))
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, BridgeState())
    }

    func testResetFailureBeforeKeyReplacementKeepsCurrentState() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()
        let current = try enabledState()
        try await store.save(current)
        provider.setReplacementFailure(.beforeUpdate)

        do {
            try await store.resetIfOutboxEmpty()
            XCTFail("injected replacement failure did not stop reset")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .keychain(-1))
        }

        let stagedURL = stateURL.appendingPathExtension("reset-pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        XCTAssertEqual(
            mode(from: try FileManager.default.attributesOfItem(atPath: stagedURL.path)),
            0o600
        )
        XCTAssertEqual(
            try stagedURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup,
            true
        )
        provider.setReplacementFailure(.none)
        let reloaded = try await store.load()
        XCTAssertEqual(reloaded, try stateBoundToProviderKey(current, provider: provider))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
    }

    func testResetFailureAfterKeyReplacementFinishesFromStagingOnLoad() async throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let stateURL = try stateFileURL(in: temporary)
        let provider = TestStateKeyProvider()
        let store = try EncryptedStateStore(fileURL: stateURL, keyProvider: provider)
        _ = try await store.load()
        try await store.save(try enabledState())
        provider.setReplacementFailure(.afterUpdate)

        do {
            try await store.resetIfOutboxEmpty()
            XCTFail("injected replacement failure did not stop reset")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .keychain(-1))
        }

        let stagedURL = stateURL.appendingPathExtension("reset-pending")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))
        provider.setReplacementFailure(.none)
        let reloaded = try await store.load()
        XCTAssertEqual(
            reloaded,
            try stateBoundToProviderKey(BridgeState(), provider: provider)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
    }

    func testProcessLockHasSingleOwnerAndPrivateModes() throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let lockURL = temporary
            .appendingPathComponent("UmbrellaBeeperBridge", isDirectory: true)
            .appendingPathComponent("bridge.lock")
        let first = try ProcessLock(fileURL: lockURL)
        let second = try ProcessLock(fileURL: lockURL)

        try first.acquire()
        XCTAssertThrowsError(try second.acquire()) { error in
            XCTAssertEqual(error as? BridgeFailure, .lockUnavailable)
        }
        XCTAssertEqual(
            mode(from: try FileManager.default.attributesOfItem(atPath: lockURL.path)),
            0o600
        )

        first.release()
        try second.acquire()
        second.release()
    }

    func testTwoApplicationHostsCannotOwnSameLeaseInOneProcess() throws {
        let temporary = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let lockURL = temporary
            .appendingPathComponent("UmbrellaBeeperBridge", isDirectory: true)
            .appendingPathComponent("bridge.lock")
        var first: BridgeApplicationLease? = try .acquire(testingFileURL: lockURL)
        XCTAssertNotNil(first)
        XCTAssertThrowsError(try BridgeApplicationLease.acquire(testingFileURL: lockURL)) { error in
            XCTAssertEqual(error as? BridgeFailure, .lockUnavailable)
        }
        first = nil
        XCTAssertNoThrow(try BridgeApplicationLease.acquire(testingFileURL: lockURL))
    }

    func testRootCannotBeUsedAsExplicitStateOrLockPath() {
        XCTAssertThrowsError(try EncryptedStateStore(fileURL: URL(fileURLWithPath: "/")))
        XCTAssertThrowsError(try ProcessLock(fileURL: URL(fileURLWithPath: "/")))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("beeper-security-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func stateFileURL(in temporary: URL) throws -> URL {
        let directory = temporary.appendingPathComponent(
            BridgePaths.applicationSupportComponent,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        return directory.appendingPathComponent("state-v1.aesgcm")
    }

    private func mode(from attributes: [FileAttributeKey: Any]) -> Int? {
        (attributes[.posixPermissions] as? NSNumber).map { $0.intValue & 0o777 }
    }

    private func setPrivatePermissions(directory: URL, file: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: directory.path
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: file.path
        )
    }

    private func enabledState() throws -> BridgeState {
        let origin = try CRMOrigin(URL(string: "https://crm.example.test")!)
        return BridgeState(
            syncEnabled: true,
            configuration: BridgeDurableConfiguration(
                canonicalCRMOrigin: origin.url.absoluteString,
                acceptedSecurityModelIdentifier: BridgeSecurityModel.identifier,
                acceptedHostBuildIdentifier: BridgeSecurityModel.hostBuildIdentifier,
                loopbackSourceAccepted: true,
                writerCoordinationAccepted: true
            ),
            destinationBinding: try BridgeIdentity.stateBinding(for: origin.url)
        )
    }

    private func stateBoundToProviderKey(
        _ state: BridgeState,
        provider: TestStateKeyProvider
    ) throws -> BridgeState {
        stateBoundToKey(state, key: try XCTUnwrap(provider.existingStateKey()))
    }

    private func stateBoundToKey(_ state: BridgeState, key: Data) -> BridgeState {
        var bound = state
        bound.indexKeyBinding = BridgeIdentity.stateKeyBinding(from: key)
        return bound
    }

    private func stateWithPendingBatch(indexKeyBinding: String) throws -> BridgeState {
        let accountLaneID = "beeper-account-v1-" + String(repeating: "a", count: 64)
        let network = "whatsapp"
        let peerID = "peer-1"
        let localDate = "2026-08-10"
        let dayKey = BridgeIdentity.dayKey(
            network: network,
            peerID: peerID,
            localDate: localDate
        )
        let day = DailyAggregate(
            network: network,
            peerID: peerID,
            displayName: nil,
            phoneE164: nil,
            email: nil,
            username: nil,
            localDate: localDate,
            revision: 1,
            dirty: false,
            exported: true
        )
        let batchID = UUID().uuidString.lowercased()
        let batch = CRMChatBatch(
            accountID: accountLaneID,
            batchID: batchID,
            sequence: 1,
            timezone: "Europe/Berlin",
            coverage: CRMCoverage(
                fromUTC: "2026-08-09T22:00:00.000Z",
                toUTC: "2026-08-10T22:00:00.000Z",
                complete: false
            ),
            identities: [CRMIdentity(network: network, peerID: peerID)],
            activityDays: [.deleted(network: network, peerID: peerID, localDate: localDate)]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let pending = PendingBatch(
            accountLaneID: accountLaneID,
            batchID: batchID,
            sequence: 1,
            body: try encoder.encode(batch),
            identityCount: 1,
            activityDayCount: 1,
            affectedDayRevisions: [dayKey: 1]
        )
        return BridgeState(
            indexKeyBinding: indexKeyBinding,
            accounts: [
                accountLaneID: AccountSyncState(days: [dayKey: day], outbox: [pending]),
            ]
        )
    }
}

private final class TestStateKeyProvider: @unchecked Sendable, StateKeyProviding {
    private let mutex = NSLock()
    private var key: Data?
    private var stateInitializationWitness: Bool
    private var replacementFailure: ReplacementFailure
    let hasInstallationIdentity: Bool

    init(
        key: Data? = nil,
        stateInitializationWitness: Bool = false,
        installationIdentityExists: Bool = false,
        replacementFailure: ReplacementFailure = .none
    ) {
        self.key = key
        self.stateInitializationWitness = stateInitializationWitness
        self.hasInstallationIdentity = installationIdentityExists
        self.replacementFailure = replacementFailure
    }

    func existingStateKey() throws -> Data? {
        mutex.withLock { key }
    }

    func createStateKeyIfMissing() throws -> Data {
        mutex.withLock {
            if let key { return key }
            let generated = Data(repeating: 0x5a, count: 32)
            key = generated
            return generated
        }
    }

    func replaceStateKey(with data: Data) throws {
        try mutex.withLock {
            if replacementFailure == .beforeUpdate { throw BridgeFailure.keychain(-1) }
            key = data
            if replacementFailure == .afterUpdate { throw BridgeFailure.keychain(-1) }
        }
    }

    func setReplacementFailure(_ failure: ReplacementFailure) {
        mutex.withLock { replacementFailure = failure }
    }

    func hasStateInitializationWitness() throws -> Bool {
        mutex.withLock { stateInitializationWitness }
    }

    func markStateInitialized() throws {
        mutex.withLock { stateInitializationWitness = true }
    }

    func clearStateInitializationWitness() throws {
        mutex.withLock { stateInitializationWitness = false }
    }

    func deleteStateKey() throws {
        mutex.withLock { key = nil }
    }
}

private enum ReplacementFailure {
    case none
    case beforeUpdate
    case afterUpdate
}
