public struct BridgeCredentialEntryState: Equatable, Sendable {
    public var beeperToken: String
    public var crmToken: String
    public var acceptsLoopbackRisk: Bool

    public init(
        beeperToken: String = "",
        crmToken: String = "",
        acceptsLoopbackRisk: Bool = false
    ) {
        self.beeperToken = beeperToken
        self.crmToken = crmToken
        self.acceptsLoopbackRisk = acceptsLoopbackRisk
    }

    public var hasCompleteCredentialDraft: Bool {
        !beeperToken.isEmpty && !crmToken.isEmpty
    }

    public mutating func completeSave(succeeded: Bool) {
        guard succeeded else { return }
        discardSettingsEntry()
    }

    public mutating func discardCredentialDrafts() {
        beeperToken = ""
        crmToken = ""
    }

    public mutating func discardSettingsEntry() {
        discardCredentialDrafts()
        acceptsLoopbackRisk = false
    }
}

public struct BridgeAppErrorPresentation: Equatable, Sendable {
    public let operationErrorCode: String?
    public let hostErrorCode: String?

    public init(operationErrorCode: String?, hostErrorCode: String?) {
        self.operationErrorCode = operationErrorCode
        self.hostErrorCode = hostErrorCode
    }

    public var primaryErrorCode: String? {
        operationErrorCode ?? hostErrorCode
    }

    public var credentialHelp: String? {
        switch primaryErrorCode {
        case BridgeHostError.invalidBeeperCredential.code:
            "The Beeper token must contain visible characters only, with no spaces or line breaks."
        case BridgeHostError.invalidCRMCredential.code:
            "The CRM token has an invalid length or character. Copy it without spaces or a trailing line break."
        case BridgeHostError.credentialSaveVerificationFailed.code:
            "The saved credential pair could not be verified. The previous pair was restored."
        case BridgeHostError.credentialRollbackFailed.code,
             BridgeHostError.credentialRecoveryRequired.code:
            "A credential update was interrupted. Save both credentials again or clear them."
        default:
            nil
        }
    }
}
