public enum BridgeAppPresentation {
    public static let menuBarSystemImageName = "arrow.triangle.2.circlepath"

    private static let storedCredentialMask = "••••••••"
    private static let errorAcronyms: [String: String] = [
        "api": "API",
        "crm": "CRM",
        "http": "HTTP",
        "id": "ID",
        "url": "URL",
    ]

    public static func phaseLabel(for phase: BridgeOwnerPhase) -> String {
        switch phase {
        case .unconfigured: "Setup Required"
        case .disabled: "Off"
        case .enabledIdle: "Active"
        case .syncing: "Syncing…"
        case .standby: "Standby"
        case .waitingRetry: "Waiting to Retry"
        case .attention: "Needs Attention"
        }
    }

    public static func errorLabel(for code: String?) -> String {
        guard let code else { return "No Errors" }
        let words = code.split(separator: "_", omittingEmptySubsequences: true)
        guard !words.isEmpty else { return "Unknown Error" }

        return words.map { component in
            let word = component.lowercased()
            if let acronym = errorAcronyms[word] { return acronym }
            return word.prefix(1).uppercased() + word.dropFirst()
        }.joined(separator: " ")
    }

    public static func credentialPresenceLabel(configured: Bool) -> String {
        configured ? "\(storedCredentialMask)  Stored" : "Not Stored"
    }

    public static func menuStatusLabel(for phase: BridgeOwnerPhase) -> String {
        "Status: \(phaseLabel(for: phase))"
    }

    public static func canChangeActivation(
        enabled: Bool,
        configured: Bool,
        controlsDisabled: Bool,
        acceptsLoopbackRisk: Bool
    ) -> Bool {
        guard !controlsDisabled else { return false }
        if enabled { return true }
        return configured && acceptsLoopbackRisk
    }
}
