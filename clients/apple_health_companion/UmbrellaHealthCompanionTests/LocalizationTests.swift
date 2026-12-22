import XCTest
@testable import UmbrellaHealthCompanion

final class LocalizationTests: XCTestCase {
    func testEveryTypedUIAndNoticeKeyResolvesInEnglishAndGerman() throws {
        for language in ["en", "de"] {
            let bundle = try languageBundle(language)

            for key in AppStringKey.allCases {
                XCTAssertNotEqual(
                    AppLocalization.text(key, bundle: bundle),
                    key.rawValue,
                    "Missing \(language) translation for \(key.rawValue)"
                )
            }
        }
    }

    func testEveryKnownStatusErrorResolvesInEnglishAndGerman() throws {
        for language in ["en", "de"] {
            let bundle = try languageBundle(language)

            for code in AppLocalization.knownErrorCodes {
                let key = "error.\(code)"
                XCTAssertNotEqual(
                    bundle.localizedString(forKey: key, value: nil, table: "Localizable"),
                    key,
                    "Missing \(language) translation for \(key)"
                )
            }
        }
    }

    func testAppAdvertisesEnglishAndGermanWithEnglishDevelopmentFallback() throws {
        let appBundle = try applicationBundle()

        XCTAssertTrue(appBundle.localizations.contains("en"))
        XCTAssertTrue(appBundle.localizations.contains("de"))
        XCTAssertEqual(appBundle.developmentLocalization, "en")
    }

    func testContinuedProcessingUsesBundleScopedWildcardRegistration() throws {
        let appBundle = try applicationBundle()
        let bundleIdentifier = try XCTUnwrap(appBundle.bundleIdentifier)
        let identifiers = try XCTUnwrap(
            appBundle.infoDictionary?["BGTaskSchedulerPermittedIdentifiers"] as? [String]
        )

        XCTAssertEqual(identifiers, ["\(bundleIdentifier).health-import.*"])
    }

    func testHealthKitPurposeStringIsLocalizedAndEnglishIsFallback() throws {
        let appBundle = try applicationBundle()
        let english = try languageBundle("en")
        let german = try languageBundle("de")

        XCTAssertEqual(
            appBundle.infoDictionary?["NSHealthShareUsageDescription"] as? String,
            "Umbrella Health reads selected HealthKit data to transfer it securely to your private Umbrella server."
        )
        XCTAssertEqual(
            english.localizedString(
                forKey: "NSHealthShareUsageDescription",
                value: nil,
                table: "InfoPlist"
            ),
            "Umbrella Health reads selected HealthKit data to transfer it securely to your private Umbrella server."
        )
        XCTAssertEqual(
            german.localizedString(
                forKey: "NSHealthShareUsageDescription",
                value: nil,
                table: "InfoPlist"
            ),
            "Umbrella Health liest ausgewählte HealthKit-Daten, um sie geschützt an deinen privaten Umbrella-Server zu übertragen."
        )
    }

    func testRepresentativeLanguageSelectionAndFormatting() throws {
        let english = try languageBundle("en")
        let german = try languageBundle("de")

        XCTAssertEqual(
            AppLocalization.text(.statusConfiguration, bundle: english),
            "Configuration"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusConfiguration, bundle: german),
            "Konfiguration"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusSyncActivityRunning, bundle: english),
            "synchronizing…"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusSyncActivityRunning, bundle: german),
            "Synchronisierung läuft …"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusSyncActivityQueued, bundle: english),
            "waiting for iOS to start"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusSyncActivityQueued, bundle: german),
            "wartet auf den Start durch iOS"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusTransferPaused, bundle: english),
            "paused"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusTransferPaused, bundle: german),
            "pausiert"
        )
        XCTAssertEqual(
            AppLocalization.text(.healthKitResume, bundle: english),
            "Resume transfer"
        )
        XCTAssertEqual(
            AppLocalization.text(.healthKitResume, bundle: german),
            "Übertragung fortsetzen"
        )
        XCTAssertEqual(
            AppLocalization.text(.continuedProcessingTitle, bundle: english),
            "Transfer in progress"
        )
        XCTAssertEqual(
            AppLocalization.text(.continuedProcessingSubtitle, bundle: english),
            "Progress is saved automatically"
        )
        XCTAssertEqual(
            AppLocalization.text(.continuedProcessingTitle, bundle: german),
            "Übertragung läuft"
        )
        XCTAssertEqual(
            AppLocalization.text(.continuedProcessingSubtitle, bundle: german),
            "Fortschritt wird automatisch gespeichert"
        )
        for value in [
            AppLocalization.text(.continuedProcessingTitle, bundle: english),
            AppLocalization.text(.continuedProcessingSubtitle, bundle: english),
            AppLocalization.text(.continuedProcessingTitle, bundle: german),
            AppLocalization.text(.continuedProcessingSubtitle, bundle: german)
        ] {
            let normalized = value.lowercased()
            for forbidden in [
                "health", "gesund", "data", "daten", "server", "endpoint", "endpunkt",
                "patient", "phi", "private", "privat"
            ] {
                XCTAssertFalse(normalized.contains(forbidden), "system-visible text contains \(forbidden)")
            }
        }
        XCTAssertTrue(
            AppLocalization.text(.statusAcceptedBatchesSinceLaunch, bundle: english)
                .contains("since launch")
        )
        XCTAssertTrue(
            AppLocalization.text(.statusAcceptedBatchesSinceLaunch, bundle: german)
                .contains("seit App-Start")
        )
        XCTAssertTrue(
            AppLocalization.text(.statusImportProgressBaselineUnavailable, bundle: english)
                .contains("Historical progress")
        )
        XCTAssertTrue(
            AppLocalization.text(.statusImportProgressBaselineUnavailable, bundle: german)
                .contains("Historischer Fortschritt")
        )
        XCTAssertTrue(
            AppLocalization.text(.statusImportReceiptBoundary, bundle: english)
                .contains("does not mean projected")
        )
        XCTAssertTrue(
            AppLocalization.text(.statusImportReceiptBoundary, bundle: german)
                .contains("nicht in MCP-Reads projiziert")
        )
        XCTAssertTrue(
            AppLocalization.resetMessage(
                pendingBatchCount: 1,
                bundle: english,
                locale: Locale(identifier: "en_US")
            ).contains("1 pending batch")
        )
        XCTAssertTrue(
            AppLocalization.resetMessage(
                pendingBatchCount: 2,
                bundle: german,
                locale: Locale(identifier: "de_DE")
            ).contains("2 ausstehende Batches")
        )
    }

    func testCompactRecordAndBatchCountsUseCorrectLanguageAndNumber() throws {
        let english = try languageBundle("en")
        let german = try languageBundle("de")

        XCTAssertEqual(
            AppLocalization.recordBatchSummary(
                recordCount: 1,
                batchCount: 1,
                bundle: english,
                locale: Locale(identifier: "en_US")
            ),
            "1 record · 1 batch"
        )
        XCTAssertEqual(
            AppLocalization.recordBatchSummary(
                recordCount: 700,
                batchCount: 7,
                bundle: english,
                locale: Locale(identifier: "en_US")
            ),
            "700 records · 7 batches"
        )
        XCTAssertEqual(
            AppLocalization.recordBatchSummary(
                recordCount: 1,
                batchCount: 1,
                bundle: german,
                locale: Locale(identifier: "de_DE")
            ),
            "1 Datensatz · 1 Batch"
        )
        XCTAssertEqual(
            AppLocalization.recordBatchSummary(
                recordCount: 700,
                batchCount: 7,
                bundle: german,
                locale: Locale(identifier: "de_DE")
            ),
            "700 Datensätze · 7 Batches"
        )
    }

    func testCompactSyncStatusDistinguishesRollingBufferFromCumulativeIntake() throws {
        let english = try languageBundle("en")
        let german = try languageBundle("de")

        XCTAssertEqual(
            AppLocalization.text(.statusCurrentUploadBuffer, bundle: english),
            "Current upload buffer"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusCurrentUploadBuffer, bundle: german),
            "Aktueller Upload-Puffer"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusServerConfirmedRecords, bundle: english),
            "Intake accepted so far"
        )
        XCTAssertEqual(
            AppLocalization.text(.statusServerConfirmedRecords, bundle: german),
            "Bisher vom Intake angenommen"
        )

        for value in [
            AppLocalization.text(.statusCurrentUploadBuffer, bundle: english),
            AppLocalization.text(.statusCurrentUploadBuffer, bundle: german),
            AppLocalization.text(.statusServerConfirmedRecords, bundle: english),
            AppLocalization.text(.statusServerConfirmedRecords, bundle: german)
        ] {
            let normalized = value.lowercased()
            XCTAssertFalse(normalized.contains("total"))
            XCTAssertFalse(normalized.contains("gesamt"))
            XCTAssertFalse(normalized.contains("remaining"))
            XCTAssertFalse(normalized.contains("verbleibend"))
        }

        let migrated = SyncStatusSnapshot(
            pendingBatchCount: 7,
            pendingRecordCount: 700,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: false,
            serverConfirmedRecordCount: 123_456
        )
        XCTAssertEqual(
            currentUploadBufferValue(
                status: migrated,
                bundle: german,
                locale: Locale(identifier: "de_DE")
            ),
            "700 Datensätze · 7 Batches"
        )
        XCTAssertEqual(
            serverConfirmedRecordValue(
                status: migrated,
                bundle: english,
                locale: Locale(identifier: "en_US")
            ),
            "at least 123,456"
        )
        XCTAssertEqual(
            serverConfirmedRecordValue(
                status: migrated,
                bundle: german,
                locale: Locale(identifier: "de_DE")
            ),
            "mindestens 123.456"
        )

        let unavailable = SyncStatusSnapshot(
            pendingBatchCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: ["state_unavailable"],
            importProgressBaselineAvailable: true,
            serverConfirmedRecordCount: 123_456
        )
        XCTAssertEqual(currentUploadBufferValue(status: unavailable, bundle: english), "—")
        XCTAssertEqual(serverConfirmedRecordValue(status: unavailable, bundle: english), "—")

        let exact = SyncStatusSnapshot(
            pendingBatchCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: true,
            serverConfirmedRecordCount: 0
        )
        XCTAssertEqual(serverConfirmedRecordValue(status: exact, bundle: english), "0")
    }

    func testDefaultErrorSummariesNeverExposeMachineCodes() throws {
        for language in ["en", "de"] {
            let bundle = try languageBundle(language)

            for code in AppLocalization.knownErrorCodes {
                let summary = AppLocalization.errorSummaryDescription(code, bundle: bundle)
                XCTAssertFalse(
                    summary.contains(code),
                    "Default \(language) summary exposes machine code \(code)"
                )
            }

            let unknownCode = "future_server_code"
            let unknownSummary = AppLocalization.errorSummaryDescription(
                unknownCode,
                bundle: bundle
            )
            XCTAssertFalse(unknownSummary.contains(unknownCode))
            XCTAssertTrue(
                AppLocalization.errorDescription(
                    unknownCode,
                    bundle: bundle,
                    locale: Locale(identifier: language)
                ).contains(unknownCode),
                "Technical details must retain the raw code"
            )
        }
    }

    func testCapacitySummaryExplainsLosslessRecoveryWithoutMachineCode() throws {
        let code = "quantity_series_spool_capacity_reached"
        let englishBundle = try languageBundle("en")
        let germanBundle = try languageBundle("de")
        let english = AppLocalization.capacityRecoverySummary(
            pendingRecordCount: 700,
            pendingBatchCount: 7,
            bundle: englishBundle,
            locale: Locale(identifier: "en_US")
        )
        let german = AppLocalization.capacityRecoverySummary(
            pendingRecordCount: 700,
            pendingBatchCount: 7,
            bundle: germanBundle,
            locale: Locale(identifier: "de_DE")
        )

        XCTAssertEqual(
            AppLocalization.text(.statusCapacityWarningTitle, bundle: englishBundle),
            "Local storage full"
        )
        XCTAssertTrue(english.contains("700 records · 7 batches"))
        XCTAssertTrue(english.contains("Resume transfer"))
        XCTAssertTrue(english.contains("do not delete or reset the app"))
        XCTAssertTrue(english.contains("uninstalling would lose this local queue"))
        XCTAssertFalse(english.contains(code))

        XCTAssertEqual(
            AppLocalization.text(.statusCapacityWarningTitle, bundle: germanBundle),
            "Lokaler Speicher voll"
        )
        XCTAssertTrue(german.contains("700 Datensätze · 7 Batches"))
        XCTAssertTrue(german.contains("Übertragung fortsetzen"))
        XCTAssertTrue(german.contains("App nicht löschen oder zurücksetzen"))
        XCTAssertTrue(german.contains("Deinstallation ginge diese lokale Warteschlange verloren"))
        XCTAssertFalse(german.contains(code))

        XCTAssertTrue(
            AppLocalization.errorDescription(
                code,
                bundle: englishBundle,
                locale: Locale(identifier: "en_US")
            ).contains(code),
            "The optional technical disclosure must retain the machine code"
        )
    }

    func testCompositePromptLocalizesKnownKindsProvidersAndDates() throws {
        let prompt = CompositeConflictPrompt(
            token: UUID(),
            kind: "Schlaf-Session",
            providerType: "HealthKit Sleep Analysis",
            startedAt: "2026-08-02T20:15:00.000Z",
            endedAt: "2026-08-02T21:15:00.000Z"
        )
        let english = AppLocalization.compositeConflictMessage(
            prompt,
            bundle: try languageBundle("en"),
            locale: Locale(identifier: "en_US")
        )
        let german = AppLocalization.compositeConflictMessage(
            prompt,
            bundle: try languageBundle("de"),
            locale: Locale(identifier: "de_DE")
        )

        XCTAssertTrue(english.contains("Sleep session"))
        XCTAssertTrue(english.contains("HealthKit Sleep Analysis"))
        XCTAssertTrue(german.contains("Schlaf-Session"))
        XCTAssertTrue(german.contains("HealthKit-Schlafanalyse"))
        XCTAssertFalse(english.contains("2026-08-02T20:15:00.000Z"))
        XCTAssertFalse(german.contains("2026-08-02T20:15:00.000Z"))
    }

    func testImportProgressPresentationDistinguishesInactivePausedAndUnavailable() {
        let fresh = SyncStatusSnapshot(
            pendingBatchCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: true,
            importCatchUpComplete: false
        )
        let paused = SyncStatusSnapshot(
            pendingBatchCount: 7,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: ["quantity_series_spool_capacity_reached"],
            importProgressBaselineAvailable: false,
            importCatchUpComplete: false
        )
        let unavailable = SyncStatusSnapshot(
            pendingBatchCount: 0,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: ["state_unavailable"]
        )
        let active = SyncStatusSnapshot(
            pendingBatchCount: 1,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            importProgressBaselineAvailable: true,
            importCatchUpComplete: false,
            discoveredRecordCount: 100,
            serverConfirmedRecordCount: 75,
            knownOpenRecordCount: 25
        )
        let running = SyncStatusSnapshot(
            pendingBatchCount: 1,
            quarantinedBatchCount: 0,
            compositeConflictBatchCount: 0,
            lastSuccessfulUploadAt: nil,
            errorCodes: [],
            isSynchronizing: true,
            importProgressBaselineAvailable: true,
            importCatchUpComplete: false,
            discoveredRecordCount: 100,
            serverConfirmedRecordCount: 75,
            knownOpenRecordCount: 25
        )

        XCTAssertEqual(
            importProgressDisplayState(
                syncEnabled: false,
                syncActionRequested: false,
                status: fresh
            ),
            .notStarted
        )
        XCTAssertFalse(fresh.hasTransferActivity)
        XCTAssertEqual(
            importProgressDisplayState(
                syncEnabled: false,
                syncActionRequested: false,
                status: paused
            ),
            .paused
        )
        XCTAssertTrue(paused.hasTransferActivity)
        XCTAssertEqual(
            importProgressDisplayState(
                syncEnabled: false,
                syncActionRequested: false,
                status: unavailable
            ),
            .unavailable
        )
        XCTAssertTrue(unavailable.isStateUnavailable)
        XCTAssertFalse(unavailable.hasTransferActivity)
        XCTAssertEqual(
            importProgressDisplayState(
                syncEnabled: true,
                syncActionRequested: false,
                status: active
            ),
            .waiting
        )
        XCTAssertEqual(
            importProgressDisplayState(
                syncEnabled: true,
                syncActionRequested: true,
                status: active
            ),
            .queued
        )
        XCTAssertEqual(
            importProgressDisplayState(
                syncEnabled: true,
                syncActionRequested: true,
                status: running
            ),
            .determining
        )
    }

    func testPrimaryStatusHidesRedundantPausedQueuedAndRunningProgressRows() {
        XCTAssertFalse(
            showsPrimarySyncActivity(
                syncActionRequested: false,
                isSynchronizing: false
            )
        )
        XCTAssertTrue(
            showsPrimarySyncActivity(
                syncActionRequested: true,
                isSynchronizing: false
            )
        )
        XCTAssertTrue(
            showsPrimarySyncActivity(
                syncActionRequested: false,
                isSynchronizing: true
            )
        )

        XCTAssertFalse(showsPrimaryImportProgress(.notStarted))
        XCTAssertFalse(showsPrimaryImportProgress(.paused))
        XCTAssertFalse(showsPrimaryImportProgress(.queued))
        XCTAssertFalse(showsPrimaryImportProgress(.determining))
        XCTAssertTrue(showsPrimaryImportProgress(.waiting))
        XCTAssertTrue(showsPrimaryImportProgress(.baselineUnavailable))
        XCTAssertTrue(showsPrimaryImportProgress(.unavailable))
        XCTAssertTrue(showsPrimaryImportProgress(.determinate(0.75)))
    }

    func testEveryKnownWorkoutProviderTypeHasEnglishAndGermanDisplayText() throws {
        let english = try languageBundle("en")
        let german = try languageBundle("de")

        for providerType in AppLocalization.knownWorkoutProviderTypes {
            let prompt = CompositeConflictPrompt(
                token: UUID(),
                kind: "Workout",
                providerType: providerType,
                startedAt: "2026-08-02T20:15:00.000Z",
                endedAt: "2026-08-02T21:15:00.000Z"
            )
            let englishMessage = AppLocalization.compositeConflictMessage(
                prompt,
                bundle: english,
                locale: Locale(identifier: "en_US")
            )
            let germanMessage = AppLocalization.compositeConflictMessage(
                prompt,
                bundle: german,
                locale: Locale(identifier: "de_DE")
            )

            XCTAssertFalse(englishMessage.contains(providerType))
            XCTAssertFalse(germanMessage.contains(providerType))
        }
    }

    func testUnknownServerErrorRemainsDiagnosableInBothLanguages() throws {
        XCTAssertEqual(
            AppLocalization.errorDescription(
                "future_server_code",
                bundle: try languageBundle("en"),
                locale: Locale(identifier: "en_US")
            ),
            "Technical error (future_server_code)"
        )
        XCTAssertEqual(
            AppLocalization.errorDescription(
                "future_server_code",
                bundle: try languageBundle("de"),
                locale: Locale(identifier: "de_DE")
            ),
            "Technischer Fehler (future_server_code)"
        )
    }

    private func applicationBundle() throws -> Bundle {
        if Bundle.main.bundleIdentifier == "app.mcpumbrella.healthcompanion" {
            return Bundle.main
        }

        if let bundle = Bundle.allBundles.first(where: {
            $0.bundleIdentifier == "app.mcpumbrella.healthcompanion"
        }) {
            return bundle
        }

        throw XCTSkip("The hosted application bundle is unavailable")
    }

    private func languageBundle(_ language: String) throws -> Bundle {
        let appBundle = try applicationBundle()
        guard let url = appBundle.url(forResource: language, withExtension: "lproj"),
              let bundle = Bundle(url: url) else {
            XCTFail("Missing \(language).lproj in the application bundle")
            throw NSError(domain: "LocalizationTests", code: 1)
        }
        return bundle
    }
}
