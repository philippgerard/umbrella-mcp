import AppKit
import Network
import ServiceManagement
import SwiftUI
import UmbrellaBeeperBridge

private enum BridgeAppError: Error {
    case launchAtLogin
}

@MainActor
final class BridgeAppViewModel: ObservableObject, BridgeStatusPublishing, @unchecked Sendable {
    @Published private(set) var status = BridgeOwnerStatus.unconfigured
    @Published private(set) var canonicalCRMOrigin: String?
    @Published private(set) var operationErrorCode: String?
    @Published private(set) var launchAtLoginDesired = false
    @Published private(set) var launchAtLoginActual = SMAppService.Status.notRegistered
    @Published private(set) var launchAtLoginErrorCode: String?
    @Published private(set) var isBusy = false
    @Published private(set) var lockUnavailable = false

    @Published var credentialEntry = BridgeCredentialEntryState()
    @Published var destinationCandidate = ""

    private var host: BridgeApplicationHost?
    private var didStart = false
    private var didStartRuntimeObservers = false
    private var highestStatusRevision: UInt64 = 0
    private var wakeObserver: NSObjectProtocol?
    private let networkMonitor = NWPathMonitor()
    private let networkQueue = DispatchQueue(
        label: "dev.umbrella.beeper-bridge.network-monitor",
        qos: .utility
    )
    private var hasObservedNetworkState = false
    private var networkWasAvailable = false

    init() {
        do {
            host = try BridgeApplicationHost.production(publisher: self)
        } catch {
            recordStartupFailure(error)
        }
    }

    nonisolated func publish(_ status: BridgeOwnerStatus) async {
        await acceptPublishedStatus(status)
    }

    var controlsDisabled: Bool {
        isBusy || lockUnavailable || status.phase == .syncing
    }

    var canRunNow: Bool {
        !controlsDisabled && status.enabled
    }

    var canDisable: Bool {
        !controlsDisabled && status.enabled
    }

    var canChangeActivation: Bool {
        BridgeAppPresentation.canChangeActivation(
            enabled: status.enabled,
            configured: status.configured,
            controlsDisabled: controlsDisabled,
            acceptsLoopbackRisk: credentialEntry.acceptsLoopbackRisk
        )
    }

    var canActivate: Bool {
        !controlsDisabled && status.configured && !status.enabled &&
            credentialEntry.acceptsLoopbackRisk
    }

    var canSaveCredentials: Bool {
        !controlsDisabled && credentialEntry.hasCompleteCredentialDraft
    }

    var canConfigureDestination: Bool {
        !controlsDisabled && !destinationCandidate.isEmpty
    }

    var canChangeLaunchAtLogin: Bool {
        !controlsDisabled && canonicalCRMOrigin != nil
    }

    var launchAtLoginNeedsReconciliation: Bool {
        switch (launchAtLoginDesired, launchAtLoginActual) {
        case (true, .enabled), (true, .requiresApproval), (false, .notRegistered):
            false
        default:
            true
        }
    }

    func startOnce() {
        guard !didStart else { return }
        didStart = true
        startRuntimeObservers()

        guard let host else { return }
        Task {
            await host.start()
            accept(await host.status())
            await refreshConfiguration(using: host)
        }
    }

    func saveCredentials() async -> Bool {
        guard canSaveCredentials, let host else { return false }
        let capturedBeeperToken = credentialEntry.beeperToken
        let capturedCRMToken = credentialEntry.crmToken

        let succeeded = await perform(using: host) {
            try await host.saveCredentials(
                beeperToken: capturedBeeperToken,
                crmToken: capturedCRMToken
            )
        }
        credentialEntry.completeSave(succeeded: succeeded)
        return succeeded
    }

    func configureDestination() async {
        guard canConfigureDestination, canonicalCRMOrigin == nil, let host else { return }
        let candidate = destinationCandidate
        destinationCandidate = ""

        _ = await perform(using: host) {
            try await host.configureInitialDestination(candidate)
        }
    }

    func resetAndChangeDestination() async {
        guard canConfigureDestination, canonicalCRMOrigin != nil, let host else { return }
        let candidate = destinationCandidate
        destinationCandidate = ""
        credentialEntry.acceptsLoopbackRisk = false

        _ = await perform(using: host) {
            try await host.resetAndChangeDestination(
                candidate,
                confirmation: .resetAllLocalStateAndChangeDestination
            )
        }
    }

    func activate() async {
        guard canActivate, let host else { return }
        credentialEntry.acceptsLoopbackRisk = false
        let consent = BridgeActivationConsent(
            loopbackSource: .acceptUnauthenticatedLoopbackSource,
            writerCoordination: .acceptActiveStandbyCoordination
        )

        _ = await perform(using: host) {
            try await host.activate(consent: consent)
        }
    }

    func runNow() async {
        guard canRunNow, let host else { return }
        isBusy = true
        operationErrorCode = nil
        await host.trigger(.manual)
        accept(await host.status())
        isBusy = false
    }

    func disable() async {
        guard canDisable, let host else { return }
        credentialEntry.acceptsLoopbackRisk = false
        _ = await perform(using: host) {
            try await host.disable()
        }
    }

    func setBridgeEnabled(_ enabled: Bool) async {
        guard enabled != status.enabled else { return }
        if enabled {
            await activate()
        } else {
            await disable()
        }
    }

    func clearCredentials() async {
        guard !controlsDisabled, let host else { return }
        credentialEntry.discardCredentialDrafts()
        credentialEntry.acceptsLoopbackRisk = false
        _ = await perform(using: host) {
            try await host.clearCredentials()
        }
    }

    func requestLaunchAtLogin(_ desired: Bool) async {
        guard canChangeLaunchAtLogin, let host else { return }
        let previousDesired = launchAtLoginDesired
        isBusy = true
        operationErrorCode = nil
        launchAtLoginErrorCode = nil

        do {
            try await applySystemLaunchPreference(desired)
            do {
                try validateSystemLaunchPreference(desired)
                try await host.recordLaunchAtLoginDesired(desired)
            } catch {
                try? await applySystemLaunchPreference(previousDesired)
                throw error
            }
            launchAtLoginDesired = desired
        } catch {
            record(error)
            launchAtLoginErrorCode = sanitizedCode(error, fallback: "launch_at_login_error")
        }

        launchAtLoginActual = SMAppService.mainApp.status
        isBusy = false
        accept(await host.status())
    }

    func reconcileLaunchAtLogin() async {
        await requestLaunchAtLogin(launchAtLoginDesired)
    }

    func settingsDismissed() {
        credentialEntry.discardSettingsEntry()
    }

    func shutdown() async {
        stopRuntimeObservers()
        guard let host else { return }
        await host.shutdown()
    }

    private func perform(
        using host: BridgeApplicationHost,
        operation: () async throws -> Void
    ) async -> Bool {
        guard !controlsDisabled else { return false }
        isBusy = true
        operationErrorCode = nil
        let succeeded: Bool
        do {
            try await operation()
            succeeded = true
        } catch {
            record(error)
            succeeded = false
        }
        accept(await host.status())
        await refreshConfiguration(using: host)
        isBusy = false
        return succeeded
    }

    private func refreshConfiguration(using host: BridgeApplicationHost) async {
        do {
            canonicalCRMOrigin = try await host.configuredOrigin()
            launchAtLoginDesired = try await host.launchAtLoginDesired()
        } catch {
            if operationErrorCode == nil { record(error) }
        }
        launchAtLoginActual = SMAppService.mainApp.status
    }

    private func applySystemLaunchPreference(_ desired: Bool) async throws {
        let service = SMAppService.mainApp
        if desired {
            switch service.status {
            case .enabled, .requiresApproval:
                break
            case .notRegistered, .notFound:
                try service.register()
            @unknown default:
                try service.register()
            }
        } else if service.status != .notRegistered {
            try await service.unregister()
        }
    }

    private func validateSystemLaunchPreference(_ desired: Bool) throws {
        let actual = SMAppService.mainApp.status
        if desired {
            guard actual == .enabled || actual == .requiresApproval else {
                throw BridgeAppError.launchAtLogin
            }
        } else {
            guard actual == .notRegistered else {
                throw BridgeAppError.launchAtLogin
            }
        }
    }

    private func startRuntimeObservers() {
        guard !didStartRuntimeObservers else { return }
        didStartRuntimeObservers = true

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.sendRuntimeTrigger(.wake)
            }
        }

        networkMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.networkStateChanged(isAvailable: available)
            }
        }
        networkMonitor.start(queue: networkQueue)
    }

    private func stopRuntimeObservers() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if didStartRuntimeObservers {
            networkMonitor.cancel()
            didStartRuntimeObservers = false
        }
    }

    private func networkStateChanged(isAvailable: Bool) {
        defer {
            hasObservedNetworkState = true
            networkWasAvailable = isAvailable
        }
        guard hasObservedNetworkState, isAvailable, !networkWasAvailable else { return }
        sendRuntimeTrigger(.networkAvailable)
    }

    private func sendRuntimeTrigger(_ trigger: BridgeRuntimeTrigger) {
        guard let host else { return }
        Task {
            await host.trigger(trigger)
        }
    }

    private func acceptPublishedStatus(_ newStatus: BridgeOwnerStatus) {
        accept(newStatus)
    }

    private func accept(_ newStatus: BridgeOwnerStatus) {
        guard newStatus.revision > highestStatusRevision else { return }
        highestStatusRevision = newStatus.revision
        status = newStatus
        if newStatus.lastErrorCode == BridgeFailure.lockUnavailable.code {
            lockUnavailable = true
        }
    }

    private func recordStartupFailure(_ error: Error) {
        let code = sanitizedCode(error)
        lockUnavailable = code == BridgeFailure.lockUnavailable.code
        highestStatusRevision = 1
        status = BridgeOwnerStatus(
            revision: highestStatusRevision,
            phase: .attention,
            enabled: false,
            configured: false,
            lastErrorCode: code
        )
    }

    private func record(_ error: Error) {
        let code = sanitizedCode(error)
        operationErrorCode = code
        if code == BridgeFailure.lockUnavailable.code {
            lockUnavailable = true
        }
    }

    private func sanitizedCode(_ error: Error, fallback: String = "internal_failure") -> String {
        if let failure = error as? BridgeFailure { return failure.code }
        if let failure = error as? BridgeHostError { return failure.code }
        if error is BridgeAppError { return "launch_at_login_error" }
        return fallback
    }
}

@MainActor
final class BridgeAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: BridgeAppViewModel?
    private var terminationInProgress = false
    private var shutdownComplete = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = notification
        model?.startOnce()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if shutdownComplete { return .terminateNow }
        if terminationInProgress { return .terminateLater }
        guard let model else { return .terminateNow }
        terminationInProgress = true
        Task {
            await model.shutdown()
            shutdownComplete = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct UmbrellaBeeperBridgeMenuApp: App {
    @NSApplicationDelegateAdaptor(BridgeAppDelegate.self) private var appDelegate
    @StateObject private var model: BridgeAppViewModel

    init() {
        let model = BridgeAppViewModel()
        _model = StateObject(wrappedValue: model)
        appDelegate.model = model
    }

    var body: some Scene {
        MenuBarExtra(
            "Umbrella Beeper Bridge",
            systemImage: BridgeAppPresentation.menuBarSystemImageName
        ) {
            BridgeMenuView(model: model)
        }
        .menuBarExtraStyle(.menu)

        Settings {
            BridgeSettingsView(model: model)
        }
    }
}

private struct BridgeMenuView: View {
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var model: BridgeAppViewModel

    var body: some View {
        Text(BridgeAppPresentation.menuStatusLabel(for: model.status.phase))
        if model.status.pendingBatches > 0 {
            Text("Pending Uploads: \(model.status.pendingBatches.formatted())")
        }
        Divider()
        Button("Sync Now") {
            Task { await model.runNow() }
        }
        .disabled(!model.canRunNow)
        if model.status.enabled {
            Button("Disable Bridge") {
                Task { await model.disable() }
            }
            .disabled(!model.canDisable)
        } else {
            Button(model.status.configured ? "Enable Bridge…" : "Complete Setup…") {
                openSettings()
            }
        }
        Divider()
        Button("Settings…") { openSettings() }
            .keyboardShortcut(",")
        Button("Quit Umbrella Beeper Bridge") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

private struct BridgeSettingsView: View {
    @ObservedObject var model: BridgeAppViewModel
    @State private var confirmDestinationReset = false
    @State private var confirmCredentialClear = false
    @State private var editingCredentials = false
    @State private var editingDestination = false

    var body: some View {
        ScrollView {
            Form {
                statusSection
                credentialsSection
                destinationSection
                activationSection
                runtimeSection
                launchAtLoginSection
            }
            .formStyle(.grouped)
        }
        .frame(width: 650)
        .frame(minHeight: 680)
        .alert("Reset local bridge state and change destination?", isPresented: $confirmDestinationReset) {
            Button("Cancel", role: .cancel) {}
            Button("Reset and Change", role: .destructive) {
                Task {
                    await model.resetAndChangeDestination()
                    editingDestination = false
                }
            }
        } message: {
            Text("The bridge will disable, discard its local encrypted state, and bind to the new CRM origin. Pending batches prevent reset.")
        }
        .alert("Clear both credentials?", isPresented: $confirmCredentialClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Credentials", role: .destructive) {
                Task {
                    await model.clearCredentials()
                    editingCredentials = false
                }
            }
        } message: {
            Text("The bridge will disable and remove both tokens from Keychain. Local bridge state is retained.")
        }
        .onDisappear {
            model.settingsDismissed()
            model.destinationCandidate = ""
            editingCredentials = false
            editingDestination = false
        }
    }

    private var statusSection: some View {
        Section("Status") {
            LabeledContent(
                "State",
                value: BridgeAppPresentation.phaseLabel(for: model.status.phase)
            )
            LabeledContent("Accounts") {
                Text(model.status.accounts, format: .number)
            }
            if model.status.deferredChats > 0 {
                LabeledContent("Deferred histories") {
                    Text(model.status.deferredChats, format: .number)
                }
            }
            LabeledContent("Pending uploads") {
                Text(model.status.pendingBatches, format: .number)
            }
            LabeledContent("Indexed messages") {
                Text(model.status.indexedMessages, format: .number)
            }
            LabeledContent("Activity days") {
                Text(model.status.activityDays, format: .number)
            }
            LabeledContent("Last completed sync") {
                if let date = model.status.lastSuccessfulSyncAt {
                    Text(date, format: .dateTime.year().month().day().hour().minute().second())
                } else {
                    Text("Never")
                }
            }
            LabeledContent("Last operation error") {
                Text(BridgeAppPresentation.errorLabel(for: model.operationErrorCode))
                    .textSelection(.enabled)
                    .help(model.operationErrorCode.map { "Diagnostic code: \($0)" } ?? "No error")
            }
            LabeledContent("Sync diagnostic") {
                Text(BridgeAppPresentation.errorLabel(for: model.status.lastErrorCode))
                    .textSelection(.enabled)
                    .help(model.status.lastErrorCode.map { "Diagnostic code: \($0)" } ?? "No error")
            }
            if model.lockUnavailable {
                Text("Another bridge process owns the local state. This window is read-only.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var credentialsSection: some View {
        let errors = BridgeAppErrorPresentation(
            operationErrorCode: model.operationErrorCode,
            hostErrorCode: model.status.lastErrorCode
        )

        return Section("Credentials") {
            if model.status.configured {
                LabeledContent("Beeper bearer token") {
                    Text(BridgeAppPresentation.credentialPresenceLabel(configured: true))
                        .accessibilityLabel("Stored in Keychain")
                }
                LabeledContent("CRM ingest token") {
                    Text(BridgeAppPresentation.credentialPresenceLabel(configured: true))
                        .accessibilityLabel("Stored in Keychain")
                }
            }

            if !model.status.configured || editingCredentials {
                SecureField("Beeper bearer token", text: $model.credentialEntry.beeperToken)
                    .textContentType(.password)
                    .privacySensitive()
                SecureField("CRM ingest token", text: $model.credentialEntry.crmToken)
                    .textContentType(.password)
                    .privacySensitive()
                Text("Enter both credentials together. A failed save keeps the drafts while Settings stays open; a successful save clears them and keeps the saved values hidden.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let help = errors.credentialHelp {
                    Text(help)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Button(model.status.configured ? "Save Replacement" : "Save Credentials") {
                        Task {
                            if await model.saveCredentials() {
                                editingCredentials = false
                            }
                        }
                    }
                    .disabled(!model.canSaveCredentials)
                    if model.status.configured {
                        Button("Cancel", role: .cancel) {
                            model.credentialEntry.discardCredentialDrafts()
                            editingCredentials = false
                        }
                    }
                    Button("Clear Credentials…", role: .destructive) {
                        confirmCredentialClear = true
                    }
                }
            } else {
                Text("Saved values remain write-only and are never loaded into this window.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Replace Credentials…") {
                        editingCredentials = true
                    }
                    Button("Clear Credentials…", role: .destructive) {
                        confirmCredentialClear = true
                    }
                }
            }
        }
        .disabled(model.controlsDisabled)
    }

    private var destinationSection: some View {
        Section("CRM Destination") {
            LabeledContent("Destination") {
                Text(verbatim: model.canonicalCRMOrigin ?? "Not configured")
                    .textSelection(.enabled)
            }
            if model.canonicalCRMOrigin == nil {
                TextField("Destination", text: $model.destinationCandidate)
                Button("Set Initial Destination") {
                    Task { await model.configureDestination() }
                }
                .disabled(!model.canConfigureDestination)
            } else if editingDestination {
                TextField("New destination", text: $model.destinationCandidate)
                HStack {
                    Button("Reset State and Change Destination…", role: .destructive) {
                        confirmDestinationReset = true
                    }
                    .disabled(!model.canConfigureDestination)
                    Button("Cancel", role: .cancel) {
                        model.destinationCandidate = ""
                        editingDestination = false
                    }
                }
            } else {
                Button("Change Destination…") {
                    editingDestination = true
                }
            }
        }
        .disabled(model.controlsDisabled)
    }

    private var activationSection: some View {
        Section("Activation") {
            Toggle(
                "Bridge Enabled",
                isOn: Binding(
                    get: { model.status.enabled },
                    set: { enabled in
                        Task { await model.setBridgeEnabled(enabled) }
                    }
                )
            )
            .disabled(!model.canChangeActivation)
            .toggleStyle(.switch)

            if model.status.enabled {
                Text(model.status.phase == .standby
                    ? "This Mac is on standby while another compatible installation holds the writer lease. It will take over automatically after that lease expires."
                    : "The bridge is enabled. The server coordinates one active writer and keeps other installations on standby.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if model.status.configured {
                Text("Confirm the loopback security acknowledgement before enabling the bridge. Umbrella will coordinate this Mac with other bridge installations.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle(isOn: $model.credentialEntry.acceptsLoopbackRisk) {
                    Text("I understand another process running as this macOS user can capture the Beeper bearer token or fabricate metadata on the unauthenticated loopback API.")
                }
                .toggleStyle(.checkbox)
            } else {
                Text("Set the destination and save both credentials before enabling the bridge.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(model.controlsDisabled)
    }

    private var runtimeSection: some View {
        Section("Runtime") {
            Button("Sync Now") {
                Task { await model.runNow() }
            }
            .disabled(!model.canRunNow)
            Text("Wake and restored-network events request a run; the host coalesces overlapping requests.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.status.phase == .attention {
                Text("Run Now is the explicit owner recovery attempt after an attention-state failure.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .disabled(model.controlsDisabled)
    }

    private var launchAtLoginSection: some View {
        Section("Launch at Login") {
            Toggle(
                "Launch at Login",
                isOn: Binding(
                    get: { model.launchAtLoginDesired },
                    set: { desired in
                        Task { await model.requestLaunchAtLogin(desired) }
                    }
                )
            )
            .disabled(!model.canChangeLaunchAtLogin)
            LabeledContent("Desired", value: model.launchAtLoginDesired ? "On" : "Off")
            LabeledContent("Actual", value: launchStatusLabel(model.launchAtLoginActual))
            LabeledContent("Error code", value: model.launchAtLoginErrorCode ?? "None")
            if model.launchAtLoginNeedsReconciliation {
                Button("Apply Desired State") {
                    Task { await model.reconcileLaunchAtLogin() }
                }
                .disabled(!model.canChangeLaunchAtLogin)
            }
            if model.launchAtLoginActual == .requiresApproval {
                Text("macOS requires approval in Login Items before automatic launch becomes active.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func launchStatusLabel(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "Not registered"
        case .enabled: "Enabled"
        case .requiresApproval: "Requires approval"
        case .notFound: "Not found"
        @unknown default: "Unknown"
        }
    }
}
