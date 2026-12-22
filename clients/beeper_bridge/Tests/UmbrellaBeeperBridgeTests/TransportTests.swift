import Foundation
import XCTest
@testable import UmbrellaBeeperBridge

private let opaqueCursorFixture = "cursor+/=?&\nGrüße-🧭\u{0001}"

@MainActor
final class TransportTests: XCTestCase {
    func testStreamedResponseCapRejectsBodyWithoutContentLength() async throws {
        let transport = BoundedHTTPSession(protocolClasses: [OversizeURLProtocol.self])
        let request = URLRequest(url: URL(string: "https://source.example.test/data")!)
        do {
            _ = try await transport.load(request, maximumBytes: 5)
            XCTFail("oversized streamed response was accepted")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, .responseTooLarge)
        }
    }

    func testRedirectIsNotFollowed() async throws {
        let delegate = RedirectRejectingDelegate()
        let session = URLSession(configuration: .ephemeral)
        let original = URLRequest(url: URL(string: "https://source.example.test/start")!)
        let redirected = URLRequest(url: URL(string: "https://target.example.test/final")!)
        let task = session.dataTask(with: original)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: original.url!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": redirected.url!.absoluteString]
        ))
        let completion = expectation(description: "redirect decision")

        delegate.urlSession(
            session,
            task: task,
            willPerformHTTPRedirection: response,
            newRequest: redirected
        ) { request in
            XCTAssertNil(request)
            completion.fulfill()
        }

        await fulfillment(of: [completion], timeout: 1)
        task.cancel()
        session.invalidateAndCancel()
    }

    func testOpaqueCursorURLRoundTripsUnicodeControlAndReservedCharacters() async throws {
        let transport = BoundedHTTPSession(protocolClasses: [MessageQueryURLProtocol.self])
        let client = try BeeperClient(
            token: "local-token",
            trust: .acceptUnauthenticatedLoopbackSource,
            transport: transport
        )
        let page = try await client.messages(
            chatID: "chat/with?reserved",
            cursor: opaqueCursorFixture,
            direction: "after"
        )
        XCTAssertTrue(page.items.isEmpty)
        XCTAssertEqual(page.newestCursor, opaqueCursorFixture)
    }

    func testCursorValidationAcceptsFourKiBAndRejectsOneByteMore() {
        let maximum = String(repeating: "a", count: 4_096)
        let oversized = maximum + "b"

        XCTAssertEqual(BridgeValidation.maximumCursorBytes, 4_096)
        XCTAssertEqual(maximum.utf8.count, BridgeValidation.maximumCursorBytes)
        XCTAssertEqual(oversized.utf8.count, BridgeValidation.maximumCursorBytes + 1)
        XCTAssertEqual(BridgeValidation.cursor(maximum), maximum)
        XCTAssertNil(BridgeValidation.cursor(oversized))
    }

    func testCRMStatusClassificationIsFailClosedAndBounded() async throws {
        try await assertSubmitFailure(
            protocolClass: ConflictURLProtocol.self,
            expected: .idempotencyConflict
        )
        try await assertSubmitFailure(
            protocolClass: TooLargeURLProtocol.self,
            expected: .permanentRequest
        )
        try await assertSubmitFailure(
            protocolClass: RateLimitedURLProtocol.self,
            expected: .retryable(retryAfterSeconds: 3_600)
        )
        try await assertSubmitFailure(
            protocolClass: CapacityURLProtocol.self,
            expected: .serverCapacity
        )
    }

    func testSuccessfulResponseRequiresJSONAndReceiptStatusAgreement() async throws {
        try await assertSubmitFailure(
            protocolClass: WrongContentTypeURLProtocol.self,
            expected: .unexpectedResponse
        )
        try await assertSubmitFailure(
            protocolClass: WrongReceiptOperationURLProtocol.self,
            expected: .unexpectedResponse
        )
    }

    func testWriterLeaseAndBatchUseClosedProtocolAndFrozenFenceHeaders() async throws {
        let leaseClient = try CRMClient(
            origin: CRMOrigin(URL(string: "https://crm.example.test")!),
            token: "crm-token",
            installationID: "installation-1",
            transport: BoundedHTTPSession(protocolClasses: [WriterLeaseURLProtocol.self])
        )
        let grantID = "grant-00000000000000000000000000"
        let lease = try await leaseClient.writerLease(CRMWriterLeaseRequest(
            operation: .acquire,
            grantID: grantID
        ))
        XCTAssertEqual(lease.status, .active)
        XCTAssertEqual(lease.epoch, 7)

        let batchClient = try CRMClient(
            origin: CRMOrigin(URL(string: "https://crm.example.test")!),
            token: "crm-token",
            installationID: "installation-1",
            transport: BoundedHTTPSession(protocolClasses: [FencedBatchURLProtocol.self])
        )
        let receipt = try await batchClient.submit(
            body: Data("{}".utf8),
            fence: CRMWriterFence(grantID: grantID, epoch: 7)
        )
        XCTAssertTrue(receipt.accepted)
    }

    func testWriterFenceErrorsAreClassifiedWithoutFallingBackToSequenceConflict() async throws {
        try await assertSubmitFailure(
            protocolClass: WriterFenceRequiredURLProtocol.self,
            expected: .writerFenceRequired
        )
        try await assertSubmitFailure(
            protocolClass: WriterSupersededURLProtocol.self,
            expected: .writerSuperseded
        )
        try await assertSubmitFailure(
            protocolClass: InvalidWriterFenceURLProtocol.self,
            expected: .invalidWriterFence
        )
    }

    private func assertSubmitFailure(
        protocolClass: AnyClass,
        expected: BridgeFailure
    ) async throws {
        let transport = BoundedHTTPSession(protocolClasses: [protocolClass])
        let client = try CRMClient(
            origin: CRMOrigin(URL(string: "https://crm.example.test")!),
            token: "crm-token",
            installationID: "installation-1",
            transport: transport
        )
        do {
            _ = try await client.submit(body: Data("{}".utf8))
            XCTFail("unexpected successful submission")
        } catch {
            XCTAssertEqual(error as? BridgeFailure, expected)
        }
    }
}

private class StaticURLProtocol: URLProtocol, @unchecked Sendable {
    class var status: Int { 200 }
    class var headers: [String: String] { ["Content-Type": "application/json"] }
    class var responseBody: Data { Data("{}".utf8) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: Self.status,
            httpVersion: "HTTP/1.1",
            headerFields: Self.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            body.append(buffer, count: count)
        }
        return body
    }
}

private final class OversizeURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var responseBody: Data { Data(repeating: 0x41, count: 10) }
}

private final class MessageQueryURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var responseBody: Data {
        try! JSONEncoder().encode(BeeperMessagePage(
            items: [],
            hasMore: false,
            oldestCursor: nil,
            newestCursor: opaqueCursorFixture
        ))
    }

    override func startLoading() {
        let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
        let cursor = components?.queryItems?.first(where: { $0.name == "cursor" })?.value
        let direction = components?.queryItems?.first(where: { $0.name == "direction" })?.value
        let expectedQuery =
            "cursor=cursor%2B%2F%3D%3F%26%0AGr%C3%BC%C3%9Fe-%F0%9F%A7%AD%01&direction=after"
        let encodedPath = request.url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)?.percentEncodedPath
        }
        guard cursor == opaqueCursorFixture, direction == "after",
              components?.percentEncodedQuery == expectedQuery,
              encodedPath?.contains("chat%2Fwith%3Freserved") == true
        else {
            client?.urlProtocol(self, didFailWithError: BridgeFailure.invalidConfiguration)
            return
        }
        super.startLoading()
    }
}

private final class ConflictURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 409 }
    override class var responseBody: Data { Data("{\"error\":\"idempotency_conflict\"}".utf8) }
}

private final class TooLargeURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 413 }
}

private final class RateLimitedURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 429 }
    override class var headers: [String: String] {
        ["Content-Type": "application/json", "Retry-After": "999999"]
    }
}

private final class CapacityURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 507 }
}

private final class WrongContentTypeURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 201 }
    override class var headers: [String: String] { ["Content-Type": "text/plain"] }
    override class var responseBody: Data {
        Data("{\"accepted\":true,\"receipt_id\":\"00000000-0000-0000-0000-000000000000\",\"operation\":\"accepted\",\"sequence\":1,\"identity_count\":0,\"activity_day_count\":0}".utf8)
    }
}

private final class WrongReceiptOperationURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 201 }
    override class var responseBody: Data {
        Data("{\"accepted\":true,\"receipt_id\":\"00000000-0000-0000-0000-000000000000\",\"operation\":\"duplicate\",\"sequence\":1,\"identity_count\":0,\"activity_day_count\":0}".utf8)
    }
}

private final class WriterLeaseURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var responseBody: Data {
        Data("""
        {"schema_version":1,"source":"beeper","status":"active","epoch":7,"lease_expires_at":"2026-08-10T12:05:00.000Z","server_time":"2026-08-10T12:00:00.000Z","renew_after_seconds":75}
        """.utf8)
    }

    override func startLoading() {
        let decoded = requestBody().flatMap {
            try? JSONDecoder().decode(CRMWriterLeaseRequest.self, from: $0)
        }
        guard request.url?.path == "/crm/chat-activity/writer-lease",
              request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "X-Beeper-Installation-ID") == "installation-1",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer crm-token",
              decoded?.operation == .acquire,
              decoded?.grantID == "grant-00000000000000000000000000",
              decoded?.epoch == nil
        else {
            client?.urlProtocol(self, didFailWithError: BridgeFailure.invalidConfiguration)
            return
        }
        super.startLoading()
    }
}

private final class FencedBatchURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 201 }
    override class var responseBody: Data {
        Data("{\"accepted\":true,\"receipt_id\":\"00000000-0000-4000-8000-000000000001\",\"operation\":\"accepted\",\"sequence\":1,\"identity_count\":0,\"activity_day_count\":0}".utf8)
    }

    override func startLoading() {
        guard request.url?.path == "/crm/chat-activity/batches",
              request.value(forHTTPHeaderField: "X-Beeper-Writer-Grant") ==
                "grant-00000000000000000000000000",
              request.value(forHTTPHeaderField: "X-Beeper-Writer-Epoch") == "7"
        else {
            client?.urlProtocol(self, didFailWithError: BridgeFailure.invalidWriterFence)
            return
        }
        super.startLoading()
    }
}

private final class WriterFenceRequiredURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 409 }
    override class var responseBody: Data { Data("{\"error\":\"writer_fence_required\"}".utf8) }
}

private final class WriterSupersededURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 409 }
    override class var responseBody: Data { Data("{\"error\":\"writer_superseded\"}".utf8) }
}

private final class InvalidWriterFenceURLProtocol: StaticURLProtocol, @unchecked Sendable {
    override class var status: Int { 400 }
    override class var responseBody: Data { Data("{\"error\":\"invalid_writer_fence\"}".utf8) }
}
