import Foundation
import SwiftData
import XCTest
#if IOS_TEST_TARGET
@testable import MinitiMobile
#else
@testable import miniti
#endif

/// Roadmap P0.6: every failure class of the managed API path, driven through a stubbed
/// `URLSession` so nothing touches the network. Covers `send()`'s auth handling (bearer,
/// one silent refresh, revocation) and `validateResponse()`'s status mapping.
final class MinitiAPIServiceTransportTests: XCTestCase {
    private var session: URLSession!
    private var auth: ClientAuthManager!
    private var api: MinitiAPIService!
    private let deviceID = TestSupport.testDeviceID

    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
        session = TestSupport.stubbedSession()
        auth = TestSupport.enrolledAuthManager(session: session)
        api = MinitiAPIService(session: session, auth: auth)
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    private static let usageBody = """
    {"minutes_used": 12.5, "minutes_limit": 500, "resets_at": "2026-10-01T00:00:00Z", "tier": "free", "entitlement_via_account": false}
    """

    private func path(_ request: URLRequest) -> String {
        request.url?.path ?? ""
    }

    func testV2StartRenewAndFinishUseTheSharedWireFixture() async throws {
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(ContractFixtures.managedAccounting.utf8)) as? [String: Any])
        let recording = UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000")!
        let startData = try JSONSerialization.data(withJSONObject: fixture["start_response"]!)
        let finishData = try JSONSerialization.data(withJSONObject: fixture["finish_response"]!)
        StubURLProtocol.handler = { request in
            (200, request.url?.path.hasSuffix("/session/end") == true ? finishData : startData)
        }
        let start = try await api.requestSession(deviceId: deviceID, model: "nova-3", language: "multi", recordingID: recording)
        XCTAssertEqual(start.accountingVersion, 2)
        XCTAssertNotNil(start.sessionStartedAt)
        let renewed = try await api.requestSession(deviceId: deviceID, model: "nova-3", language: "ru", recordingID: recording, renewalSessionID: start.sessionId)
        XCTAssertEqual(renewed.sessionId, start.sessionId)
        let finish = try await api.endSession(deviceId: deviceID, sessionId: start.sessionId, durationMinutes: 74, recordingID: recording, durationMS: 4_440_000)
        XCTAssertEqual(finish.minutesUsed, 74)
        for (request, key) in zip(StubURLProtocol.requests, ["start", "renew", "finish"]) {
            var body = try XCTUnwrap(JSONSerialization.jsonObject(with: TestSupport.bodyData(of: request)) as? [String: Any])
            if key != "finish" { XCTAssertEqual(body["language"] as? String, key == "start" ? "multi" : "ru") }
            body.removeValue(forKey: "language") // Additive 3.12 reporting metadata; accounting fixture stays unchanged.
            XCTAssertEqual(body as NSDictionary, fixture[key] as? NSDictionary)
        }
    }

    func testCloudBusy503IsRetryableRatherThanAConflictOrFailure() async throws {
        StubURLProtocol.script = { _ in
            StubURLProtocol.json(503, #"{"error":"busy"}"#)
        }
        do {
            _ = try await api.manifest()
            XCTFail("expected transient contention")
        } catch let error as CloudSyncError {
            XCTAssertEqual(error, .busy(retryAfter: 2))
        }
    }

    func testMalformedManifestAndUnrelatedPaymentRefusalCannotInitializeProvenance() async throws {
        for body in ["{}", #"{"entries":[{"id":"bad"}],"latest_seq":1}"#, #"{"entries":[],"latest_seq":-1}"#] {
            StubURLProtocol.script = { _ in StubURLProtocol.json(200, body) }
            do { _ = try await api.manifest(); XCTFail("malformed manifest must remain pending") }
            catch let error as CloudSyncError { XCTAssertEqual(error, .server(code: "manifest_unreadable", status: 200)) }
        }
        StubURLProtocol.script = { _ in StubURLProtocol.json(402, #"{"error":"different_payment_problem"}"#) }
        do { _ = try await api.manifest(); XCTFail("only pro_required is definitive no-cloud") }
        catch let error as CloudSyncError { XCTAssertEqual(error, .server(code: "different_payment_problem", status: 402)) }
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, #"{"entries":[],"latest_seq":0}"#) }
        let empty = try await api.manifest()
        XCTAssertTrue(empty.entries.isEmpty)
    }

    func testMeetingCopyWireUsesProofOwnerAndReturnsAuthoritativeReplayState() async throws {
        let source = UUID(), destination = UUID()
        StubURLProtocol.script = { _ in StubURLProtocol.json(201, #"{"grant_id":"xgr_test","expires_at":"2099-01-01T00:00:00Z"}"#) }
        let grant = try await api.mintMeetingExport(ids: [source], account: "acct_test", credential: auth.credentialGeneration)
        XCTAssertEqual(grant.id, "xgr_test")
        let mint = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertNotNil(mint.value(forHTTPHeaderField: "X-Request-Proof"))
        let minted = try XCTUnwrap(JSONSerialization.jsonObject(with: TestSupport.bodyData(of: mint)) as? [String: Any])
        XCTAssertEqual(minted["meeting_ids"] as? [String], [source.uuidString.lowercased()])
        let doc: [String: Any] = ["schema_version": 1, "id": destination.uuidString.lowercased(), "title": "Edited on destination", "start_time": "2026-12-04T10:00:00Z", "end_time": "2026-12-04T11:00:00Z", "updated_at": "2026-12-04T11:00:00Z", "segments": []]
        let response = try JSONSerialization.data(withJSONObject: ["id": destination.uuidString.lowercased(), "server_revision": 7, "copied": true, "document": doc])
        StubURLProtocol.script = nil
        StubURLProtocol.handler = { _ in (200, response) }
        let result = try await api.copyMeeting(destinationID: destination, sourceID: source, sourceAccount: "A", grant: grant.id,
            document: JSONSerialization.data(withJSONObject: doc), account: "acct_test", credential: auth.credentialGeneration)
        guard case .copied(let state) = result else { return XCTFail("expected copied state") }
        XCTAssertEqual(state.id, destination); XCTAssertEqual(state.revision, 7)
        XCTAssertEqual(state.document?["title"] as? String, "Edited on destination")
        let request = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Request-Proof"))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: TestSupport.bodyData(of: request)) as? [String: Any])
        XCTAssertEqual(sent["copied_from"] as? [String: String], ["account": "A", "id": source.uuidString.lowercased(), "grant": grant.id])
        XCTAssertEqual(sent["base_revision"] as? Int, 0)
        let before = StubURLProtocol.requests.count
        do {
            _ = try await api.mintMeetingExport(ids: [source], account: "wrong", credential: auth.credentialGeneration)
            XCTFail("a replaced owner must not mint")
        } catch {}
        XCTAssertEqual(StubURLProtocol.requests.count, before)
    }

    func testCopyDuplicateAndMalformedSuccessAreDistinct() async throws {
        let source = UUID(), destination = UUID(), existing = UUID()
        let doc: [String: Any] = ["schema_version": 1, "id": existing.uuidString.lowercased(), "title": "Existing import", "start_time": "2026-12-04T10:00:00Z", "end_time": "2026-12-04T11:00:00Z", "updated_at": "2026-12-04T11:00:00Z", "segments": []]
        let response = try JSONSerialization.data(withJSONObject: ["error": "external_duplicate", "existing_id": existing.uuidString.lowercased(), "server_revision": 3, "document": doc])
        StubURLProtocol.handler = { _ in (409, response) }
        let result = try await api.copyMeeting(destinationID: destination, sourceID: source, sourceAccount: "A", grant: "grant", document: Data("{}".utf8), account: "acct_test", credential: auth.credentialGeneration)
        guard case .alreadyPresent(let state) = result else { return XCTFail("expected existing import") }
        XCTAssertEqual(state.id, existing); XCTAssertEqual(state.revision, 3)
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, #"{"copied":true,"revision":1}"#) }
        do {
            _ = try await api.copyMeeting(destinationID: destination, sourceID: source, sourceAccount: "A", grant: "grant", document: Data("{}".utf8), account: "acct_test", credential: auth.credentialGeneration)
            XCTFail("malformed success must retain the pending mapping")
        } catch let error as CloudSyncError { XCTAssertEqual(error, .server(code: "copy_unreadable", status: 200)) }
    }

    func testDeletedCopyReplayIsTerminalForOnlyThatItem() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, #"{"copied":true,"deleted":true,"revision":2}"#) }
        let result = try await api.copyMeeting(destinationID: UUID(), sourceID: UUID(), sourceAccount: "A", grant: "grant", document: Data("{}".utf8), account: "acct_test", credential: auth.credentialGeneration)
        guard case .noLongerAvailable = result else { return XCTFail("a deleted replay must not hold later copies") }
    }

    func testOwnedElsewhereWireResultDoesNotBecomeARevisionConflict() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(409, #"{"error":"owned_elsewhere"}"#) }
        let result = try await api.putMeeting(id: UUID(), baseRevision: 0, document: Data("{}".utf8))
        guard case .ownedElsewhere = result else { return XCTFail("must not retry as a document conflict") }
    }

    // MARK: Happy path and auth headers

    func testUsageDecodesAndCarriesBearerAndIdentityHeaders() async throws {
        StubURLProtocol.script = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-ID"), TestSupport.testDeviceID)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-App-Mode"), "managed")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Platform"), MinitiAPIService.platformHeader)
            return StubURLProtocol.json(200, Self.usageBody)
        }
        let usage = try await api.checkUsage(deviceId: deviceID)
        XCTAssertEqual(usage.minutesUsed, 12.5)
        XCTAssertEqual(usage.tier, "free")
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
    }

    func testVersionCheckWorksWithoutEnrollmentAndSendsNoBearer() async throws {
        api = MinitiAPIService(session: session, auth: TestSupport.unenrolledAuthManager(session: session))
        StubURLProtocol.script = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return StubURLProtocol.json(200, #"{"latest_version": "2.9.0", "download_url": "https://miniti.app/download"}"#)
        }
        let info = try await api.checkVersion()
        XCTAssertEqual(info.latestVersion, "2.9.0")
    }

    func testBillableRouteWithoutEnrollmentThrowsBeforeAnyRequest() async {
        api = MinitiAPIService(session: session, auth: TestSupport.unenrolledAuthManager(session: session))
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected notEnrolled")
        } catch MinitiAPIService.ServiceError.notEnrolled {
            XCTAssertTrue(StubURLProtocol.requests.isEmpty, "no request may leave the app without an account")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: Status mapping

    func testPaymentRequiredMapsToLimitReachedWithFields() async {
        StubURLProtocol.script = { _ in
            StubURLProtocol.json(402, #"{"error": "limit_reached", "message": "Monthly limit", "minutes_used": 512.5, "resets_at": "2026-10-01T00:00:00Z"}"#)
        }
        do {
            _ = try await api.requestSession(deviceId: deviceID, model: "nova-3")
            XCTFail("expected limitReached")
        } catch MinitiAPIService.ServiceError.limitReached(let used, let resets) {
            XCTAssertEqual(used, 512.5)
            XCTAssertNotNil(resets)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testForbiddenMapsToDeviceDisabledOrAccessDenied() async {
        StubURLProtocol.script = { _ in StubURLProtocol.json(403, #"{"error": "device_disabled", "message": "disabled"}"#) }
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected deviceDisabled")
        } catch MinitiAPIService.ServiceError.deviceDisabled {
        } catch {
            XCTFail("unexpected \(error)")
        }

        StubURLProtocol.script = { _ in StubURLProtocol.json(403, #"{"error": "forbidden"}"#) }
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected serverError")
        } catch MinitiAPIService.ServiceError.serverError(let message) {
            XCTAssertEqual(message, "Access denied")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testTooManyRequestsMapsToRateLimited() async {
        StubURLProtocol.script = { _ in (429, Data(), ["Retry-After": "7"]) }
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected rateLimited")
        } catch MinitiAPIService.ServiceError.rateLimited {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testServerErrorsCarryTheBackendMessageOrTheStatus() async {
        StubURLProtocol.script = { _ in StubURLProtocol.json(500, #"{"error": "internal_error", "message": "Deepgram grant failed"}"#) }
        do {
            _ = try await api.requestSession(deviceId: deviceID, model: "nova-3")
            XCTFail("expected serverError")
        } catch MinitiAPIService.ServiceError.serverError(let message) {
            XCTAssertEqual(message, "Deepgram grant failed")
        } catch {
            XCTFail("unexpected \(error)")
        }

        StubURLProtocol.script = { _ in (502, Data("<html>bad gateway</html>".utf8), ["Content-Type": "text/html"]) }
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected serverError")
        } catch MinitiAPIService.ServiceError.serverError(let message) {
            XCTAssertEqual(message, "HTTP 502")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testMalformedSuccessBodyMapsToInvalidResponse() async {
        // `UsageInfo` tolerates odd field types on purpose; a body that is not JSON at all
        // and a session reply missing its required token are the real malformed cases.
        StubURLProtocol.script = { _ in (200, Data("<html>not json</html>".utf8), ["Content-Type": "text/html"]) }
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected invalidResponse")
        } catch MinitiAPIService.ServiceError.invalidResponse {
        } catch {
            XCTFail("unexpected \(error)")
        }

        // A JSON object without the expected fields is reported through the error envelope
        // decoder, which defaults the code to `unknown_error` rather than hiding the body.
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, #"{"unexpected": true}"#) }
        do {
            _ = try await api.requestSession(deviceId: deviceID, model: "nova-3")
            XCTFail("expected serverError")
        } catch MinitiAPIService.ServiceError.serverError(let message) {
            XCTAssertEqual(message, "unknown_error")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: Token lifecycle

    func testExpiredTokenIsRefreshedOnceAndTheRequestRetried() async throws {
        var usageCalls = 0
        StubURLProtocol.script = { request in
            switch request.url?.path ?? "" {
            case "/api/usage":
                usageCalls += 1
                if usageCalls == 1 {
                    return StubURLProtocol.json(401, #"{"error": "token_expired", "message": "expired"}"#)
                }
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok2", "the retry carries the refreshed token")
                return StubURLProtocol.json(200, Self.usageBody)
            case "/api/auth/token":
                let body = try JSONSerialization.jsonObject(with: TestSupport.bodyData(of: request)) as? [String: Any]
                XCTAssertEqual(body?["grant_type"] as? String, "refresh")
                XCTAssertEqual(body?["refresh_token"] as? String, "mrt_x")
                return StubURLProtocol.json(200, #"{"token_type": "Bearer", "access_token": "tok2", "expires_in": 3600, "refresh_token": "mrt_y"}"#)
            default:
                XCTFail("unexpected request \(request.url?.path ?? "")")
                return StubURLProtocol.json(500, "{}")
            }
        }

        let usage = try await api.checkUsage(deviceId: deviceID)
        XCTAssertEqual(usage.minutesUsed, 12.5)
        XCTAssertEqual(StubURLProtocol.requests.map { $0.url?.path ?? "" }, ["/api/usage", "/api/auth/token", "/api/usage"])
        XCTAssertTrue(auth.isEnrolled)
    }

    func testSecondUnauthorizedAfterRefreshSurfacesAsServerError() async {
        StubURLProtocol.script = { request in
            if request.url?.path == "/api/auth/token" {
                return StubURLProtocol.json(200, #"{"token_type": "Bearer", "access_token": "tok2", "expires_in": 3600}"#)
            }
            return StubURLProtocol.json(401, #"{"error": "token_expired", "message": "still expired"}"#)
        }
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected serverError")
        } catch MinitiAPIService.ServiceError.serverError(let message) {
            XCTAssertEqual(message, "still expired")
            XCTAssertEqual(StubURLProtocol.requests.filter { $0.url?.path == "/api/usage" }.count, 2, "exactly one silent retry")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testRevokedInstallationClearsLocalCredentials() async {
        StubURLProtocol.script = { _ in StubURLProtocol.json(401, #"{"error": "installation_revoked", "message": "revoked"}"#) }
        do {
            _ = try await api.checkUsage(deviceId: deviceID)
            XCTFail("expected authRevoked")
        } catch MinitiAPIService.ServiceError.authRevoked {
            XCTAssertFalse(auth.isEnrolled, "a revoked device signs out locally")
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: Transport failures

    func testTimeoutAndOfflineErrorsPropagateAsURLErrors() async {
        for code in [URLError.timedOut, URLError.notConnectedToInternet, URLError.networkConnectionLost, URLError.cannotConnectToHost] {
            StubURLProtocol.script = { _ in throw URLError(code) }
            do {
                _ = try await api.checkUsage(deviceId: deviceID)
                XCTFail("expected \(code)")
            } catch let error as URLError {
                XCTAssertEqual(error.code, code)
            } catch {
                XCTFail("unexpected \(error) for \(code)")
            }
        }
    }

    func testTransientClassificationMatchesTheInsightsRetryPolicy() {
        for code in [URLError.timedOut, URLError.networkConnectionLost, URLError.cannotConnectToHost, URLError.cannotFindHost] {
            XCTAssertTrue(AppState.isTransientInsightsError(URLError(code)), "\(code) should retry")
        }
        XCTAssertTrue(AppState.isTransientInsightsError(MinitiAPIService.ServiceError.serverError("HTTP 504")))
        XCTAssertFalse(AppState.isTransientInsightsError(MinitiAPIService.ServiceError.rateLimited))
        XCTAssertFalse(AppState.isTransientInsightsError(MinitiAPIService.ServiceError.limitReached(minutesUsed: 500, resetsAt: nil)))
    }

    func testCancellationMidFlightThrowsCancelled() async {
        StubURLProtocol.delay = 2
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, Self.usageBody) }
        let api = self.api!
        let task = Task { try await api.checkUsage(deviceId: TestSupport.testDeviceID) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .cancelled)
        } catch is CancellationError {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: Calendar and CRM through the same transport

    func testGoogleEventsDecodeTheBackendWireFormat() async throws {
        StubURLProtocol.script = { request in
            XCTAssertEqual(request.url?.path, "/api/google/events")
            XCTAssertTrue(request.url?.query?.contains("include_filtered=true") == true)
            return StubURLProtocol.json(200, CalendarEventDecodingTests.wirePayload)
        }
        let events = try await api.googleEvents(deviceId: deviceID, includeFiltered: true)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events[0].meetLink, "https://meet.google.com/abc-defg-hij")
        XCTAssertEqual(events[0].attendees.map(\.displayName), ["Sam Lee", nil])
        XCTAssertEqual(events[1].skipReason, "out_of_office")
    }

    func testCRMStatusUsesTheInjectedSessionAndWritesCarryAProof() async throws {
        StubURLProtocol.script = { request in
            switch request.url?.path ?? "" {
            case "/api/attio/status":
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Request-Proof"), "reads carry no proof")
                return StubURLProtocol.json(200, #"{"connected": true, "account_label": "Acme"}"#)
            case "/api/twenty/status":
                return StubURLProtocol.json(200, #"{"connected": false}"#)
            case "/api/session/end":
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Request-Proof"), "writes carry a proof")
                return StubURLProtocol.json(200, #"{"success": true, "minutes_used": 13.0}"#)
            default:
                return StubURLProtocol.json(500, "{}")
            }
        }
        let attio = try await api.attioStatus(deviceId: deviceID)
        XCTAssertTrue(attio.connected)
        XCTAssertEqual(attio.accountLabel, "Acme")
        let twenty = try await api.twentyStatus(deviceId: deviceID)
        XCTAssertFalse(twenty.connected)
        _ = try await api.endSession(deviceId: deviceID, sessionId: "sess_1", durationMinutes: 0.5)
        XCTAssertEqual(StubURLProtocol.requests.count, 3)
    }
}

extension MinitiAPIServiceTransportTests {
    func testAIHTTP200DecodeFailureCarriesOnlyBoundedCorrelationAndStatus() async throws {
        let context = AIRequestObservation(accountID: auth.status.accountID, credentialGeneration: auth.credentialGeneration, stage: "final")
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, "not valid JSON, private response") }
        await AIRequestDiagnostics.$current.withValue(context) {
            do {
                _ = try await api.generateInsights(deviceId: deviceID, transcript: "synthetic transcript", existingSummary: nil,
                    existingTitle: nil, mode: "standard", model: OpenAIModel.gpt6Luna.rawValue)
                XCTFail("malformed successful response must fail decoding")
            } catch {
                let fields = context.fields(mode: "standard", error: error)
                XCTAssertEqual(fields["failure_category"], "decode")
                XCTAssertEqual(fields["status"], "200")
                XCTAssertEqual(fields["ai_stage"], "final")
                XCTAssertEqual(fields["request_id"], StubURLProtocol.requests.last?.value(forHTTPHeaderField: "X-Client-Request-ID"))
                XCTAssertNotNil(fields["request_id"].flatMap(UUID.init(uuidString:)))
                XCTAssertFalse(fields.values.contains { $0.contains("private") || $0.contains("transcript") })
            }
        }
        XCTAssertNil(AIRequestDiagnostics.current)
    }

    func testAITransportCancellationAndAdmissionKeepDistinctCategoriesWithoutChangingErrors() async throws {
        for (code, category) in [(URLError.timedOut, "timeout"), (.networkConnectionLost, "transport"), (.cancelled, "cancelled")] {
            let context = AIRequestObservation(accountID: nil, credentialGeneration: 0, stage: "live")
            StubURLProtocol.script = { _ in throw URLError(code) }
            await AIRequestDiagnostics.$current.withValue(context) {
                do {
                    _ = try await api.generateInsights(deviceId: deviceID, transcript: "fixture", existingSummary: nil, existingTitle: nil, mode: "standard", model: "fixture")
                    XCTFail("expected transport error")
                } catch {
                    XCTAssertEqual((error as? URLError)?.code, code, "Diagnostic context must not wrap or change existing retry errors")
                    XCTAssertEqual(context.fields(mode: "standard", error: error)["failure_category"], category)
                    XCTAssertNil(context.fields(mode: "standard", error: error)["status"])
                }
            }
        }
        XCTAssertEqual(AIRequestDiagnostics.category(MinitiAPIService.ServiceError.rateLimited, status: 429), "admission")
        XCTAssertEqual(AIRequestDiagnostics.category(MinitiAPIService.ServiceError.authRevoked), "auth")
        XCTAssertEqual(AIRequestDiagnostics.category(MinitiAPIService.ServiceError.serverError("private provider message")), "unknown")
    }

    func testNoCorrelationOutsideAnObservedAIRequestAndContextsDoNotLeakAcrossModes() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, Self.usageBody) }
        _ = try await api.checkUsage(deviceId: deviceID)
        XCTAssertNil(StubURLProtocol.requests.last?.value(forHTTPHeaderField: "X-Client-Request-ID"))
        let context = AIRequestObservation(accountID: nil, credentialGeneration: 0, stage: "saved")
        let old = context.start(mode: "standard")
        let current = context.start(mode: "questions")
        context.received(status: 503, requestID: old)
        XCTAssertNil(context.fields(mode: "questions", error: CancellationError())["status"])
        context.received(status: 200, requestID: current)
        XCTAssertNil(context.fields(mode: "standard", error: CancellationError())["request_id"])
        XCTAssertEqual(context.fields(mode: "questions", error: CancellationError())["status"], "200")
    }
}


extension MinitiAPIServiceTransportTests {
    @MainActor
    func testAccountConnectionSelectionSendsExplicitNoneWithProof() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(200,
            #"{"account_owned":true,"connections":[{"id":"opaque-id","label":"Workspace","revision":2}],"selected_connection_id":null,"routing_revision":3}"#) }
        let list = try await api.selectAccountConnection(.attio, id: nil)
        XCTAssertNil(list.selectedID)
        XCTAssertEqual(list.connections.first?.id, "opaque-id")
        let request = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Request-Proof"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: TestSupport.bodyData(of: request)) as? [String: Any])
        XCTAssertTrue(body["connection_id"] is NSNull)
        XCTAssertEqual(body["action"] as? String, "select")
    }

    @MainActor
    func testIntegrationScopePreservesOpaqueIDAndDropsHeldResponseAfterRouteChange() async throws {
        let app = AppState()
        app.clientAuthManager = auth
        app.reconcileIntegrationIdentity()
        let scope = try app.integrationScope(.attio)
        let bound = IntegrationRequestScope(provider: .attio, accountID: scope.accountID,
            credentialGeneration: scope.credentialGeneration, connectionID: "opaque-lower-id", isCurrent: scope.isCurrent)
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, #"{"connected":true}"#) }
        let gate = StubURLProtocol.ResponseGate(); StubURLProtocol.context.gate = gate
        let task = Task { try await IntegrationRequestScope.$current.withValue(bound) {
            try await api.attioStatus(deviceId: deviceID)
        } }
        try await TestSupport.waitUntil { !StubURLProtocol.requests.isEmpty }
        XCTAssertEqual(StubURLProtocol.lastRequest?.value(forHTTPHeaderField: "X-Connection-ID"), "opaque-lower-id")
        app.invalidateIntegration(.attio)
        gate.release()
        do { _ = try await task.value; XCTFail("a stale status cannot publish") }
        catch let MinitiAPIService.ServiceError.apiError(code, _, status) {
            XCTAssertEqual(code, "connection_changed"); XCTAssertEqual(status, 409)
        }
        let count = StubURLProtocol.requests.count
        do { _ = try await IntegrationRequestScope.$current.withValue(bound) { try await api.attioStatus(deviceId: deviceID) }; XCTFail("closed route must not dispatch") }
        catch { }
        XCTAssertEqual(StubURLProtocol.requests.count, count)
    }

    @MainActor
    func testConnectionRefusalIsTerminalForAutomaticDelivery() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(409, #"{"error":"connection_changed","message":"Review connection"}"#) }
        do { _ = try await api.attioStatus(deviceId: deviceID); XCTFail("expected typed refusal") }
        catch let error as MinitiAPIService.ServiceError {
            XCTAssertEqual(AppState.deliveryOutcome(for: error), .reject(reason: "connection changed; check the CRM before sending again"))
        }
    }

    @MainActor
    func testConnectionRefreshBusyKeepsBoundedAutomaticRetry() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(503, #"{"error":"connection_refresh_busy"}"#) }
        do { _ = try await api.attioStatus(deviceId: deviceID); XCTFail("expected temporary refusal") }
        catch let error as MinitiAPIService.ServiceError {
            XCTAssertEqual(AppState.deliveryOutcome(for: error), .retry(reason: "connection service temporarily unavailable"))
            XCTAssertEqual(AppState.deliveryOutcome(for: error, providerWriteStarted: true),
                           .reject(reason: "send outcome unknown; check the CRM before sending again"))
        }
    }

    @MainActor
    func testProviderReplyCannotSurviveCredentialClearing() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(200, #"{"connected":true}"#) }
        let gate = StubURLProtocol.ResponseGate(); StubURLProtocol.context.gate = gate
        let task = Task { try await api.attioStatus(deviceId: deviceID) }
        try await TestSupport.waitUntil { !StubURLProtocol.requests.isEmpty }
        auth.clearLocal()
        gate.release()
        do { _ = try await task.value; XCTFail("former account response must be discarded") }
        catch { }
    }
}

@MainActor
final class AccountIntegrationStateTests: XCTestCase {
    private var app: AppState!
    override func setUp() async throws {
        StubURLProtocol.reset()
        let session = TestSupport.stubbedSession()
        let auth = TestSupport.enrolledAuthManager(session: session)
        app = AppState(); app.clientAuthManager = auth
        app.minitiAPIService = MinitiAPIService(session: session, auth: auth)
        app.accountDataPolicyRefusal = .init(revision: 1, meeting: .init(revision: 1, ready: true), integration: .init(revision: 1, ready: true))
        app.reconcileIntegrationIdentity()
    }
    override func tearDown() async throws { StubURLProtocol.reset(); app = nil }

    private func list(_ id: String?, revision: Int) -> AccountConnectionList {
        .init(accountOwned: true, connections: [.init(id: "x", label: "First", revision: 1), .init(id: "y", label: "Second", revision: 1)], selectedID: id, routingRevision: revision)
    }

    private func event() throws -> MinitiAPIService.CalendarEvent {
        try JSONDecoder().decode(MinitiAPIService.CalendarEvent.self, from: Data(
            #"{"id":"prep-event","title":"Prepared call","start":"2026-12-06T12:00:00Z","end":"2026-12-06T13:00:00Z","isAllDay":false,"status":"confirmed","attendees":[]}"#.utf8))
    }

    func testFirstConnectionLoadAndRelaunchPreservePreparationNotes() throws {
        let event = try event()
        app.updatePrepNotes("My preparation", for: event)
        app.integrationAccountID = nil // First upgrade has notes but no ownership baseline.
        UserDefaults.standard.removeObject(forKey: "integrations.cacheAccountID")
        app.reconcileIntegrationIdentity()
        XCTAssertFalse(app.hasResolvedCalendarConnection)
        XCTAssertEqual(app.prepNotes(for: event), "My preparation")
        app.applyAccountConnections(list("x", revision: 1), provider: .google)
        XCTAssertEqual(app.prepNotes(for: event), "My preparation")
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "calendarPrepNotes.v1"))
        let relaunched = AppState()
        relaunched.clientAuthManager = app.clientAuthManager
        relaunched.accountDataPolicyRefusal = app.accountDataPolicyRefusal
        relaunched.reconcileIntegrationIdentity()
        relaunched.applyAccountConnections(list("x", revision: 1), provider: .google)
        XCTAssertEqual(relaunched.prepNotes(for: event), "My preparation")
        relaunched.applyAccountConnections(list("y", revision: 2), provider: .google)
        XCTAssertEqual(relaunched.prepNotes(for: event), "", "a proven destination change clears former connection data")
    }

    func testDueCRMOnColdLaunchRetriesUnavailableListInsteadOfFailing() async throws {
        StubURLProtocol.script = { _ in throw URLError(.notConnectedToInternet) }
        let id = UUID()
        XCTAssertTrue(app.deliveryOutbox.stageCRM(.attio, meetingID: UUID(), id: id,
            integration: .init(accountID: "acct_test", connectionID: "x")))
        XCTAssertTrue(app.deliveryOutbox.releaseCRM(id: id))
        await app.deliveryOutbox.processDue()
        try await TestSupport.waitUntil { self.app.deliveryOutbox.item(id: id)?.attempts == 1 }
        XCTAssertEqual(app.deliveryOutbox.item(id: id)?.state, .pending)
        XCTAssertEqual(app.deliveryOutbox.item(id: id)?.integration?.connectionID, "x")
    }

    func testUnreadableCredentialLaunchPreservesNotesIdentityAndPendingCRM() async throws {
        app.applyAccountConnections(list("x", revision: 1), provider: .google)
        let event = try event()
        app.updatePrepNotes("Keep during keychain lock", for: event)
        let session = TestSupport.stubbedSession()
        app.clientAuthManager = ClientAuthManager(store: LockedIntegrationCredentialStore(),
            baseURL: "https://api.test/api", session: session, deviceIDProvider: { "550e8400-e29b-41d4-a716-446655440000" })
        app.reconcileIntegrationIdentity()
        XCTAssertEqual(app.prepNotes(for: event), "Keep during keychain lock")
        XCTAssertEqual(app.integrationAccountID, "acct_test")
        XCTAssertEqual(IntegrationSelectionSnapshot.load(.google)?.selectedID, "x")
        let id = UUID()
        XCTAssertTrue(app.deliveryOutbox.stageCRM(.attio, meetingID: UUID(), id: id,
            integration: .init(accountID: "acct_test", connectionID: "x")))
        XCTAssertTrue(app.deliveryOutbox.releaseCRM(id: id))
        await app.deliveryOutbox.processDue()
        XCTAssertEqual(app.deliveryOutbox.item(id: id)?.state, .pending)
        XCTAssertEqual(app.deliveryOutbox.item(id: id)?.attempts, 1)
    }

    func testUnavailableFirstCalendarListIsUnknownAndRetries() async throws {
        app.googleCalendarEnabled = true
        app.hasResolvedCalendarConnection = false
        StubURLProtocol.script = { _ in throw URLError(.notConnectedToInternet) }
        await app.refreshGoogleCalendarStatus()
        XCTAssertFalse(app.hasResolvedCalendarConnection, "no list response is not proof of disconnection")
    }

    func testSameAccountCredentialRepairKeepsNotesButAccountDepartureClearsThem() throws {
        let event = try event()
        app.applyAccountConnections(list("x", revision: 1), provider: .google)
        app.updatePrepNotes("Account notes", for: event)
        app.integrationCredentialGeneration = -1
        app.reconcileIntegrationIdentity()
        XCTAssertEqual(app.prepNotes(for: event), "Account notes")
        app.clientAuthManager.clearLocal()
        app.reconcileIntegrationIdentity()
        XCTAssertEqual(app.prepNotes(for: event), "")
        XCTAssertNil(UserDefaults.standard.data(forKey: "calendarPrepNotes.v1"))
    }

    func testFirstOwnedListFencesEarlierLegacyScopeWithoutDeletingNotes() throws {
        app.accountDataPolicyRefusal = nil
        UserDefaults.standard.removeObject(forKey: "integrations.accountOwnershipObserved")
        let scope = try app.integrationScope(.google)
        let event = try event()
        app.updatePrepNotes("Legacy preparation", for: event)
        app.applyAccountConnections(list("x", revision: 1), provider: .google)
        XCTAssertFalse(scope.isCurrent())
        XCTAssertEqual(app.prepNotes(for: event), "Legacy preparation")
    }

    func testOfflineStagingUsesLastIdentityButDispatchStillNeedsFreshList() throws {
        app.applyAccountConnections(list("x", revision: 1), provider: .attio)
        app.accountConnectionStates = [:] // Relaunch: durable identity survives, freshness does not.
        XCTAssertEqual(app.integrationDestination(.attio), .init(accountID: "acct_test", connectionID: "x"))
        XCTAssertThrowsError(try app.integrationScope(.attio, destination: app.integrationDestination(.attio)))
        app.applyAccountConnections(list("y", revision: 2), provider: .attio)
        XCTAssertThrowsError(try app.integrationScope(.attio, destination: .init(accountID: "acct_test", connectionID: "x")))
    }

    func testColdCRMWithConfirmedDestinationReachesSavedMeeting() async throws {
        let container = try TestSupport.makeInMemoryContainer()
        app.modelContext = container.mainContext
        let meeting = Meeting(title: "No external guest", endTime: Date())
        container.mainContext.insert(meeting); try container.mainContext.save()
        StubURLProtocol.script = { _ in StubURLProtocol.json(200,
            #"{"account_owned":true,"connections":[{"id":"x","label":"Workspace","revision":1}],"selected_connection_id":"x","routing_revision":1}"#) }
        let id = UUID()
        XCTAssertTrue(app.deliveryOutbox.stageCRM(.attio, meetingID: meeting.id, id: id,
            integration: .init(accountID: "acct_test", connectionID: "x")))
        app.accountDataPolicyRefusal = nil
        UserDefaults.standard.removeObject(forKey: "integrations.accountOwnershipObserved")
        XCTAssertFalse(app.accountConnectionsEnabled, "simulate before the store latch loads")
        XCTAssertTrue(app.deliveryOutbox.releaseCRM(id: id))
        await app.deliveryOutbox.processDue()
        XCTAssertEqual(app.deliveryOutbox.item(id: id)?.state, .skipped)
        XCTAssertEqual(app.deliveryOutbox.item(id: id)?.lastError, "no external attendees")
        XCTAssertEqual(StubURLProtocol.requests.count, 1, "load the account route before inspecting/sending the meeting")
        XCTAssertTrue(StubURLProtocol.lastRequest?.url?.path.hasSuffix("/integrations/attio") == true)
    }

    func testLegacyDisconnectKeepsPreparationNotes() async throws {
        app.accountDataPolicyRefusal = nil
        UserDefaults.standard.removeObject(forKey: "integrations.accountOwnershipObserved")
        app.googleCalendarEnabled = true; app.isGoogleCalendarConnected = true
        let event = try event()
        app.updatePrepNotes("Retain legacy notes", for: event)
        StubURLProtocol.script = { _ in StubURLProtocol.json(401, #"{"error":"google_not_connected"}"#) }
        await app.fetchUpcomingEvents()
        XCTAssertFalse(app.isGoogleCalendarConnected)
        XCTAssertEqual(app.prepNotes(for: event), "Retain legacy notes")
    }

    func testFailedSelectionThenRefreshRestoresCalendarAndNotes() async throws {
        app.googleCalendarEnabled = true
        app.autoStartFromCalendar = true
        app.applyAccountConnections(list("x", revision: 1), provider: .google)
        let event = try event()
        app.updatePrepNotes("Keep until a real change", for: event)
        StubURLProtocol.script = { _ in throw URLError(.notConnectedToInternet) }
        await app.changeAccountConnection(.google, id: nil)
        XCTAssertEqual(app.prepNotes(for: event), "Keep until a real change")
        StubURLProtocol.script = { request in
            if request.url?.path.hasSuffix("/integrations/google") == true { return StubURLProtocol.json(200,
                #"{"account_owned":true,"connections":[{"id":"x","label":"Calendar","revision":1}],"selected_connection_id":"x","routing_revision":1}"#) }
            return StubURLProtocol.json(200, request.url?.path.hasSuffix("/status") == true ? #"{"connected":true}"# : #"{"events":[]}"#)
        }
        await app.refreshAccountConnections(.google)
        XCTAssertTrue(app.isGoogleCalendarConnected)
        XCTAssertEqual(app.prepNotes(for: event), "Keep until a real change")
        XCTAssertTrue(app.calendarRefreshTimer?.isValid == true)
        XCTAssertTrue(app.autoStartCheckTimer?.isValid == true)
        let refresh = app.calendarRefreshTimer, monitor = app.autoStartCheckTimer
        await app.refreshGoogleCalendarStatus(checkConnections: false)
        XCTAssertTrue(app.calendarRefreshTimer === refresh, "ordinary status reads keep the current timer")
        XCTAssertTrue(app.autoStartCheckTimer === monitor)
    }

    func testAccountFalseAndRoutingMarkersNeverAuthorizeDispatch() throws {
        XCTAssertFalse(app.applyAccountConnections(.init(accountOwned: false, connections: [], selectedID: nil, routingRevision: nil), provider: .attio))
        XCTAssertThrowsError(try app.integrationScope(.attio))
        XCTAssertNotNil(app.accountConnectionStates[.attio]?.error)
        for marker in ["none", "legacy"] {
            app.applyAccountConnections(list(marker, revision: 1), provider: .attio)
            XCTAssertThrowsError(try app.integrationScope(.attio))
            XCTAssertNil(app.integrationDestination(.attio))
        }
    }

    func testBlockedMeetingStoreDoesNotActivateLegacyConnections() throws {
        app.accountDataPolicyRefusal = nil
        UserDefaults.standard.removeObject(forKey: "integrations.accountOwnershipObserved")
        let container = try TestSupport.makeInMemoryContainer()
        container.mainContext.insert(MeetingOwnershipState()); container.mainContext.insert(MeetingOwnershipState())
        try container.mainContext.save()
        app.modelContext = container.mainContext
        app.configureMeetingOwnership()
        XCTAssertTrue(app.meetingOwnership.blocked)
        XCTAssertFalse(app.accountConnectionsEnabled)
    }

    func testSelectionInvalidatesScopeWithoutEnablingAutomationAndRejectsOldRevision() throws {
        let preferences = (app.googleCalendarEnabled, app.autoAttioSync, app.autoTwentySync)
        app.applyAccountConnections(list("x", revision: 1), provider: .attio)
        let scope = try app.integrationScope(.attio)
        XCTAssertTrue(scope.isCurrent())
        app.applyAccountConnections(list("y", revision: 2), provider: .attio)
        XCTAssertFalse(scope.isCurrent())
        XCTAssertThrowsError(try app.integrationScope(.attio, destination: .init(accountID: "acct_test", connectionID: "x")))
        app.applyAccountConnections(list("x", revision: 1), provider: .attio)
        XCTAssertEqual(app.accountConnectionStates[.attio]?.list?.selectedID, "y")
        XCTAssertEqual(app.googleCalendarEnabled, preferences.0)
        XCTAssertEqual(app.autoAttioSync, preferences.1)
        XCTAssertEqual(app.autoTwentySync, preferences.2)
    }

    func testUncertainStopClearsUsableRouteAndShowsRetry() async throws {
        app.applyAccountConnections(list("x", revision: 1), provider: .attio)
        StubURLProtocol.script = { _ in throw URLError(.timedOut) }
        await app.changeAccountConnection(.attio, id: nil)
        XCTAssertNil(app.accountConnectionStates[.attio]?.list)
        XCTAssertNotNil(app.accountConnectionStates[.attio]?.error)
        XCTAssertThrowsError(try app.integrationScope(.attio))
    }

    func testHeldListCannotRestoreRouteAfterAccountChange() async throws {
        StubURLProtocol.script = { _ in StubURLProtocol.json(200,
            #"{"account_owned":true,"connections":[{"id":"x","label":"Old account","revision":1}],"selected_connection_id":"x","routing_revision":1}"#) }
        let gate = StubURLProtocol.ResponseGate(); StubURLProtocol.context.gate = gate
        let task = Task { await app.refreshAccountConnections(.attio) }
        try await TestSupport.waitUntil { !StubURLProtocol.requests.isEmpty }
        app.clientAuthManager.clearLocal()
        app.reconcileIntegrationIdentity()
        gate.release(); await task.value
        XCTAssertNil(app.accountConnectionStates[.attio])
    }

    func testOldCalendarFailureCannotClearNewConnection() async throws {
        let enabled = app.googleCalendarEnabled
        defer { app.googleCalendarEnabled = enabled }
        app.googleCalendarEnabled = true
        app.applyAccountConnections(list("x", revision: 1), provider: .google)
        app.isGoogleCalendarConnected = true
        StubURLProtocol.script = { _ in StubURLProtocol.json(409, #"{"error":"connection_changed"}"#) }
        let gate = StubURLProtocol.ResponseGate(); StubURLProtocol.context.gate = gate
        let task = Task { await app.fetchUpcomingEvents() }
        try await TestSupport.waitUntil { !StubURLProtocol.requests.isEmpty }
        app.applyAccountConnections(list("y", revision: 2), provider: .google)
        app.isGoogleCalendarConnected = true
        gate.release(); await task.value
        XCTAssertTrue(app.isGoogleCalendarConnected)
        XCTAssertEqual(app.accountConnectionStates[.google]?.list?.selectedID, "y")
    }

    func testExplicitNoneCannotFallThroughToAnAvailableConnection() {
        app.applyAccountConnections(list(nil, revision: 3), provider: .google)
        XCTAssertThrowsError(try app.integrationScope(.google))
        XCTAssertNil(app.integrationDestination(.google))
    }
}

private final class LockedIntegrationCredentialStore: ClientAuthCredentialStore, @unchecked Sendable {
    var lastLoadDiagnostic: ClientAuthStoreDiagnostic? { .unreadable(status: -25308) }
    func load() -> ClientAuthCredentials? { nil }
    func save(_ credentials: ClientAuthCredentials) -> Bool { false }
    func clear() {}
}
