import Foundation

public struct CRMOrigin: Equatable, Sendable {
    public let url: URL

    public init(_ candidate: URL) throws {
        guard var components = URLComponents(url: candidate, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/"
        else { throw BridgeFailure.invalidConfiguration }

        components.scheme = "https"
        components.path = ""
        guard let normalized = components.url else { throw BridgeFailure.invalidConfiguration }
        self.url = normalized
    }

    public func endpoint(_ path: String) throws -> URL {
        guard path.first == "/", !path.contains("?"), !path.contains("#") else {
            throw BridgeFailure.invalidConfiguration
        }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.path = path
        guard let endpoint = components?.url else { throw BridgeFailure.invalidConfiguration }
        return endpoint
    }
}

public struct HTTPResponseBytes: Sendable {
    public let status: Int
    public let body: Data
    public let headers: [String: String]
}

final class RedirectRejectingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class BoundedHTTPSession: @unchecked Sendable {
    private let delegate: RedirectRejectingDelegate
    private let session: URLSession

    public convenience init() {
        self.init(protocolClasses: nil)
    }

    init(protocolClasses: [AnyClass]?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        delegate = RedirectRejectingDelegate()
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func load(_ request: URLRequest, maximumBytes: Int) async throws -> HTTPResponseBytes {
        guard maximumBytes > 0, let requestedURL = request.url else {
            throw BridgeFailure.invalidConfiguration
        }

        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse,
                  response.url == requestedURL
            else { throw BridgeFailure.unexpectedResponse }

            if response.expectedContentLength > Int64(maximumBytes) {
                throw BridgeFailure.responseTooLarge
            }

            var body = Data()
            body.reserveCapacity(min(maximumBytes, max(0, Int(response.expectedContentLength))))
            for try await byte in bytes {
                guard body.count < maximumBytes else { throw BridgeFailure.responseTooLarge }
                body.append(byte)
            }
            let allowedHeaders = Set(["content-type", "retry-after"])
            return HTTPResponseBytes(
                status: response.statusCode,
                body: body,
                headers: response.allHeaderFields.reduce(into: [:]) { result, pair in
                    guard let name = pair.key as? String else { return }
                    let normalized = name.lowercased()
                    guard allowedHeaders.contains(normalized) else { return }
                    result[normalized] = String(describing: pair.value)
                }
            )
        } catch let failure as BridgeFailure {
            throw failure
        } catch {
            throw BridgeFailure.retryable(retryAfterSeconds: nil)
        }
    }
}

public protocol BeeperAPI: Sendable {
    func accounts() async throws -> [BeeperAccount]
    func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage
    func chat(id: String) async throws -> BeeperChat
    func messages(chatID: String, cursor: String?, direction: String?) async throws
        -> BeeperMessagePage
}

/// Beeper Desktop's local REST API uses a bearer token over plain loopback
/// HTTP. The fixed address and redirect/proxy controls prevent remote routing,
/// but they cannot authenticate which same-user process owns the port.
public enum BeeperLoopbackTrustAssumption: Sendable {
    case acceptUnauthenticatedLoopbackSource
}

public actor BeeperClient: BeeperAPI {
    public static let fixedOrigin = URL(string: "http://127.0.0.1:23373")!
    private static let unreservedQueryCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private let token: String
    private let transport: BoundedHTTPSession
    private let decoder = JSONDecoder()

    public init(
        token: String,
        trust: BeeperLoopbackTrustAssumption,
        transport: BoundedHTTPSession = BoundedHTTPSession()
    ) throws {
        guard !token.isEmpty, token.utf8.count <= 4096 else {
            throw BridgeFailure.invalidConfiguration
        }
        guard trust == .acceptUnauthenticatedLoopbackSource else {
            throw BridgeFailure.invalidConfiguration
        }
        self.token = token
        self.transport = transport
    }

    public func accounts() async throws -> [BeeperAccount] {
        try await get(path: "/v1/accounts", query: [], maximumBytes: 2_000_000)
    }

    public func searchDirectChats(
        accountID: String,
        activeAfter: Date,
        cursor: String?
    ) async throws -> BeeperChatPage {
        guard BridgeValidation.boundedOpaqueSourceID(accountID) != nil else {
            throw BridgeFailure.invalidConfiguration
        }
        var query = [
            URLQueryItem(name: "type", value: "single"),
            URLQueryItem(name: "limit", value: "200"),
            URLQueryItem(name: "accountIDs", value: accountID),
            URLQueryItem(name: "lastActivityAfter", value: BridgeDates.iso8601(activeAfter)),
        ]
        if let cursor {
            guard BridgeValidation.cursor(cursor) != nil else {
                throw BridgeFailure.unexpectedResponse
            }
            query.append(URLQueryItem(name: "cursor", value: cursor))
            query.append(URLQueryItem(name: "direction", value: "before"))
        }
        return try await get(path: "/v1/chats/search", query: query, maximumBytes: 8_000_000)
    }

    public func chat(id: String) async throws -> BeeperChat {
        let encoded = try pathSegment(id)
        return try await get(
            path: "/v1/chats/\(encoded)",
            query: [URLQueryItem(name: "maxParticipantCount", value: "-1")],
            maximumBytes: 2_000_000,
            pathIsEncoded: true
        )
    }

    public func messages(
        chatID: String,
        cursor: String?,
        direction: String?
    ) async throws -> BeeperMessagePage {
        let encoded = try pathSegment(chatID)
        var query: [URLQueryItem] = []
        if let cursor {
            guard BridgeValidation.cursor(cursor) != nil,
                  direction == "before" || direction == "after"
            else { throw BridgeFailure.invalidConfiguration }
            query = [
                URLQueryItem(name: "cursor", value: cursor),
                URLQueryItem(name: "direction", value: direction),
            ]
        } else if direction != nil {
            throw BridgeFailure.invalidConfiguration
        }
        return try await get(
            path: "/v1/chats/\(encoded)/messages",
            query: query,
            maximumBytes: 8_000_000,
            pathIsEncoded: true
        )
    }

    private func get<T: Decodable>(
        path: String,
        query: [URLQueryItem],
        maximumBytes: Int,
        pathIsEncoded: Bool = false
    ) async throws -> T {
        var components = URLComponents(url: Self.fixedOrigin, resolvingAgainstBaseURL: false)!
        if pathIsEncoded {
            components.percentEncodedPath = path
        } else {
            components.path = path
        }
        if !query.isEmpty {
            components.percentEncodedQuery = try percentEncodedQuery(query)
        }
        guard let url = components.url else { throw BridgeFailure.invalidConfiguration }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let response = try await transport.load(request, maximumBytes: maximumBytes)
        guard response.status == 200 else { throw classify(response) }
        try requireJSON(response)
        do {
            return try decoder.decode(T.self, from: response.body)
        } catch {
            throw BridgeFailure.unexpectedResponse
        }
    }

    private func pathSegment(_ value: String) throws -> String {
        guard BridgeValidation.boundedOpaqueSourceID(value) != nil else {
            throw BridgeFailure.invalidConfiguration
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/%?#")
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw BridgeFailure.invalidConfiguration
        }
        return encoded
    }

    private func percentEncodedQuery(_ items: [URLQueryItem]) throws -> String {
        try items.map { item in
            guard !item.name.isEmpty,
                  let value = item.value,
                  let name = item.name.addingPercentEncoding(
                      withAllowedCharacters: Self.unreservedQueryCharacters
                  ),
                  let encodedValue = value.addingPercentEncoding(
                      withAllowedCharacters: Self.unreservedQueryCharacters
                  )
            else { throw BridgeFailure.invalidConfiguration }
            return "\(name)=\(encodedValue)"
        }.joined(separator: "&")
    }

    private func classify(_ response: HTTPResponseBytes) -> BridgeFailure {
        switch response.status {
        case 401, 403: .unauthorized
        case 408, 429, 500 ... 599:
            .retryable(retryAfterSeconds: RetryAfter.seconds(response.headers["retry-after"]))
        default: .permanentRequest
        }
    }

    private func requireJSON(_ response: HTTPResponseBytes) throws {
        guard response.headers["content-type"]?.lowercased().hasPrefix("application/json") == true
        else { throw BridgeFailure.unexpectedResponse }
    }
}

public protocol CRMAPI: Sendable {
    func preflight(accountID: String) async throws -> CRMPreflightResponse
    func writerLease(_ request: CRMWriterLeaseRequest) async throws -> CRMWriterLeaseResponse
    func submit(body: Data, fence: CRMWriterFence?) async throws -> CRMReceipt
}

public actor CRMClient: CRMAPI {
    private let origin: CRMOrigin
    private let token: String
    private let installationID: String
    private let transport: BoundedHTTPSession
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    public init(
        origin: CRMOrigin,
        token: String,
        installationID: String,
        transport: BoundedHTTPSession = BoundedHTTPSession()
    ) throws {
        guard !token.isEmpty, token.utf8.count <= 4096,
              BridgeValidation.opaqueID(installationID, maxBytes: 128) != nil
        else { throw BridgeFailure.invalidConfiguration }
        self.origin = origin
        self.token = token
        self.installationID = installationID
        self.transport = transport
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    public func preflight(accountID: String) async throws -> CRMPreflightResponse {
        let body: Data
        do {
            body = try encoder.encode(CRMPreflightRequest(accountID: accountID))
        } catch {
            throw BridgeFailure.invalidConfiguration
        }
        guard body.count <= 4_096 else { throw BridgeFailure.invalidConfiguration }
        let response = try await post(path: "/crm/chat-activity/preflight", body: body)
        guard response.status == 200 else { throw classify(response) }
        try requireJSON(response)
        do {
            let value = try decoder.decode(CRMPreflightResponse.self, from: response.body)
            try CRMContractValidator.validate(value)
            return value
        } catch {
            throw BridgeFailure.unexpectedResponse
        }
    }

    public func writerLease(
        _ requestValue: CRMWriterLeaseRequest
    ) async throws -> CRMWriterLeaseResponse {
        guard CRMContractValidator.validWriterGrantID(requestValue.grantID),
              requestValue.schemaVersion == 1,
              requestValue.source == "beeper",
              (requestValue.operation == .acquire && requestValue.epoch == nil) ||
              (requestValue.operation != .acquire && (requestValue.epoch ?? 0) > 0)
        else { throw BridgeFailure.invalidConfiguration }
        let body: Data
        do {
            body = try encoder.encode(requestValue)
        } catch {
            throw BridgeFailure.invalidConfiguration
        }
        guard body.count <= 4_096 else { throw BridgeFailure.invalidConfiguration }
        let response = try await post(path: "/crm/chat-activity/writer-lease", body: body)
        guard response.status == 200 else { throw classify(response) }
        try requireJSON(response)
        do {
            let value = try decoder.decode(CRMWriterLeaseResponse.self, from: response.body)
            try CRMContractValidator.validate(value)
            switch requestValue.operation {
            case .acquire, .renew:
                guard value.status == .active || value.status == .standby else {
                    throw BridgeFailure.unexpectedResponse
                }
            case .release:
                guard value.status == .released else { throw BridgeFailure.unexpectedResponse }
            }
            return value
        } catch let failure as BridgeFailure {
            throw failure
        } catch {
            throw BridgeFailure.unexpectedResponse
        }
    }

    public func submit(
        body: Data,
        fence: CRMWriterFence? = nil
    ) async throws -> CRMReceipt {
        guard !body.isEmpty, body.count <= 512_000 else { throw BridgeFailure.permanentRequest }
        var headers: [String: String] = [:]
        if let fence {
            guard CRMContractValidator.validWriterGrantID(fence.grantID), fence.epoch > 0 else {
                throw BridgeFailure.invalidWriterFence
            }
            headers = [
                "X-Beeper-Writer-Grant": fence.grantID,
                "X-Beeper-Writer-Epoch": String(fence.epoch),
            ]
        }
        let response = try await post(
            path: "/crm/chat-activity/batches",
            body: body,
            headers: headers
        )
        guard response.status == 200 || response.status == 201 else { throw classify(response) }
        try requireJSON(response)
        do {
            let receipt = try decoder.decode(CRMReceipt.self, from: response.body)
            guard (response.status == 201 && receipt.operation == "accepted") ||
                (response.status == 200 && receipt.operation == "duplicate")
            else { throw BridgeFailure.unexpectedResponse }
            return receipt
        } catch {
            throw BridgeFailure.unexpectedResponse
        }
    }

    private func post(
        path: String,
        body: Data,
        headers: [String: String] = [:]
    ) async throws -> HTTPResponseBytes {
        var request = URLRequest(url: try origin.endpoint(path))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(installationID, forHTTPHeaderField: "X-Beeper-Installation-ID")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return try await transport.load(request, maximumBytes: 64_000)
    }

    private func classify(_ response: HTTPResponseBytes) -> BridgeFailure {
        switch response.status {
        case 401, 403:
            return .unauthorized
        case 409:
            if let error = try? decoder.decode(CRMErrorResponse.self, from: response.body) {
                switch error.error {
                case "idempotency_conflict": return .idempotencyConflict
                case "writer_fence_required": return .writerFenceRequired
                case "writer_superseded": return .writerSuperseded
                default: break
                }
            }
            return .sequenceConflict
        case 400:
            if let error = try? decoder.decode(CRMErrorResponse.self, from: response.body),
               error.error == "invalid_writer_fence" {
                return .invalidWriterFence
            }
            return .permanentRequest
        case 413:
            return .permanentRequest
        case 507:
            return .serverCapacity
        case 408, 429, 500 ... 599:
            return .retryable(retryAfterSeconds: RetryAfter.seconds(
                response.headers["retry-after"]
            ))
        default:
            return .permanentRequest
        }
    }

    private func requireJSON(_ response: HTTPResponseBytes) throws {
        guard response.headers["content-type"]?.lowercased().hasPrefix("application/json") == true
        else { throw BridgeFailure.unexpectedResponse }
    }
}

public enum RetryAfter {
    public static let maximumSeconds = 3_600

    public static func seconds(_ value: String?, now: Date = Date()) -> Int? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let delta = Int(trimmed), delta >= 0 {
            return min(delta, maximumSeconds)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        guard let date = formatter.date(from: trimmed) else { return nil }
        return min(max(0, Int(date.timeIntervalSince(now).rounded(.up))), maximumSeconds)
    }
}

public enum CRMContractValidator {
    public static func validWriterGrantID(_ value: String) -> Bool {
        BridgeState.validWriterGrantID(value)
    }

    public static func validate(_ value: CRMWriterLeaseResponse) throws {
        guard value.schemaVersion == 1,
              value.source == "beeper",
              value.epoch > 0,
              BridgeDates.parse(value.leaseExpiresAt) != nil,
              BridgeDates.parse(value.serverTime) != nil,
              (value.status == .released && value.renewAfterSeconds == 0) ||
              (value.status != .released && (1 ... 3_600).contains(value.renewAfterSeconds))
        else { throw BridgeFailure.unexpectedResponse }
    }

    public static func validate(_ value: CRMPreflightResponse) throws {
        guard value.schemaVersion == 1,
              value.source == "beeper",
              TimeZone(identifier: value.timezone) != nil,
              value.expectedSequence > 0,
              value.limits.maxBatchBytes > 0,
              value.limits.maxBatchBytes <= 512_000,
              value.limits.maxIdentities > 0,
              value.limits.maxIdentities <= 200,
              value.limits.maxActivityDays > 0,
              value.limits.maxActivityDays <= 500,
              value.limits.maxDailyCount > 0,
              value.limits.maxDailyCount <= 100_000,
              value.limits.maxCoverageDays > 0,
              value.limits.maxCoverageDays <= 7_305
        else { throw BridgeFailure.unexpectedResponse }
    }
}
