import OSLog

enum MessageCursorDiagnosticFailure: String, Equatable, Sendable {
    case missing = "message_cursor_missing"
    case capacity = "message_cursor_capacity"
    case stalled = "message_cursor_stalled"

    init?(_ failure: BridgeFailure) {
        switch failure {
        case .sourceCrawl(.messageCursorMissing):
            self = .missing
        case .sourceCrawl(.messageCursorCapacity):
            self = .capacity
        case .sourceCrawl(.messageCursorStalled):
            self = .stalled
        default:
            return nil
        }
    }
}

enum MessageCursorDiagnosticPass: String, Equatable, Sendable {
    case initialHistory = "initial_history"
    case incrementalAfter = "incremental_after"
    case reconciliationBefore = "reconciliation_before"
}

enum MessageCursorDiagnosticSite: String, Equatable, Sendable {
    case checkpoint
    case continuation
}

enum MessageCursorDiagnosticValueState: String, Equatable, Sendable {
    case missing
    case empty
    case presentBounded = "present_bounded"
    case overCapacity = "over_capacity"

    static func classify(_ value: String?) -> Self {
        guard let value else { return .missing }
        guard !value.isEmpty else { return .empty }
        return value.utf8.count <= BridgeValidation.maximumCursorBytes
            ? .presentBounded
            : .overCapacity
    }
}

struct MessageCursorDiagnosticRecord: Equatable, Sendable {
    let failure: MessageCursorDiagnosticFailure
    let pass: MessageCursorDiagnosticPass
    let site: MessageCursorDiagnosticSite
    let pageIndex: Int
    let itemCount: Int
    let hasMore: Bool
    let requestCursor: MessageCursorDiagnosticValueState
    let oldestCursor: MessageCursorDiagnosticValueState
    let newestCursor: MessageCursorDiagnosticValueState
    let firstSortKey: MessageCursorDiagnosticValueState
    let lastSortKey: MessageCursorDiagnosticValueState

    static func make(
        failure: MessageCursorDiagnosticFailure,
        pass: MessageCursorDiagnosticPass,
        site: MessageCursorDiagnosticSite,
        pageIndex: Int,
        requestCursor: String?,
        page: BeeperMessagePage
    ) -> Self {
        Self(
            failure: failure,
            pass: pass,
            site: site,
            pageIndex: pageIndex,
            itemCount: page.items.count,
            hasMore: page.hasMore,
            requestCursor: .classify(requestCursor),
            oldestCursor: .classify(page.oldestCursor),
            newestCursor: .classify(page.newestCursor),
            firstSortKey: .classify(page.items.first?.sortKey),
            lastSortKey: .classify(page.items.last?.sortKey)
        )
    }

    var rendered: String {
        [
            "event=message_cursor_failure",
            "failure=\(failure.rawValue)",
            "pass=\(pass.rawValue)",
            "site=\(site.rawValue)",
            "page_index=\(pageIndex)",
            "item_count=\(itemCount)",
            "has_more=\(hasMore ? "true" : "false")",
            "request_cursor=\(requestCursor.rawValue)",
            "oldest_cursor=\(oldestCursor.rawValue)",
            "newest_cursor=\(newestCursor.rawValue)",
            "first_sort_key=\(firstSortKey.rawValue)",
            "last_sort_key=\(lastSortKey.rawValue)",
        ].joined(separator: " ")
    }
}

struct MessageCursorDiagnosticEmitter: Sendable {
    static let subsystem = "dev.umbrella.beeper-bridge"
    static let category = "sync-diagnostics"

    private let handler: @Sendable (MessageCursorDiagnosticRecord) -> Void

    init(handler: @escaping @Sendable (MessageCursorDiagnosticRecord) -> Void) {
        self.handler = handler
    }

    func emit(_ record: MessageCursorDiagnosticRecord) {
        handler(record)
    }

    static let osLog = Self { record in
        MessageCursorDiagnosticLogger.logger.error("\(record.rendered, privacy: .public)")
    }
}

private enum MessageCursorDiagnosticLogger {
    static let logger = Logger(
        subsystem: MessageCursorDiagnosticEmitter.subsystem,
        category: MessageCursorDiagnosticEmitter.category
    )
}
