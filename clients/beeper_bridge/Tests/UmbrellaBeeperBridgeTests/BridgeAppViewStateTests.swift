import XCTest
@testable import UmbrellaBeeperBridge

final class BridgeAppViewStateTests: XCTestCase {
    func testEveryPhaseHasAHumanReadableLabel() {
        let expected: [(BridgeOwnerPhase, String)] = [
            (.unconfigured, "Setup Required"),
            (.disabled, "Off"),
            (.enabledIdle, "Active"),
            (.syncing, "Syncing…"),
            (.standby, "Standby"),
            (.waitingRetry, "Waiting to Retry"),
            (.attention, "Needs Attention"),
        ]

        for (phase, label) in expected {
            XCTAssertEqual(BridgeAppPresentation.phaseLabel(for: phase), label)
            XCTAssertFalse(label.contains("_"))
        }
    }

    func testErrorLabelsAreReadableAndNilMeansNoErrors() {
        XCTAssertEqual(BridgeAppPresentation.errorLabel(for: nil), "No Errors")
        XCTAssertEqual(
            BridgeAppPresentation.errorLabel(for: "missing_crm_credential"),
            "Missing CRM Credential"
        )
        XCTAssertEqual(
            BridgeAppPresentation.errorLabel(for: "message_cursor_missing"),
            "Message Cursor Missing"
        )
        XCTAssertEqual(
            BridgeAppPresentation.errorLabel(for: "message_history_deferred"),
            "Message History Deferred"
        )
        XCTAssertEqual(BridgeAppPresentation.errorLabel(for: "___"), "Unknown Error")

        for code in ["state_crypto_error", "credential_recovery_required", "keychain_error"] {
            XCTAssertFalse(BridgeAppPresentation.errorLabel(for: code).contains("_"))
        }
    }

    func testStoredCredentialPresenceUsesOneFixedMaskIndependentOfTokenContentAndLength() {
        let expected = "••••••••  Stored"
        let sampleTokens = [
            "short",
            "bdapi_example-token-with-a-distinct-suffix",
            String(repeating: "a1", count: 2_048),
        ]
        let labels = sampleTokens.map { _ in
            BridgeAppPresentation.credentialPresenceLabel(configured: true)
        }

        XCTAssertEqual(labels, Array(repeating: expected, count: sampleTokens.count))
        XCTAssertEqual(BridgeAppPresentation.credentialPresenceLabel(configured: false), "Not Stored")
        for token in sampleTokens {
            XCTAssertFalse(expected.contains(token))
            XCTAssertFalse(expected.contains(String(token.prefix(5))))
            XCTAssertFalse(expected.contains(String(token.suffix(5))))
        }
    }

    func testMenuStatusUsesTheHumanPhaseLabel() {
        XCTAssertEqual(
            BridgeAppPresentation.menuStatusLabel(for: .enabledIdle),
            "Status: Active"
        )
    }

    func testActivationControlMirrorsEnabledStateAndRequiresFreshConsentToEnable() {
        XCTAssertTrue(
            BridgeAppPresentation.canChangeActivation(
                enabled: true,
                configured: true,
                controlsDisabled: false,
                acceptsLoopbackRisk: false
            )
        )
        XCTAssertTrue(
            BridgeAppPresentation.canChangeActivation(
                enabled: false,
                configured: true,
                controlsDisabled: false,
                acceptsLoopbackRisk: true
            )
        )
        XCTAssertFalse(
            BridgeAppPresentation.canChangeActivation(
                enabled: false,
                configured: false,
                controlsDisabled: false,
                acceptsLoopbackRisk: true
            )
        )
        XCTAssertFalse(
            BridgeAppPresentation.canChangeActivation(
                enabled: true,
                configured: true,
                controlsDisabled: true,
                acceptsLoopbackRisk: false
            )
        )
    }

    func testFailedSaveRetainsCredentialDraftsAndAcknowledgements() {
        var state = completeEntryState()
        let beeperDraftLength = state.beeperToken.count
        let crmDraftLength = state.crmToken.count

        state.completeSave(succeeded: false)

        XCTAssertFalse(state.beeperToken.isEmpty)
        XCTAssertFalse(state.crmToken.isEmpty)
        XCTAssertEqual(state.beeperToken.count, beeperDraftLength)
        XCTAssertEqual(state.crmToken.count, crmDraftLength)
        XCTAssertTrue(state.acceptsLoopbackRisk)
    }

    func testSuccessfulSaveClearsCredentialDraftsAndAcknowledgements() {
        var state = completeEntryState()

        state.completeSave(succeeded: true)

        XCTAssertTrue(state.beeperToken.isEmpty)
        XCTAssertTrue(state.crmToken.isEmpty)
        XCTAssertFalse(state.acceptsLoopbackRisk)
    }

    func testSettingsDismissalClearsCredentialDraftsAndAcknowledgements() {
        var state = completeEntryState()

        state.discardSettingsEntry()

        XCTAssertTrue(state.beeperToken.isEmpty)
        XCTAssertTrue(state.crmToken.isEmpty)
        XCTAssertFalse(state.acceptsLoopbackRisk)
    }

    func testOperationErrorTakesPresentationPrecedenceWithoutHidingHostError() {
        let errors = BridgeAppErrorPresentation(
            operationErrorCode: "operation_failure",
            hostErrorCode: "host_failure"
        )

        XCTAssertEqual(errors.primaryErrorCode, "operation_failure")
        XCTAssertNotNil(errors.operationErrorCode)
        XCTAssertNotNil(errors.hostErrorCode)
    }

    func testHostErrorIsPrimaryWhenThereIsNoOperationError() {
        let errors = BridgeAppErrorPresentation(
            operationErrorCode: nil,
            hostErrorCode: "host_failure"
        )

        XCTAssertEqual(errors.primaryErrorCode, "host_failure")
    }

    func testInvalidCRMCredentialExplainsInvisibleLineBreaksWithoutEchoingInput() {
        let errors = BridgeAppErrorPresentation(
            operationErrorCode: BridgeHostError.invalidCRMCredential.code,
            hostErrorCode: BridgeHostError.missingBeeperCredential.code
        )

        XCTAssertEqual(
            errors.credentialHelp,
            "The CRM token has an invalid length or character. Copy it without spaces or a trailing line break."
        )
    }

    func testInterruptedCredentialUpdateExplainsOwnerRecoveryWithoutEchoingInput() {
        let errors = BridgeAppErrorPresentation(
            operationErrorCode: nil,
            hostErrorCode: BridgeHostError.credentialRecoveryRequired.code
        )

        XCTAssertEqual(
            errors.credentialHelp,
            "A credential update was interrupted. Save both credentials again or clear them."
        )
    }

    private func completeEntryState() -> BridgeCredentialEntryState {
        BridgeCredentialEntryState(
            beeperToken: String(repeating: "b", count: 3),
            crmToken: String(repeating: "c", count: 3),
            acceptsLoopbackRisk: true
        )
    }
}
