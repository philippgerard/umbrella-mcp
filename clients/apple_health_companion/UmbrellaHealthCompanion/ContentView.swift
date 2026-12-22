import SwiftUI

enum ImportProgressDisplayState: Equatable {
    case determinate(Double)
    case unavailable
    case notStarted
    case paused
    case baselineUnavailable
    case queued
    case waiting
    case determining
}

func importProgressDisplayState(
    syncEnabled: Bool,
    syncActionRequested: Bool,
    status: SyncStatusSnapshot
) -> ImportProgressDisplayState {
    if status.isStateUnavailable { return .unavailable }
    if let progress = status.determinateImportProgress { return .determinate(progress) }
    if !syncEnabled {
        return status.hasTransferActivity ? .paused : .notStarted
    }
    if status.importCatchUpComplete { return .baselineUnavailable }
    if status.isSynchronizing { return .determining }
    return syncActionRequested ? .queued : .waiting
}

func showsPrimarySyncActivity(
    syncActionRequested: Bool,
    isSynchronizing: Bool
) -> Bool {
    syncActionRequested || isSynchronizing
}

func showsPrimaryImportProgress(_ state: ImportProgressDisplayState) -> Bool {
    switch state {
    case .determinate, .unavailable, .baselineUnavailable, .waiting:
        true
    case .notStarted, .paused, .queued, .determining:
        false
    }
}

func currentUploadBufferValue(
    status: SyncStatusSnapshot,
    bundle: Bundle = .main,
    locale: Locale = .current
) -> String {
    guard !status.isStateUnavailable else { return "—" }
    return AppLocalization.recordBatchSummary(
        recordCount: status.pendingRecordCount,
        batchCount: status.pendingBatchCount,
        bundle: bundle,
        locale: locale
    )
}

func serverConfirmedRecordValue(
    status: SyncStatusSnapshot,
    bundle: Bundle = .main,
    locale: Locale = .current
) -> String {
    guard !status.isStateUnavailable else { return "—" }
    if status.importProgressBaselineAvailable {
        return "\(status.serverConfirmedRecordCount)"
    }
    guard status.serverConfirmedRecordCount > 0 else { return "—" }
    return AppLocalization.atLeastCount(
        status.serverConfirmedRecordCount,
        bundle: bundle,
        locale: locale
    )
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var confirmingReset = false
    @State private var confirmingCompositeConflict = false

    private var syncActivityVisible: Bool {
        showsPrimarySyncActivity(
            syncActionRequested: model.isSyncActionRequested,
            isSynchronizing: model.status.isSynchronizing
        )
    }

    private var syncActivityLabelKey: AppStringKey {
        if model.status.isSynchronizing { return .statusSyncActivityRunning }
        if model.isSyncActionRequested { return .statusSyncActivityQueued }
        if model.status.pendingBatchCount > 0 { return .statusSyncActivityPending }
        return .statusSyncActivityIdle
    }

    private var primaryTransferActionLabelKey: AppStringKey {
        model.status.hasTransferActivity ? .healthKitResume : .healthKitAuthorizeAndEnable
    }

    private var transferStatusLabelKey: AppStringKey {
        if model.status.isStateUnavailable { return .statusTransferUnavailable }
        if model.syncEnabled { return .statusTransferActive }
        return model.status.hasTransferActivity
            ? .statusTransferPaused
            : .statusTransferInactive
    }

    private var importProgressState: ImportProgressDisplayState {
        importProgressDisplayState(
            syncEnabled: model.syncEnabled,
            syncActionRequested: model.isSyncActionRequested,
            status: model.status
        )
    }

    private var hasQuantitySeriesCapacityWarning: Bool {
        model.status.errorCodes.contains("quantity_series_spool_capacity_reached")
    }

    private var standardErrorCodes: [String] {
        model.status.errorCodes.filter { $0 != "quantity_series_spool_capacity_reached" }
    }

    private var healthKitControlsVisible: Bool {
        !model.isConfigured
            || model.syncEnabled
            || model.status.quarantinedBatchCount > 0
            || syncActivityVisible
            || model.isWorking
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(AppLocalization.text(.statusSection)) {
                    LabeledContent(
                        AppLocalization.text(.statusConfiguration),
                        value: AppLocalization.text(
                            model.isConfigured
                                ? .statusConfigurationProtected
                                : .statusConfigurationMissing
                        )
                    )
                    LabeledContent(
                        AppLocalization.text(.statusTransfer),
                        value: AppLocalization.text(transferStatusLabelKey)
                    )
                    if model.isConfigured
                        && !model.syncEnabled
                        && !model.status.isStateUnavailable {
                        Button(AppLocalization.text(primaryTransferActionLabelKey)) {
                            Task { await model.authorizeAndSync() }
                        }
                        .disabled(
                            !model.isConfigured || model.isWorking || model.isSyncActionRequested
                        )
                    }
                    if syncActivityVisible {
                        LabeledContent(AppLocalization.text(.statusSyncActivity)) {
                            HStack(spacing: 6) {
                                if model.status.isSynchronizing {
                                    ProgressView()
                                        .controlSize(.small)
                                } else if model.isSyncActionRequested {
                                    Image(systemName: "clock")
                                        .foregroundStyle(.secondary)
                                }
                                Text(AppLocalization.text(syncActivityLabelKey))
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(.updatesFrequently)
                        }
                    }
                    if showsPrimaryImportProgress(importProgressState) {
                        LabeledContent(AppLocalization.text(.statusImportProgress)) {
                            VStack(alignment: .trailing, spacing: 4) {
                                switch importProgressState {
                                case .determinate(let progress):
                                    ProgressView(value: progress)
                                        .frame(maxWidth: 160)
                                    Text(AppLocalization.text(.statusImportProgressCurrent))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                case .unavailable:
                                    Text(AppLocalization.text(.statusImportProgressUnavailable))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                case .notStarted:
                                    Text(AppLocalization.text(.statusImportProgressNotStarted))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                case .paused:
                                    Text(AppLocalization.text(.statusImportProgressPaused))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                case .baselineUnavailable:
                                    Text(
                                        AppLocalization.text(
                                            .statusImportProgressBaselineUnavailable
                                        )
                                    )
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                case .queued:
                                    Text(AppLocalization.text(.statusImportProgressQueued))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                case .waiting:
                                    Text(AppLocalization.text(.statusImportProgressWaiting))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.trailing)
                                case .determining:
                                    ProgressView()
                                        .controlSize(.small)
                                    Text(AppLocalization.text(.statusImportProgressDetermining))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    LabeledContent(
                        AppLocalization.text(.statusCurrentUploadBuffer),
                        value: currentUploadBufferValue(status: model.status)
                    )
                    LabeledContent(
                        AppLocalization.text(.statusServerConfirmedRecords),
                        value: serverConfirmedRecordValue(status: model.status)
                    )
                    if model.status.quarantinedBatchCount > 0 {
                        LabeledContent(
                            AppLocalization.text(.statusManuallyBlocked),
                            value: "\(model.status.quarantinedBatchCount)"
                        )
                    }
                    LabeledContent(AppLocalization.text(.statusLastConfirmedUpload)) {
                        if let date = model.status.lastSuccessfulUploadAt {
                            Text(date, format: .dateTime)
                        } else {
                            Text(AppLocalization.text(.statusNoUploadYet))
                        }
                    }
                    if hasQuantitySeriesCapacityWarning {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(
                                AppLocalization.text(.statusCapacityWarningTitle),
                                systemImage: "externaldrive.badge.exclamationmark"
                            )
                            .font(.subheadline.weight(.semibold))
                            Text(
                                AppLocalization.capacityRecoverySummary(
                                    pendingRecordCount: model.status.pendingRecordCount,
                                    pendingBatchCount: model.status.pendingBatchCount
                                )
                            )
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if !standardErrorCodes.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(
                                AppLocalization.text(.statusNotices),
                                systemImage: "exclamationmark.circle"
                            )
                            .font(.subheadline.weight(.semibold))
                            Text(AppLocalization.errorSummaryDescriptions(standardErrorCodes))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    if let notice = model.notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if !model.isConfigured {
                    Section {
                        TextField("https://example.invalid", text: $model.endpointText)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            .privacySensitive()
                        SecureField(AppLocalization.text(.configurationIngestToken), text: $model.tokenText)
                            .textInputAutocapitalization(.never)
                            .privacySensitive()
                        Button(AppLocalization.text(.configurationSaveProtected)) {
                            Task { await model.saveConfiguration() }
                        }
                        .disabled(
                            model.configurationActionsBlocked
                                || model.endpointText.isEmpty
                                || model.tokenText.isEmpty
                        )
                    } header: {
                        Text(AppLocalization.text(.configurationManualCanary))
                    } footer: {
                        Text(AppLocalization.text(.configurationManualCanaryFooter))
                    }
                }

                if healthKitControlsVisible {
                    Section {
                        if !model.isConfigured {
                            Button(AppLocalization.text(.healthKitCheckAuthorizationLocally)) {
                                Task { await model.requestLocalAuthorization() }
                            }
                            .disabled(model.isWorking)
                        }

                        if model.syncEnabled {
                            Button(AppLocalization.text(.healthKitSynchronizeNow)) {
                                Task { await model.synchronize() }
                            }
                            .disabled(model.isWorking || model.isSyncActionRequested)

                            Button(AppLocalization.text(.healthKitPause), role: .destructive) {
                                Task { await model.disableSynchronization() }
                            }
                            .disabled(!model.canPauseSynchronization)
                        }

                        if model.isWorking && !syncActivityVisible {
                            ProgressView()
                        }

                        if model.status.quarantinedBatchCount > 0 {
                            if model.status.quarantinedBatchCount
                                > model.status.compositeConflictBatchCount {
                                Button(AppLocalization.text(.healthKitRetryBlocked)) {
                                    Task { await model.requeueQuarantinedBatches() }
                                }
                                .disabled(model.isWorking || !model.syncEnabled)
                            }

                            if model.status.compositeConflictBatchCount > 0 {
                                Button(AppLocalization.text(.healthKitResolveComposite)) {
                                    confirmingCompositeConflict = true
                                }
                                .disabled(
                                    model.isWorking || !model.syncEnabled
                                        || model.compositeConflictPrompt == nil
                                )
                            }
                        }
                    } header: {
                        Text(AppLocalization.text(.healthKitSection))
                    } footer: {
                        Text(AppLocalization.text(.healthKitFooter))
                    }
                }

                Section(AppLocalization.text(.advancedDetails)) {
                    if model.isConfigured || model.hasDestinationBinding || model.hasLocalSyncState {
                        DisclosureGroup(AppLocalization.text(.configurationServerBinding)) {
                            VStack(alignment: .leading, spacing: 12) {
                                if model.isConfigured {
                                    SecureField(
                                        AppLocalization.text(.configurationNewIngestToken),
                                        text: $model.replacementTokenText
                                    )
                                        .textInputAutocapitalization(.never)
                                        .privacySensitive()
                                    Button(AppLocalization.text(.configurationReplaceToken)) {
                                        Task { await model.rotateToken() }
                                    }
                                    .disabled(
                                        model.configurationActionsBlocked
                                            || model.replacementTokenText.isEmpty
                                    )
                                }

                                Button(
                                    AppLocalization.text(.configurationReset),
                                    role: .destructive
                                ) {
                                    confirmingReset = true
                                }
                                .disabled(
                                    model.configurationActionsBlocked
                                        || model.status.pendingBatchCount > 0
                                )

                                Text(AppLocalization.text(.configurationServerBindingFooter))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 8)
                        }
                    }

                    DisclosureGroup(AppLocalization.text(.healthKitScopeTitle)) {
                        Text(AppLocalization.text(.healthKitScopeBody))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(.top, 8)
                    }

                    DisclosureGroup(AppLocalization.text(.statusCountDetails)) {
                        VStack(alignment: .leading, spacing: 12) {
                            LabeledContent(
                                AppLocalization.text(
                                    model.status.importCatchUpComplete
                                        ? .statusDiscoveredRecordsTotal
                                        : .statusDiscoveredRecordsSoFar
                                ),
                                value: model.status.importProgressBaselineAvailable
                                    ? "\(model.status.discoveredRecordCount)"
                                    : "—"
                            )
                            LabeledContent(
                                AppLocalization.text(.statusKnownOpenRecords),
                                value: model.status.importProgressBaselineAvailable
                                    ? "\(model.status.knownOpenRecordCount)"
                                    : "—"
                            )
                            if model.status.resolvedWithoutConfirmationRecordCount > 0,
                               model.status.importProgressBaselineAvailable {
                                LabeledContent(
                                    AppLocalization.text(
                                        .statusResolvedWithoutConfirmationRecords
                                    ),
                                    value: "\(model.status.resolvedWithoutConfirmationRecordCount)"
                                )
                            }
                            if model.status.acceptedBatchCountSinceLaunch > 0
                                || model.status.acceptedRecordCountSinceLaunch > 0 {
                                LabeledContent(
                                    AppLocalization.text(.statusAcceptedSinceLaunch),
                                    value: AppLocalization.recordBatchSummary(
                                        recordCount: model.status.acceptedRecordCountSinceLaunch,
                                        batchCount: model.status.acceptedBatchCountSinceLaunch
                                    )
                                )
                            }
                            Divider()
                            Text(AppLocalization.text(.statusImportReceiptBoundary))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 8)
                    }

                    if !model.status.errorCodes.isEmpty {
                        DisclosureGroup(AppLocalization.text(.statusTechnicalDetails)) {
                            Text(AppLocalization.errorDescriptions(model.status.errorCodes))
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .padding(.top, 8)
                        }
                    }
                }
            }
            .navigationTitle(AppLocalization.text(.navigationTitle))
            .confirmationDialog(
                AppLocalization.text(.resetDialogTitle),
                isPresented: $confirmingReset,
                titleVisibility: .visible
            ) {
                Button(AppLocalization.text(.resetDialogConfirm), role: .destructive) {
                    Task { await model.resetConfiguration() }
                }
                Button(AppLocalization.text(.actionCancel), role: .cancel) {}
            } message: {
                Text(
                    AppLocalization.resetMessage(
                        pendingBatchCount: model.status.pendingBatchCount
                    )
                )
            }
            .confirmationDialog(
                AppLocalization.text(.conflictDialogTitle),
                isPresented: $confirmingCompositeConflict,
                titleVisibility: .visible
            ) {
                if let prompt = model.compositeConflictPrompt {
                    Button(AppLocalization.text(.conflictDialogConfirm), role: .destructive) {
                        Task {
                            await model.confirmNextCompositeConflictUsingLocalData(
                                token: prompt.token
                            )
                        }
                    }
                }
                Button(AppLocalization.text(.actionCancel), role: .cancel) {}
            } message: {
                if let prompt = model.compositeConflictPrompt {
                    Text(AppLocalization.compositeConflictMessage(prompt))
                }
            }
        }
    }
}
