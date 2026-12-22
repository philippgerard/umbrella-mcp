import Foundation

enum AppStringKey: String, CaseIterable, Sendable {
    case statusSection = "status.section"
    case statusConfiguration = "status.configuration"
    case statusConfigurationProtected = "status.configuration.protected"
    case statusConfigurationMissing = "status.configuration.missing"
    case statusTransfer = "status.transfer"
    case statusTransferActive = "status.transfer.active"
    case statusTransferPaused = "status.transfer.paused"
    case statusTransferInactive = "status.transfer.inactive"
    case statusTransferUnavailable = "status.transfer.unavailable"
    case statusSyncActivity = "status.sync_activity"
    case statusSyncActivityRunning = "status.sync_activity.running"
    case statusSyncActivityQueued = "status.sync_activity.queued"
    case statusSyncActivityPending = "status.sync_activity.pending"
    case statusSyncActivityIdle = "status.sync_activity.idle"
    case statusImportProgress = "status.import_progress"
    case statusImportProgressDetermining = "status.import_progress.determining"
    case statusImportProgressNotStarted = "status.import_progress.not_started"
    case statusImportProgressPaused = "status.import_progress.paused"
    case statusImportProgressUnavailable = "status.import_progress.unavailable"
    case statusImportProgressQueued = "status.import_progress.queued"
    case statusImportProgressWaiting = "status.import_progress.waiting"
    case statusImportProgressCurrent = "status.import_progress.current"
    case statusImportProgressBaselineUnavailable = "status.import_progress.baseline_unavailable"
    case statusDiscoveredRecordsSoFar = "status.discovered_records_so_far"
    case statusDiscoveredRecordsTotal = "status.discovered_records_total"
    case statusServerConfirmedRecords = "status.server_confirmed_records"
    case statusKnownOpenRecords = "status.known_open_records"
    case statusResolvedWithoutConfirmationRecords = "status.resolved_without_confirmation_records"
    case statusCurrentUploadBuffer = "status.current_upload_buffer"
    case statusAcceptedSinceLaunch = "status.accepted_since_launch"
    case statusCountRecordOne = "status.count.record.one"
    case statusCountRecordOther = "status.count.record.other"
    case statusCountBatchOne = "status.count.batch.one"
    case statusCountBatchOther = "status.count.batch.other"
    case statusCountAtLeast = "status.count.at_least"
    case statusImportReceiptBoundary = "status.import_receipt_boundary"
    case statusPendingBatches = "status.pending_batches"
    case statusAcceptedBatchesSinceLaunch = "status.accepted_batches_since_launch"
    case statusAcceptedRecordsSinceLaunch = "status.accepted_records_since_launch"
    case statusManuallyBlocked = "status.manually_blocked"
    case statusLastConfirmedUpload = "status.last_confirmed_upload"
    case statusNoUploadYet = "status.no_upload_yet"
    case statusNotices = "status.notices"
    case statusCapacityWarningTitle = "status.capacity_warning.title"
    case statusCapacityRecoveryFormat = "status.capacity_warning.recovery_format"
    case statusCountDetails = "status.count_details"
    case statusTechnicalDetails = "status.technical_details"
    case advancedDetails = "advanced_details"

    case configurationIngestToken = "configuration.ingest_token"
    case configurationSaveProtected = "configuration.save_protected"
    case configurationManualCanary = "configuration.manual_canary"
    case configurationManualCanaryFooter = "configuration.manual_canary.footer"
    case configurationNewIngestToken = "configuration.new_ingest_token"
    case configurationReplaceToken = "configuration.replace_token"
    case configurationReset = "configuration.reset"
    case configurationServerBinding = "configuration.server_binding"
    case configurationServerBindingFooter = "configuration.server_binding.footer"

    case healthKitCheckAuthorizationLocally = "healthkit.check_authorization_locally"
    case healthKitAuthorizeAndEnable = "healthkit.authorize_and_enable"
    case healthKitResume = "healthkit.resume"
    case healthKitSynchronizeNow = "healthkit.synchronize_now"
    case healthKitSyncInProgress = "healthkit.sync_in_progress"
    case healthKitSyncQueued = "healthkit.sync_queued"
    case healthKitPause = "healthkit.pause"
    case healthKitRetryBlocked = "healthkit.retry_blocked"
    case healthKitResolveComposite = "healthkit.resolve_composite"
    case healthKitSection = "healthkit.section"
    case healthKitFooter = "healthkit.footer"
    case healthKitScopeTitle = "healthkit.scope.title"
    case healthKitScopeBody = "healthkit.scope.body"
    case continuedProcessingTitle = "continued_processing.title"
    case continuedProcessingSubtitle = "continued_processing.subtitle"

    case navigationTitle = "navigation.title"
    case actionCancel = "action.cancel"
    case resetDialogTitle = "reset.dialog.title"
    case resetDialogConfirm = "reset.dialog.confirm"
    case resetDialogMessageOne = "reset.dialog.message.one"
    case resetDialogMessageOther = "reset.dialog.message.other"
    case conflictDialogTitle = "conflict.dialog.title"
    case conflictDialogConfirm = "conflict.dialog.confirm"
    case conflictDialogMessage = "conflict.dialog.message"

    case noticeLocalStorageUnavailable = "notice.local_storage_unavailable"
    case noticeConfigurationSaved = "notice.configuration_saved"
    case noticeInvalidEndpoint = "notice.invalid_endpoint"
    case noticeInvalidToken = "notice.invalid_token"
    case noticeEndpointChangeRequiresReset = "notice.endpoint_change_requires_reset"
    case noticeDestinationBindingMissing = "notice.destination_binding_missing"
    case noticeConfigurationSaveFailed = "notice.configuration_save_failed"
    case noticeTokenReplaced = "notice.token_replaced"
    case noticeReplacementTokenInvalid = "notice.replacement_token_invalid"
    case noticeTokenReplacementFailed = "notice.token_replacement_failed"
    case noticeConfigurationReset = "notice.configuration_reset"
    case noticePendingDataPreventsReset = "notice.pending_data_prevents_reset"
    case noticeResetFailed = "notice.reset_failed"
    case noticeBatchesRequeued = "notice.batches_requeued"
    case noticeBatchRequeueFailed = "notice.batch_requeue_failed"
    case noticeCompositeConfirmed = "notice.composite_confirmed"
    case noticeCompositeChanged = "notice.composite_changed"
    case noticeCompositeConfirmationFailed = "notice.composite_confirmation_failed"
    case noticeAuthorizationCompleted = "notice.authorization_completed"
    case noticeHealthKitPreparationFailed = "notice.healthkit_preparation_failed"
    case noticeLocalAuthorizationCompleted = "notice.local_authorization_completed"
    case noticeLocalAuthorizationFailed = "notice.local_authorization_failed"
    case noticeSyncCompleted = "notice.sync_completed"
    case noticeSyncNeedsAttention = "notice.sync_needs_attention"
    case noticeBackgroundSyncScheduled = "notice.background_sync_scheduled"
    case noticeSynchronizationPaused = "notice.synchronization_paused"
    case noticeSynchronizationPauseFailed = "notice.synchronization_pause_failed"

    case errorKnownFormat = "error.known_format"
    case errorUnknownFormat = "error.unknown_format"
    case errorUnknownSummary = "error.unknown_summary"
    case compositeKindWorkout = "composite.kind.workout"
    case compositeKindSleepSession = "composite.kind.sleep_session"
    case compositeKindUnknownFormat = "composite.kind.unknown_format"
    case providerSleepAnalysis = "provider.sleep_analysis"
    case providerUnknownFormat = "provider.unknown_format"
}

enum AppLocalization {
    static let knownWorkoutProviderTypes: [String] = [
        "HKWorkoutActivityTypeWalking",
        "HKWorkoutActivityTypeRunning",
        "HKWorkoutActivityTypeCycling",
        "HKWorkoutActivityTypeSwimming",
        "HKWorkoutActivityTypeHiking",
        "HKWorkoutActivityTypeRowing",
        "HKWorkoutActivityTypePaddleSports",
        "HKWorkoutActivityTypeCrossCountrySkiing",
        "HKWorkoutActivityTypeDownhillSkiing",
        "HKWorkoutActivityTypeSkatingSports",
        "HKWorkoutActivityTypeWheelchairWalkPace",
        "HKWorkoutActivityTypeWheelchairRunPace",
        "HKWorkoutActivityTypeSwimBikeRun",
        "HKWorkoutActivityTypeElliptical",
        "HKWorkoutActivityTypeYoga",
        "HKWorkoutActivityTypeTraditionalStrengthTraining",
        "HKWorkoutActivityTypeFunctionalStrengthTraining",
        "HKWorkoutActivityTypeHighIntensityIntervalTraining",
        "HKWorkoutActivityTypeCoreTraining",
        "HKWorkoutActivityTypeFlexibility",
        "HKWorkoutActivityTypeOther"
    ]

    static let knownErrorCodes: [String] = [
        "authentication_failed",
        "batch_encoding_failed",
        "batch_too_large",
        "capture_failed",
        "composite_conflict_requires_resolution",
        "composite_reread_failed",
        "configuration_missing",
        "configuration_reset_in_progress",
        "destination_binding_mismatch",
        "health_anchor_invalid",
        "health_data_unavailable",
        "health_object_invalid",
        "health_object_missing",
        "invalid_http_response",
        "invalid_local_batch",
        "invalid_local_series",
        "invalid_local_series_endpoint",
        "invalid_revision_hints",
        "invalid_series_chunk_receipt",
        "invalid_series_chunk_response",
        "invalid_server_receipt",
        "outbox_byte_capacity_reached",
        "outbox_capacity_reached",
        "oversized_series_chunk_response",
        "oversized_server_response",
        "projection_queue_deferred",
        "protected_data_unavailable",
        "quantity_series_incomplete",
        "quantity_series_spool_capacity_reached",
        "quantity_series_spool_unavailable",
        "record_exceeds_transport_limit",
        "series_chunk_encoding_failed",
        "series_chunk_too_large",
        "series_incomplete",
        "series_prefix_missing",
        "series_spool_cleanup_failed",
        "series_spool_progress_unavailable",
        "series_spool_unavailable",
        "stale_base_revision",
        "state_unavailable",
        "transport_unavailable",
        "unsupported_composite_refresh",
        "workout_activities_too_large",
        "workout_activity_missing"
    ]

    static func text(_ key: AppStringKey, bundle: Bundle = .main) -> String {
        bundle.localizedString(forKey: key.rawValue, value: nil, table: "Localizable")
    }

    static func resetMessage(
        pendingBatchCount: Int,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        let key: AppStringKey = pendingBatchCount == 1
            ? .resetDialogMessageOne
            : .resetDialogMessageOther
        return format(key, arguments: [pendingBatchCount], bundle: bundle, locale: locale)
    }

    static func compositeConflictMessage(
        _ prompt: CompositeConflictPrompt,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        format(
            .conflictDialogMessage,
            arguments: [
                compositeKind(prompt.kind, bundle: bundle, locale: locale),
                providerType(prompt.providerType, bundle: bundle, locale: locale),
                displayTimestamp(prompt.startedAt, locale: locale),
                displayTimestamp(prompt.endedAt, locale: locale)
            ],
            bundle: bundle,
            locale: locale
        )
    }

    static func recordBatchSummary(
        recordCount: Int,
        batchCount: Int,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        let recordKey: AppStringKey = recordCount == 1
            ? .statusCountRecordOne
            : .statusCountRecordOther
        let batchKey: AppStringKey = batchCount == 1
            ? .statusCountBatchOne
            : .statusCountBatchOther

        return [
            format(recordKey, arguments: [recordCount], bundle: bundle, locale: locale),
            format(batchKey, arguments: [batchCount], bundle: bundle, locale: locale)
        ].joined(separator: " · ")
    }

    static func atLeastCount(
        _ count: Int,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        format(
            .statusCountAtLeast,
            arguments: [count],
            bundle: bundle,
            locale: locale
        )
    }

    static func capacityRecoverySummary(
        pendingRecordCount: Int,
        pendingBatchCount: Int,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        format(
            .statusCapacityRecoveryFormat,
            arguments: [
                recordBatchSummary(
                    recordCount: pendingRecordCount,
                    batchCount: pendingBatchCount,
                    bundle: bundle,
                    locale: locale
                ),
                text(.healthKitResume, bundle: bundle)
            ],
            bundle: bundle,
            locale: locale
        )
    }

    static func errorSummaryDescriptions(
        _ codes: [String],
        bundle: Bundle = .main
    ) -> String {
        codes.map { errorSummaryDescription($0, bundle: bundle) }
            .joined(separator: "\n")
    }

    static func errorSummaryDescription(
        _ code: String,
        bundle: Bundle = .main
    ) -> String {
        let messageKey = "error.\(code)"
        let message = bundle.localizedString(forKey: messageKey, value: nil, table: "Localizable")

        return message == messageKey
            ? text(.errorUnknownSummary, bundle: bundle)
            : message
    }

    static func errorDescriptions(
        _ codes: [String],
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        codes.map { errorDescription($0, bundle: bundle, locale: locale) }
            .joined(separator: "\n")
    }

    static func errorDescription(
        _ code: String,
        bundle: Bundle = .main,
        locale: Locale = .current
    ) -> String {
        let messageKey = "error.\(code)"
        let message = bundle.localizedString(forKey: messageKey, value: nil, table: "Localizable")

        guard message != messageKey else {
            return format(.errorUnknownFormat, arguments: [code], bundle: bundle, locale: locale)
        }

        return format(
            .errorKnownFormat,
            arguments: [message, code],
            bundle: bundle,
            locale: locale
        )
    }

    private static func compositeKind(
        _ rawValue: String,
        bundle: Bundle,
        locale: Locale
    ) -> String {
        switch rawValue {
        case "Workout":
            text(.compositeKindWorkout, bundle: bundle)
        case "Schlaf-Session":
            text(.compositeKindSleepSession, bundle: bundle)
        default:
            format(
                .compositeKindUnknownFormat,
                arguments: [rawValue],
                bundle: bundle,
                locale: locale
            )
        }
    }

    private static func providerType(
        _ rawValue: String,
        bundle: Bundle,
        locale: Locale
    ) -> String {
        if rawValue == "HealthKit Sleep Analysis" {
            return text(.providerSleepAnalysis, bundle: bundle)
        }

        let prefix = "HKWorkoutActivityType"
        guard rawValue.hasPrefix(prefix) else {
            return format(
                .providerUnknownFormat,
                arguments: [rawValue],
                bundle: bundle,
                locale: locale
            )
        }
        let suffix = String(rawValue.dropFirst(prefix.count))
        let key = "workout.\(snakeCase(suffix))"
        let localized = bundle.localizedString(forKey: key, value: nil, table: "Localizable")
        return localized == key
            ? format(
                .providerUnknownFormat,
                arguments: [rawValue],
                bundle: bundle,
                locale: locale
            )
            : localized
    }

    private static func displayTimestamp(_ rawValue: String, locale: Locale) -> String {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]

        guard let date = fractional.date(from: rawValue) ?? plain.date(from: rawValue) else {
            return rawValue
        }

        return date.formatted(
            Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale)
        )
    }

    private static func format(
        _ key: AppStringKey,
        arguments: [CVarArg],
        bundle: Bundle,
        locale: Locale
    ) -> String {
        String(format: text(key, bundle: bundle), locale: locale, arguments: arguments)
    }

    private static func snakeCase(_ value: String) -> String {
        value.unicodeScalars.reduce(into: "") { result, scalar in
            if CharacterSet.uppercaseLetters.contains(scalar), !result.isEmpty {
                result.append("_")
            }
            result.append(String(scalar).lowercased())
        }
    }
}
