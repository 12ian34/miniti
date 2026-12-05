import Foundation

/// Communicates with the Miniti backend for managed mode.
/// Handles usage checking, session management (Deepgram grant JWTs), and insights proxy.
final class MinitiAPIService: @unchecked Sendable {

    // MARK: - Transport

    private let session: URLSession
    private let auth: ClientAuthManager

    /// Production uses the shared session and the app's enrolled auth manager. Tests inject a
    /// `URLProtocol`-backed session and an in-memory manager so every failure class (timeout,
    /// offline, 4xx, 5xx, malformed body, token refresh) runs without the network.
    init(session: URLSession = .shared, auth: ClientAuthManager = .shared) {
        self.session = session
        self.auth = auth
    }
    
    // MARK: - Configuration
    
    /// Backend base URL. Override in debug with MINITI_API_URL environment variable
    /// (e.g. set to http://localhost:3000/api for local dev).
    static let baseURL: String = {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["MINITI_API_URL"] {
            return override
        }
        #endif
        return "https://api.miniti.app/api"
    }()
    
    /// `X-Platform` value for this build.
    static let platformHeader: String = {
        #if os(iOS)
        return "ios"
        #else
        return "macos"
        #endif
    }()

    /// Build a URLRequest with the identity headers. Authorization (device-bound bearer
    /// token + request proof) is attached by `send(_:)`; nothing secret is embedded here.
    func makeRequest(
        path: String,
        method: String = "GET",
        deviceId: String,
        body: [String: Any]? = nil,
        timeoutInterval: TimeInterval? = nil
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(Self.baseURL)\(path)")!)
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        request.httpMethod = method
        request.setValue(deviceId, forHTTPHeaderField: "X-Device-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown", forHTTPHeaderField: "X-App-Version")
        request.setValue(Self.platformHeader, forHTTPHeaderField: "X-Platform")
        request.setValue("managed", forHTTPHeaderField: "X-App-Mode")
        
        if let body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    /// Send a request with device-bound authorization: bearer token plus a request proof on
    /// writes, one silent retry after an expired token, and local sign-out when the server
    /// says this installation was revoked. `requiresAuth: false` lets public metadata
    /// (`/version`) go out without an account.
    ///
    /// A failure while signing the request in (refreshing the token, using the device key)
    /// is thrown as `ServiceError.serverError`, as every caller has always seen it. Cloud
    /// calls pass `preservingSignInCause` and get a `SignInFailure` with the cause instead,
    /// so sync can say what happened (3.10.0 SE1, E-7).
    ///
    /// `mayDispatch` is asked immediately before each time the request leaves the device,
    /// including the repeat after a token refresh. Signing in can take a while, and a
    /// permission the request depends on may have been withdrawn in the meantime; when it
    /// answers false nothing is sent and the call ends as cancelled.
    func send(_ original: URLRequest, requiresAuth: Bool = true, expectedOwner: (account: String, generation: Int)? = nil,
              preservingSignInCause: Bool = false,
              mayDispatch: (@MainActor @Sendable () -> Bool)? = nil) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        var correlated = original
        let providerRequest = original.url?.path.range(of: "/(google|attio|twenty|integrations)/", options: .regularExpression) != nil
        let integration = providerRequest ? IntegrationRequestScope.current : nil
        let integrationOwner = providerRequest ? auth.status.accountID : nil
        let integrationGeneration = providerRequest ? auth.credentialGeneration : nil
        if let integration {
            guard await integration.isCurrent() else { throw ServiceError.apiError(code: "connection_changed", message: "Your connection changed. Review it before sending again.", status: 409) }
            correlated.setValue(integration.connectionID, forHTTPHeaderField: "X-Connection-ID")
        }
        let boundOwner = expectedOwner ?? integration.map { (account: $0.accountID, generation: $0.credentialGeneration) }
            ?? integrationOwner.map { (account: $0, generation: integrationGeneration!) }
        let dispatchCheck: (@MainActor @Sendable () -> Bool)? = integration.map { scope in
            { @MainActor @Sendable in scope.isCurrent() && (mayDispatch?() ?? true) }
        } ?? mayDispatch
        let context = AIRequestDiagnostics.current
        var correlation: UUID?
        if original.url?.path.hasSuffix("/insights") == true, let context,
           let data = original.httpBody, let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let mode = body["mode"] as? String, RecordingReportingContract.valid("task_mode", mode) {
            let id = context.start(mode: mode)
            correlation = id
            correlated.setValue(id.uuidString.lowercased(), forHTTPHeaderField: "X-Client-Request-ID")
        }
        let result: (Data, URLResponse)
        do {
            result = try await sendAuthorized(correlated, requiresAuth: requiresAuth, expectedOwner: boundOwner, mayDispatch: dispatchCheck)
        } catch let failure as SignInFailure {
            if preservingSignInCause { throw failure }
            throw ServiceError.serverError(failure.error.localizedDescription)
        }
        if providerRequest {
            guard auth.status.accountID == integrationOwner, auth.credentialGeneration == integrationGeneration else { throw ServiceError.notEnrolled }
            if let integration, !(await integration.isCurrent()) { throw ServiceError.apiError(code: "connection_changed", message: "Your connection changed. The last send may have completed; check the destination before retrying.", status: 409) }
        }
        if let correlation { context?.received(status: (result.1 as? HTTPURLResponse)?.statusCode, requestID: correlation) }
        return result
    }

    /// Why a request could not be signed in. Internal to `send`; see `preservingSignInCause`.
    struct SignInFailure: Error {
        enum Cause: Equatable {
            /// The refresh request did not reach the server.
            case transport
            case rateLimited
            /// The device key is locked or denied for now, as on a Mac that has just woken.
            case keyNotUsableNow
            /// The device key can never sign again; the user must sign in again.
            case keyUnusable
            /// The server failed while refreshing.
            case server
            case other
        }
        let error: ClientAuthError
        var cause: Cause {
            switch error {
            case .network: return .transport
            case .rateLimited: return .rateLimited
            case .keyUnavailable: return .keyNotUsableNow
            case .keyUnusable: return .keyUnusable
            case .unavailable: return .server
            case .server(_, let status): return status >= 500 ? .server : .other
            default: return .other
            }
        }
        init(_ error: ClientAuthError) { self.error = error }
    }

    private func sendAuthorized(_ original: URLRequest, requiresAuth: Bool, expectedOwner: (account: String, generation: Int)?,
                                mayDispatch: (@MainActor @Sendable () -> Bool)? = nil) async throws -> (Data, URLResponse) {
        if let expectedOwner {
            guard auth.status.accountID == expectedOwner.account,
                  auth.credentialGeneration == expectedOwner.generation else { throw ServiceError.notEnrolled }
        }
        var request = original
        // The generation of the credential that actually signed this request, handed back by
        // `authorize` (never re-read here). A retry and a revocation answer belong to it alone:
        // after a sign-out or a switch, neither may touch the credential enrolled since
        // (review 2026-10-27).
        var generation = 0
        if auth.isEnrolled {
            do {
                generation = try await auth.authorize(&request)
            } catch ClientAuthError.revoked {
                throw ServiceError.authRevoked
            } catch let error as ClientAuthError {
                throw SignInFailure(error)
            }
        } else if requiresAuth {
            if auth.credentialState == .keyUnusable { throw SignInFailure(.keyUnusable) }
            throw ServiceError.notEnrolled
        }

        if let expectedOwner {
            guard generation == expectedOwner.generation,
                  auth.status.accountID == expectedOwner.account else { throw ServiceError.notEnrolled }
        }
        let (data, response) = try await GatedDispatch.data(for: request, session: session, mayDispatch: mayDispatch)
        guard let http = response as? HTTPURLResponse, http.statusCode == 401, auth.isEnrolled else {
            return (data, response)
        }
        let code = (try? Self.decoder.decode(APIError.self, from: data))?.error ?? ""
        switch code {
        case "token_expired", "invalid_token":
            guard auth.credentialGeneration == generation else { throw ServiceError.notEnrolled }
            var retry = original
            do {
                _ = try await auth.forceRefresh()
                // The retry must sign under the same credential as the request it repeats.
                let retried = try await auth.authorize(&retry)
                guard retried == generation else { throw ServiceError.notEnrolled }
            } catch ClientAuthError.revoked {
                throw ServiceError.authRevoked
            } catch let error as ClientAuthError {
                throw SignInFailure(error)
            }
            return try await GatedDispatch.data(for: retry, session: session, mayDispatch: mayDispatch)
        case "installation_revoked", "device_auth_required":
            guard auth.clearLocal(reason: "revoke", ifGeneration: generation) else { throw ServiceError.notEnrolled }
            throw ServiceError.authRevoked
        default:
            return (data, response)
        }
    }
    
    // MARK: - Response Types
    
    struct UsageInfo: Decodable {
        let minutesUsed: Double
        let minutesLimit: Double
        let resetsAt: Date
        let tier: String
        let subscriptionStatus: String?
        /// Docs lookups consumed this period, metered server-side on the same rail
        /// as minutes. Nil until the backend reports it (older deployments).
        let docsLookupsUsed: Int?
        /// Monthly docs-lookup allowance. Nil = backend hasn't reported a cap yet.
        let docsLookupsLimit: Int?
        /// True when this device is Pro because another device on its account holds
        /// the subscription (2.8.0 backend). Absent from older backends = false.
        let entitlementViaAccount: Bool
        /// The account's cloud switch (3.3.0): nil until any device on the account set it, or
        /// from an older backend. `cloudVersion` grows on every change and is what a device
        /// compares with the version it last applied (`AppState.cloudAccountFlagAction`).
        let cloudEnabled: Bool?
        let cloudVersion: Int?
        /// Complimentary Pro (3.10.0): the backend says miniti's own grant is what makes this
        /// device Pro (`entitlement_source: "comp"`). False for a subscription, for Pro from
        /// another device, for free, and from older backends.
        let entitlementIsComp: Bool
        /// When that grant ends (`comp_until`). Nil when the date was missing or unreadable;
        /// the source above still stands, so a comp never looks like a subscription.
        let compUntil: Date?
        /// Account ownership (3.11.0): sent only once Pro and minutes belong to the account.
        /// Nil when absent or unreadable, which keeps the 3.10.0 account-change wording; 1 is
        /// the ownership this version knows; any other number needs a newer app
        /// (`AccountOwnership`).
        let accountOwns: Int?
        let dataOwnershipPolicy: Int?
        let meetingOwnership: DataOwnershipCapability?
        let integrationOwnership: DataOwnershipCapability?
        let ownershipStatusUnavailable: Bool
        /// New backend output-language and multilingual reporting contract; absent stays unavailable.
        let transcriptionLanguagePolicy: Int?
        /// Display-only explanation for a free Mac on an account with active App Store Pro.
        let appStoreSubscriptionIOSOnly: Bool

        enum CodingKeys: String, CodingKey {
            case accountOwns = "account_owns"
            case dataOwnershipPolicy = "data_ownership_policy"
            case meetingOwnership = "meeting_ownership"
            case integrationOwnership = "integration_ownership"
            case ownershipStatusUnavailable = "ownership_status_unavailable"
            case transcriptionLanguagePolicy = "transcription_language_policy"
            case appStoreSubscriptionIOSOnly = "app_store_subscription_ios_only"
            case entitlementViaAccount = "entitlement_via_account"
            case entitlementSource = "entitlement_source"
            case compUntil = "comp_until"
            case cloudEnabled = "cloud_enabled"
            case cloudVersion = "cloud_version"
            case cloudEnabledCamel = "cloudEnabled"
            case cloudVersionCamel = "cloudVersion"
            case minutesUsed = "minutes_used"
            case minutesLimit = "minutes_limit"
            case resetsAt = "resets_at"
            case tier
            case subscriptionStatus = "subscription_status"
            case docsLookupsUsed = "docs_lookups_used"
            case docsLookupsLimit = "docs_lookups_limit"
            case minutesUsedCamel = "minutesUsed"
            case minutesLimitCamel = "minutesLimit"
            case resetsAtCamel = "resetsAt"
            case subscriptionStatusCamel = "subscriptionStatus"
            case docsLookupsUsedCamel = "docsLookupsUsed"
            case docsLookupsLimitCamel = "docsLookupsLimit"
        }
        
        /// Custom decoder: Vercel KV (Redis) may return numbers as strings.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            tier = (try? container.decode(String.self, forKey: .tier)) ?? "free"
            resetsAt =
                (try? container.decode(Date.self, forKey: .resetsAt)) ??
                (try? container.decode(Date.self, forKey: .resetsAtCamel)) ??
                MinitiAPIService.fallbackResetDate()
            subscriptionStatus =
                (try? container.decodeIfPresent(String.self, forKey: .subscriptionStatus)) ??
                (try? container.decodeIfPresent(String.self, forKey: .subscriptionStatusCamel))
            if let val = try? container.decode(Double.self, forKey: .minutesUsed) {
                minutesUsed = val
            } else if let val = try? container.decode(Double.self, forKey: .minutesUsedCamel) {
                minutesUsed = val
            } else {
                let str =
                    (try? container.decode(String.self, forKey: .minutesUsed)) ??
                    (try? container.decode(String.self, forKey: .minutesUsedCamel))
                minutesUsed = str.flatMap(Double.init) ?? 0
            }
            if let val = try? container.decode(Double.self, forKey: .minutesLimit) {
                minutesLimit = val
            } else if let val = try? container.decode(Double.self, forKey: .minutesLimitCamel) {
                minutesLimit = val
            } else {
                let str =
                    (try? container.decode(String.self, forKey: .minutesLimit)) ??
                    (try? container.decode(String.self, forKey: .minutesLimitCamel))
                minutesLimit = str.flatMap(Double.init) ?? 500
            }
            docsLookupsUsed = MinitiAPIService.decodeOptionalInt(container, .docsLookupsUsed, .docsLookupsUsedCamel)
            docsLookupsLimit = MinitiAPIService.decodeOptionalInt(container, .docsLookupsLimit, .docsLookupsLimitCamel)
            entitlementViaAccount = (try? container.decodeIfPresent(Bool.self, forKey: .entitlementViaAccount)) ?? false
            cloudEnabled = ((try? container.decodeIfPresent(Bool.self, forKey: .cloudEnabled)) ?? nil)
                ?? ((try? container.decodeIfPresent(Bool.self, forKey: .cloudEnabledCamel)) ?? nil)
            cloudVersion = MinitiAPIService.decodeOptionalInt(container, .cloudVersion, .cloudVersionCamel)
            let source = (try? container.decodeIfPresent(String.self, forKey: .entitlementSource)) ?? nil
            entitlementIsComp = source == "comp"
            compUntil = entitlementIsComp ? ((try? container.decodeIfPresent(Date.self, forKey: .compUntil)) ?? nil) : nil
            accountOwns = MinitiAPIService.decodeTolerantWholeNumber(container, .accountOwns)
            dataOwnershipPolicy = MinitiAPIService.decodeTolerantWholeNumber(container, .dataOwnershipPolicy)
            meetingOwnership = try? container.decodeIfPresent(DataOwnershipCapability.self, forKey: .meetingOwnership)
            integrationOwnership = try? container.decodeIfPresent(DataOwnershipCapability.self, forKey: .integrationOwnership)
            ownershipStatusUnavailable = (try? container.decode(Bool.self, forKey: .ownershipStatusUnavailable)) ?? false
            transcriptionLanguagePolicy = MinitiAPIService.decodeTolerantWholeNumber(container, .transcriptionLanguagePolicy)
            appStoreSubscriptionIOSOnly = (try? container.decode(Bool.self, forKey: .appStoreSubscriptionIOSOnly)) ?? false
        }

        var isPro: Bool { tier == "pro" }
        /// Pro that comes from another device on the same account: nothing to manage here.
        var isProViaAccount: Bool { isPro && entitlementViaAccount }
        /// Complimentary Pro while it is what makes this device Pro. There is no subscription
        /// behind it, so there is nothing to manage and nothing to pay.
        var compPro: CompProStatus? {
            isPro && !entitlementViaAccount && entitlementIsComp ? CompProStatus(until: compUntil) : nil
        }

        /// Remaining docs lookups this period, or nil if the backend hasn't
        /// reported a cap (in which case the client shouldn't gate on it).
        var docsLookupsRemaining: Int? {
            guard let limit = docsLookupsLimit else { return nil }
            return max(0, limit - (docsLookupsUsed ?? 0))
        }
        
        var minutesRemaining: Double {
            max(0, minutesLimit - minutesUsed)
        }
        
        var isLimitReached: Bool {
            minutesUsed >= minutesLimit
        }
        
        var usagePercentage: Double {
            minutesLimit > 0 ? min(1.0, minutesUsed / minutesLimit) : 0
        }
        
        var formattedRemaining: String {
            let remaining = minutesRemaining
            let rounded = Int(remaining.rounded())
            if rounded >= 60 {
                let hours = rounded / 60
                let mins = rounded % 60
                return "\(hours)h \(mins)m"
            }
            return "\(rounded)m"
        }
    }
    
    struct SessionResponse: Decodable {
        /// Canonical Deepgram JWT from `/api/session`.
        let accessToken: String
        /// Always `"Bearer"` for managed grant tokens.
        let tokenType: String
        /// Lifetime in seconds when provided by the API (max 3600).
        let expiresIn: Int?
        let expiresAt: Date
        let sessionId: String
        let accountingVersion: Int?
        let sessionStartedAt: Date?
        
        /// Deprecated alias for `accessToken` (older clients / transitional responses).
        var tempApiKey: String { accessToken }
        
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case accessTokenCamel = "accessToken"
            case tempApiKey = "temp_api_key"
            case tempApiKeyCamel = "tempApiKey"
            case tokenType = "token_type"
            case tokenTypeCamel = "tokenType"
            case expiresIn = "expires_in"
            case expiresInCamel = "expiresIn"
            case expiresAt = "expires_at"
            case expiresAtCamel = "expiresAt"
            case sessionId = "session_id"
            case sessionIdCamel = "sessionId"
            case accountingVersion = "accounting_version"
            case sessionStartedAt = "session_started_at"
        }
        
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            accountingVersion = try container.decodeIfPresent(Int.self, forKey: .accountingVersion)
            sessionStartedAt = try container.decodeIfPresent(Date.self, forKey: .sessionStartedAt)
            
            // Prefer access_token; fall back to deprecated temp_api_key during cutover.
            let token =
                (try? container.decode(String.self, forKey: .accessToken)) ??
                (try? container.decode(String.self, forKey: .accessTokenCamel)) ??
                (try? container.decode(String.self, forKey: .tempApiKey)) ??
                (try? container.decode(String.self, forKey: .tempApiKeyCamel)) ??
                ""
            
            tokenType =
                (try? container.decode(String.self, forKey: .tokenType)) ??
                (try? container.decode(String.self, forKey: .tokenTypeCamel)) ??
                "Bearer"
            
            if let value = try? container.decode(Int.self, forKey: .expiresIn) {
                expiresIn = value
            } else if let value = try? container.decode(Int.self, forKey: .expiresInCamel) {
                expiresIn = value
            } else if let string =
                        (try? container.decode(String.self, forKey: .expiresIn)) ??
                        (try? container.decode(String.self, forKey: .expiresInCamel)),
                      let value = Int(string) {
                expiresIn = value
            } else {
                expiresIn = nil
            }
            
            // expires_at is authoritative; otherwise derive from expires_in. No long default TTL.
            if let date =
                (try? container.decode(Date.self, forKey: .expiresAt)) ??
                (try? container.decode(Date.self, forKey: .expiresAtCamel)) {
                expiresAt = date
            } else if let expiresIn, expiresIn > 0 {
                expiresAt = Date().addingTimeInterval(TimeInterval(expiresIn))
            } else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: container.codingPath, debugDescription: "Missing session expiry (expires_at / expires_in)")
                )
            }
            
            sessionId =
                (try? container.decode(String.self, forKey: .sessionId)) ??
                (try? container.decode(String.self, forKey: .sessionIdCamel)) ??
                {
                    if let intValue = try? container.decode(Int.self, forKey: .sessionId) {
                        return String(intValue)
                    }
                    if let intValue = try? container.decode(Int.self, forKey: .sessionIdCamel) {
                        return String(intValue)
                    }
                    return ""
                }()
            
            if token.isEmpty || sessionId.isEmpty {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: container.codingPath, debugDescription: "Missing session token fields")
                )
            }
            accessToken = token
        }
    }
    
    struct EndSessionResponse: Decodable {
        let minutesUsed: Double
        let minutesRemaining: Double
        let sessionFinalized: Bool?
        let idempotentReplay: Bool?
        
        enum CodingKeys: String, CodingKey {
            case minutesUsed = "minutes_used"
            case minutesRemaining = "minutes_remaining"
            case sessionFinalized = "session_finalized"
            case idempotentReplay = "idempotent_replay"
            case minutesUsedCamel = "minutesUsed"
            case minutesRemainingCamel = "minutesRemaining"
            case sessionFinalizedCamel = "sessionFinalized"
            case idempotentReplayCamel = "idempotentReplay"
        }
        
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let val = try? container.decode(Double.self, forKey: .minutesUsed) {
                minutesUsed = val
            } else if let val = try? container.decode(Double.self, forKey: .minutesUsedCamel) {
                minutesUsed = val
            } else {
                let str =
                    (try? container.decode(String.self, forKey: .minutesUsed)) ??
                    (try? container.decode(String.self, forKey: .minutesUsedCamel))
                minutesUsed = str.flatMap(Double.init) ?? 0
            }
            
            if let val = try? container.decode(Double.self, forKey: .minutesRemaining) {
                minutesRemaining = val
            } else if let val = try? container.decode(Double.self, forKey: .minutesRemainingCamel) {
                minutesRemaining = val
            } else {
                let str =
                    (try? container.decode(String.self, forKey: .minutesRemaining)) ??
                    (try? container.decode(String.self, forKey: .minutesRemainingCamel))
                minutesRemaining = str.flatMap(Double.init) ?? 0
            }
            
            sessionFinalized =
                (try? container.decodeIfPresent(Bool.self, forKey: .sessionFinalized)) ??
                (try? container.decodeIfPresent(Bool.self, forKey: .sessionFinalizedCamel))
            idempotentReplay =
                (try? container.decodeIfPresent(Bool.self, forKey: .idempotentReplay)) ??
                (try? container.decodeIfPresent(Bool.self, forKey: .idempotentReplayCamel))
        }
    }
    
    struct APIError: Decodable {
        let error: String
        let message: String?
        let minutesUsed: Double?
        let limit: Double?
        let resetsAt: Date?
        
        enum CodingKeys: String, CodingKey {
            case error, message
            case minutesUsed = "minutes_used"
            case limit
            case resetsAt = "resets_at"
            case minutesUsedCamel = "minutesUsed"
            case resetsAtCamel = "resetsAt"
        }
        
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            error = (try? container.decode(String.self, forKey: .error)) ?? "unknown_error"
            message = try? container.decodeIfPresent(String.self, forKey: .message)
            
            if let val = try? container.decode(Double.self, forKey: .minutesUsed) {
                minutesUsed = val
            } else if let val = try? container.decode(Double.self, forKey: .minutesUsedCamel) {
                minutesUsed = val
            } else {
                let str =
                    (try? container.decode(String.self, forKey: .minutesUsed)) ??
                    (try? container.decode(String.self, forKey: .minutesUsedCamel))
                minutesUsed = str.flatMap(Double.init)
            }
            
            if let val = try? container.decode(Double.self, forKey: .limit) {
                limit = val
            } else {
                let str = try? container.decode(String.self, forKey: .limit)
                limit = str.flatMap(Double.init)
            }
            
            resetsAt =
                (try? container.decode(Date.self, forKey: .resetsAt)) ??
                (try? container.decode(Date.self, forKey: .resetsAtCamel))
        }
    }

    struct IncrementalInsightsRollingState: Sendable {
        struct QuestionState: Sendable {
            let question: String
            let type: String
            let context: String
            let priority: String?

            var dictionary: [String: Any] {
                var result: [String: Any] = [
                    "question": question,
                    "type": type,
                    "context": context
                ]
                if let priority, !priority.isEmpty {
                    result["priority"] = priority
                }
                return result
            }
        }

        let summary: String?
        let discussionFlow: [String]
        let actionItems: [String]
        let topics: [String]
        let suggestedTitle: String?
        let meddpicc: [String: String]?
        let questions: [QuestionState]?

        var dictionary: [String: Any] {
            var result: [String: Any] = [
                "summary": summary ?? "",
                "discussion_flow": discussionFlow,
                "action_items": actionItems,
                "topics": topics,
                "suggested_title": suggestedTitle ?? NSNull()
            ]
            if let meddpicc {
                let meddpiccKeys = [
                    "metrics",
                    "economic_buyer",
                    "decision_criteria",
                    "decision_process",
                    "paper_process",
                    "identified_pain",
                    "champion",
                    "competition"
                ]
                var meddpiccResult: [String: Any] = [:]
                for key in meddpiccKeys {
                    meddpiccResult[key] = meddpicc[key] ?? NSNull()
                }
                result["meddpicc"] = meddpiccResult
            }
            if let questions, !questions.isEmpty {
                result["questions"] = questions.map(\.dictionary)
            }
            return result
        }
    }

    struct IncrementalInsightsPayload: Sendable {
        let strategy: String
        let fullSegmentCount: Int
        let ackedSegmentCount: Int
        let deltaSegmentCount: Int
        let recentSegmentCount: Int
        let transcriptDelta: String
        let recentTranscript: String
        let rollingState: IncrementalInsightsRollingState

        var dictionary: [String: Any] {
            var result: [String: Any] = [
                "strategy": strategy,
                "full_segment_count": fullSegmentCount,
                "acked_segment_count": ackedSegmentCount,
                "delta_segment_count": deltaSegmentCount,
                "recent_segment_count": recentSegmentCount,
                "transcript_delta": transcriptDelta,
                "recent_transcript": recentTranscript
            ]
            let rollingStateDictionary = rollingState.dictionary
            if !rollingStateDictionary.isEmpty {
                result["rolling_state"] = rollingStateDictionary
            }
            return result
        }
    }

    struct ClientEventPayload: Codable {
        var id: UUID = UUID()
        enum EventCategory: String, Codable {
            case app
            case audio
            case deepgram
            case insights
        }

        enum EventLevel: String, Codable {
            case info
            case warning
            case error
        }

        let name: String
        let category: EventCategory
        let level: EventLevel
        let occurredAt: Date
        let diagnosticsSessionId: String
        let appMode: String
        let meetingId: String?
        let details: [String: String]?

        enum CodingKeys: String, CodingKey {
            case id = "event_id"
            case name
            case category
            case level
            case occurredAt = "occurred_at"
            case diagnosticsSessionId = "diagnostics_session_id"
            case appMode = "app_mode"
            case meetingId = "meeting_id"
            case details
        }

        init(name: String, category: EventCategory, level: EventLevel, occurredAt: Date,
             diagnosticsSessionId: String, appMode: String, meetingId: String?, details: [String: String]?) {
            self.name = name; self.category = category; self.level = level; self.occurredAt = occurredAt
            self.diagnosticsSessionId = name == "device_capabilities" ? "" : diagnosticsSessionId; self.appMode = appMode
            self.meetingId = name == "device_capabilities" ? nil : meetingId; self.details = details
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            name = try c.decode(String.self, forKey: .name)
            category = try c.decode(EventCategory.self, forKey: .category)
            level = try c.decode(EventLevel.self, forKey: .level)
            occurredAt = try c.decode(Date.self, forKey: .occurredAt)
            diagnosticsSessionId = try c.decode(String.self, forKey: .diagnosticsSessionId)
            appMode = try c.decode(String.self, forKey: .appMode)
            meetingId = try c.decodeIfPresent(String.self, forKey: .meetingId)
            details = try c.decodeIfPresent([String: String].self, forKey: .details)
        }
    }

    // MARK: - Google Calendar

    struct GoogleConnectStartResponse: Decodable {
        let authURL: String
        let callbackScheme: String

        enum CodingKeys: String, CodingKey {
            case authURL = "auth_url"
            case callbackScheme = "callback_scheme"
        }
    }

    struct GoogleStatusResponse: Decodable {
        let connected: Bool
        let email: String?
    }

    struct GoogleDisconnectResponse: Decodable {
        let disconnected: Bool
    }

    struct CalendarEvent: Decodable, Identifiable, Sendable {
        let id: String
        let title: String
        let start: String
        let end: String
        let isAllDay: Bool
        let status: String
        /// Google `eventType` (default, outOfOffice, focusTime, workingLocation,
        /// birthday). Nil from backends that predate the field.
        let eventType: String?
        /// Only present when fetched with `include_filtered=true`: why the backend's
        /// default filter would drop this event. Informational; the client applies
        /// its own `CalendarMeetingFilterPreferences`.
        let skipReason: String?
        let meetLink: String?
        let conferenceUrl: String?
        let attendees: [CalendarAttendee]
        let organizer: CalendarOrganizer?

        /// The person's own attendee entry declined this invitation.
        var isDeclinedBySelf: Bool {
            attendees.contains { $0.isSelf && $0.responseStatus == "declined" }
        }

        /// Why this event is not a meeting under `preferences`, or nil when it is one.
        /// Out-of-office, focus-time, working-location, and birthday events and titles
        /// that read as time blocks never drive reminders, auto-start, or the
        /// next-meeting handoff. The backend applies the same defaults for older
        /// clients; this runs on `include_filtered=true` responses so people can
        /// adjust the rules and preview them (Settings → Calendar → Meeting filters).
        func skipReason(under preferences: CalendarMeetingFilterPreferences) -> CalendarMeetingSkipReason? {
            if isAllDay { return preferences.skipAllDay ? .allDay : nil }
            if preferences.skipDeclined, isDeclinedBySelf { return .declined }
            if let eventType, let reason = CalendarMeetingSkipReason(eventType: eventType),
               preferences.skips(eventType: eventType) {
                return reason
            }
            if let prefix = preferences.matchingTitlePrefix(for: title) { return .title(prefix) }
            if preferences.skipWithoutGuestsOrLink, hasNoGuestsOrLink { return .noGuestsOrLink }
            return nil
        }

        /// A block the person made for themselves: no conference link, nobody else
        /// invited, and not an invitation from someone else (Google may hide the guest
        /// list, so another organizer is enough to keep it). "Kids pickup" is not a
        /// meeting and must never auto-start a recording (2026-09-25).
        var hasNoGuestsOrLink: Bool {
            guard joinURL == nil, externalAttendees.isEmpty else { return false }
            if let organizer, !organizer.isSelf { return false }
            return true
        }

        /// True under the default filters. Kept for the auto-start and handoff
        /// guards, which only ever see events that already passed the active filters.
        var isRecordableMeeting: Bool {
            skipReason(under: .defaults) == nil
        }

        // The wire format from `miniti-api` (`lib/google.ts`) is camelCase, the same
        // shape the Linux client reads. The snake_case keys are a fallback for the
        // screenshot fixture and older test data only. Decoding the wrong case
        // silently produced nil links, nil display names, and "needsAction" for
        // every attendee for months, because every field has a default.
        enum CodingKeys: String, CodingKey {
            case id, title, start, end, status, attendees, organizer
            case eventType
            case eventTypeSnake = "event_type"
            case skipReason
            case skipReasonSnake = "skip_reason"
            case isAllDay
            case isAllDaySnake = "is_all_day"
            case meetLink
            case meetLinkSnake = "meet_link"
            case conferenceUrl
            case conferenceUrlSnake = "conference_url"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            title = try c.decodeIfPresent(String.self, forKey: .title) ?? "Untitled"
            start = try c.decode(String.self, forKey: .start)
            end = try c.decode(String.self, forKey: .end)
            isAllDay = try c.decodeIfPresent(Bool.self, forKey: .isAllDay)
                ?? c.decodeIfPresent(Bool.self, forKey: .isAllDaySnake)
                ?? false
            status = try c.decodeIfPresent(String.self, forKey: .status) ?? "confirmed"
            eventType = try c.decodeIfPresent(String.self, forKey: .eventType)
                ?? c.decodeIfPresent(String.self, forKey: .eventTypeSnake)
            skipReason = try c.decodeIfPresent(String.self, forKey: .skipReason)
                ?? c.decodeIfPresent(String.self, forKey: .skipReasonSnake)
            meetLink = try c.decodeIfPresent(String.self, forKey: .meetLink)
                ?? c.decodeIfPresent(String.self, forKey: .meetLinkSnake)
            conferenceUrl = try c.decodeIfPresent(String.self, forKey: .conferenceUrl)
                ?? c.decodeIfPresent(String.self, forKey: .conferenceUrlSnake)
            attendees = (try? c.decodeIfPresent([CalendarAttendee].self, forKey: .attendees)) ?? []
            organizer = try c.decodeIfPresent(CalendarOrganizer.self, forKey: .organizer)
        }

        var startDate: Date? {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: start) ?? {
                let f2 = ISO8601DateFormatter()
                f2.formatOptions = [.withInternetDateTime]
                return f2.date(from: start)
            }()
        }

        var endDate: Date? {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: end) ?? {
                let f2 = ISO8601DateFormatter()
                f2.formatOptions = [.withInternetDateTime]
                return f2.date(from: end)
            }()
        }

        var externalAttendees: [CalendarAttendee] {
            attendees.filter { !$0.isSelf }
        }

        var attendeeDomains: Set<String> {
            Set(externalAttendees.map(\.domain).filter { !$0.isEmpty })
        }

        /// Prefer `conference_url`, then `meet_link`. Third-party calendar data is
        /// allowlisted to `https` only before any surface hands it to the system opener.
        var joinURL: URL? {
            for raw in [conferenceUrl, meetLink] {
                let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      let url = URL(string: trimmed),
                      url.scheme?.lowercased() == "https" else {
                    continue
                }
                return url
            }
            return nil
        }
    }

    struct CalendarAttendee: Decodable, Identifiable, Sendable {
        var id: String { email }
        let email: String
        let displayName: String?
        let responseStatus: String
        let organizer: Bool
        let isSelf: Bool
        let domain: String

        enum CodingKeys: String, CodingKey {
            case email, organizer, domain
            case displayName
            case displayNameSnake = "display_name"
            case responseStatus
            case responseStatusSnake = "response_status"
            case isSelf = "self"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            email = try c.decode(String.self, forKey: .email)
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
                ?? c.decodeIfPresent(String.self, forKey: .displayNameSnake)
            responseStatus = try c.decodeIfPresent(String.self, forKey: .responseStatus)
                ?? c.decodeIfPresent(String.self, forKey: .responseStatusSnake)
                ?? "needsAction"
            organizer = try c.decodeIfPresent(Bool.self, forKey: .organizer) ?? false
            isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
            let rawDomain = try c.decodeIfPresent(String.self, forKey: .domain)
            if let rawDomain, !rawDomain.isEmpty {
                domain = rawDomain
            } else {
                let parts = email.split(separator: "@")
                domain = parts.count == 2 ? String(parts[1]) : ""
            }
        }

        func toMeetingAttendee() -> MeetingAttendee {
            MeetingAttendee(
                email: email,
                displayName: displayName,
                domain: domain,
                responseStatus: responseStatus,
                isOrganizer: organizer,
                isSelf: isSelf
            )
        }
    }

    struct CalendarOrganizer: Decodable, Sendable {
        let email: String
        let displayName: String?
        let isSelf: Bool

        enum CodingKeys: String, CodingKey {
            case email
            case displayName
            case displayNameSnake = "display_name"
            case isSelf = "self"
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            email = try c.decode(String.self, forKey: .email)
            displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
                ?? c.decodeIfPresent(String.self, forKey: .displayNameSnake)
            isSelf = try c.decodeIfPresent(Bool.self, forKey: .isSelf) ?? false
        }
    }

    struct GoogleEventsResponse: Decodable {
        let events: [CalendarEvent]
    }

    /// Why a calendar event is skipped as "not a meeting". `title` carries the
    /// prefix that matched so the preview can say which rule fired.
    enum CalendarMeetingSkipReason: Equatable, Sendable {
        case allDay
        case declined
        case outOfOffice
        case focusTime
        case workingLocation
        case birthday
        case title(String)
        case noGuestsOrLink

        init?(eventType: String) {
            switch eventType {
            case "outOfOffice": self = .outOfOffice
            case "focusTime": self = .focusTime
            case "workingLocation": self = .workingLocation
            case "birthday": self = .birthday
            default: return nil
            }
        }

        /// Short lowercase label for the preview list.
        var label: String {
            switch self {
            case .allDay: return "all-day event"
            case .declined: return "you declined"
            case .outOfOffice: return "out of office"
            case .focusTime: return "focus time"
            case .workingLocation: return "working location"
            case .birthday: return "birthday"
            case .title(let prefix): return "title starts with “\(prefix)”"
            case .noGuestsOrLink: return "no guests or meeting link"
            }
        }
    }

    /// Which calendar events count as meetings. Stored in UserDefaults; the backend
    /// applies the same defaults for clients that cannot adjust them. Every rule is
    /// a toggle plus an editable list of title prefixes (case-insensitive, matched at
    /// the start of the title so "Prep for holiday campaign" is still a meeting).
    struct CalendarMeetingFilterPreferences: Codable, Equatable, Sendable {
        static let storageKey = "calendarMeetingFilters.v1"
        static let maxTitlePrefixes = 50
        static let defaultTitlePrefixes = [
            "ooo", "out of office", "out-of-office", "pto", "annual leave", "holiday",
            "vacation", "sick", "focus time", "focus block", "no meetings", "do not book", "dnb",
        ]

        var skipOutOfOffice = true
        var skipFocusTime = true
        var skipWorkingLocation = true
        var skipBirthdays = true
        var skipAllDay = true
        var skipDeclined = true
        /// Timed events with no conference link, no other guest, and no outside
        /// organizer are personal blocks, not meetings.
        var skipWithoutGuestsOrLink = true
        var titlePrefixes: [String] = defaultTitlePrefixes

        static let defaults = CalendarMeetingFilterPreferences()

        init() {}

        // Tolerant decoding: a rule added in a later version must not make an older
        // stored blob undecodable, which would silently reset the person's custom
        // prefixes to the defaults. Every field falls back to its default.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = CalendarMeetingFilterPreferences()
            skipOutOfOffice = try c.decodeIfPresent(Bool.self, forKey: .skipOutOfOffice) ?? d.skipOutOfOffice
            skipFocusTime = try c.decodeIfPresent(Bool.self, forKey: .skipFocusTime) ?? d.skipFocusTime
            skipWorkingLocation = try c.decodeIfPresent(Bool.self, forKey: .skipWorkingLocation) ?? d.skipWorkingLocation
            skipBirthdays = try c.decodeIfPresent(Bool.self, forKey: .skipBirthdays) ?? d.skipBirthdays
            skipAllDay = try c.decodeIfPresent(Bool.self, forKey: .skipAllDay) ?? d.skipAllDay
            skipDeclined = try c.decodeIfPresent(Bool.self, forKey: .skipDeclined) ?? d.skipDeclined
            skipWithoutGuestsOrLink = try c.decodeIfPresent(Bool.self, forKey: .skipWithoutGuestsOrLink) ?? d.skipWithoutGuestsOrLink
            titlePrefixes = try c.decodeIfPresent([String].self, forKey: .titlePrefixes) ?? d.titlePrefixes
        }

        enum CodingKeys: String, CodingKey {
            case skipOutOfOffice, skipFocusTime, skipWorkingLocation, skipBirthdays
            case skipAllDay, skipDeclined, skipWithoutGuestsOrLink, titlePrefixes
        }

        static func load(defaults: UserDefaults = .standard) -> CalendarMeetingFilterPreferences {
            guard let data = defaults.data(forKey: storageKey),
                  let decoded = try? JSONDecoder().decode(CalendarMeetingFilterPreferences.self, from: data) else {
                return .defaults
            }
            return decoded.normalized()
        }

        func save(defaults: UserDefaults = .standard) {
            let value = normalized()
            if value == .defaults {
                defaults.removeObject(forKey: Self.storageKey)
                return
            }
            guard let data = try? JSONEncoder().encode(value) else { return }
            defaults.set(data, forKey: Self.storageKey)
        }

        /// Trimmed, whitespace-collapsed, lowercased, deduplicated, capped prefixes.
        static func normalizedPrefixes(_ prefixes: [String]) -> [String] {
            var seen = Set<String>()
            var out: [String] = []
            for raw in prefixes {
                let cleaned = raw
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .lowercased()
                guard !cleaned.isEmpty, !seen.contains(cleaned) else { continue }
                seen.insert(cleaned)
                out.append(cleaned)
                if out.count >= maxTitlePrefixes { break }
            }
            return out
        }

        func normalized() -> CalendarMeetingFilterPreferences {
            var copy = self
            copy.titlePrefixes = Self.normalizedPrefixes(titlePrefixes)
            return copy
        }

        func skips(eventType: String) -> Bool {
            switch eventType {
            case "outOfOffice": return skipOutOfOffice
            case "focusTime": return skipFocusTime
            case "workingLocation": return skipWorkingLocation
            case "birthday": return skipBirthdays
            default: return false
            }
        }

        /// The configured prefix that starts `title` at a word boundary, if any.
        func matchingTitlePrefix(for title: String) -> String? {
            let normalizedTitle = title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .lowercased()
            guard !normalizedTitle.isEmpty else { return nil }
            for prefix in titlePrefixes where normalizedTitle.hasPrefix(prefix) {
                let end = normalizedTitle.index(normalizedTitle.startIndex, offsetBy: prefix.count)
                if end == normalizedTitle.endIndex { return prefix }
                let next = normalizedTitle[end]
                if !(next.isLetter || next.isNumber) { return prefix }
            }
            return nil
        }
    }

    // MARK: - Attio

    struct AttioConnectStartResponse: Decodable {
        let authURL: String
        let callbackScheme: String

        enum CodingKeys: String, CodingKey {
            case authURL = "auth_url"
            case callbackScheme = "callback_scheme"
        }
    }

    struct AttioStatusResponse: Decodable {
        let connected: Bool
        let accountLabel: String?

        enum CodingKeys: String, CodingKey {
            case connected
            case accountLabel = "account_label"
        }
    }

    struct AttioSearchRecord: Decodable, Identifiable {
        struct RecordID: Decodable {
            let workspaceID: String
            let objectID: String
            let recordID: String

            enum CodingKeys: String, CodingKey {
                case workspaceID = "workspace_id"
                case objectID = "object_id"
                case recordID = "record_id"
            }
        }

        let idPayload: RecordID
        let recordText: String
        let recordImage: String?
        let objectSlug: String
        let recordEmail: String?
        let recordDomain: String?
        let recordDetail: String?

        enum CodingKeys: String, CodingKey {
            case idPayload = "id"
            case recordText = "record_text"
            case recordImage = "record_image"
            case objectSlug = "object_slug"
            case recordEmail = "record_email"
            case recordDomain = "record_domain"
            case recordDetail = "record_detail"
        }

        var id: String { "\(objectSlug):\(idPayload.recordID)" }

        var secondaryIdentifier: String? {
            switch objectSlug.lowercased() {
            case "people":
                return recordEmail
            case "companies":
                return recordDomain
            default:
                return recordEmail ?? recordDomain
            }
        }

        var objectLabel: String {
            switch objectSlug.lowercased() {
            case "people": return "person"
            case "companies": return "company"
            case "opportunities": return "opportunity"
            default: return objectSlug
            }
        }

        var detailLabel: String {
            let slug = objectSlug.lowercased()
            if let recordDetail = recordDetail?.trimmingCharacters(in: .whitespaces), !recordDetail.isEmpty {
                return "\(objectLabel) · \(recordDetail)"
            }
            let value = secondaryIdentifier?.trimmingCharacters(in: .whitespaces)
            if let value, !value.isEmpty {
                return "\(objectLabel) · \(value)"
            }
            switch slug {
            case "people": return "person · no email"
            case "companies": return "company · no domain"
            case "opportunities": return "opportunity"
            default: return objectLabel
            }
        }
    }

    struct AttioSearchResponse: Decodable {
        let data: [AttioSearchRecord]
    }

    struct AttioSendResponse: Decodable {
        let success: Bool
        let noteIDs: [String]
        let taskIDs: [String]
        let taskError: String?
        let taskCount: Int?

        enum CodingKeys: String, CodingKey {
            case success
            case noteIDs = "note_ids"
            case taskIDs = "task_ids"
            case taskError = "task_error"
            case taskCount = "task_count"
            case tasksSynced = "tasks_synced"
            case tasksCreated = "tasks_created"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            success = try container.decode(Bool.self, forKey: .success)
            noteIDs = try container.decodeIfPresent([String].self, forKey: .noteIDs) ?? []
            taskIDs = try container.decodeIfPresent([String].self, forKey: .taskIDs) ?? []
            taskError = try container.decodeIfPresent(String.self, forKey: .taskError)
            taskCount =
                try container.decodeIfPresent(Int.self, forKey: .taskCount) ??
                (try container.decodeIfPresent(Int.self, forKey: .tasksSynced)) ??
                (try container.decodeIfPresent(Int.self, forKey: .tasksCreated))
        }
    }
    
    // MARK: - Subscription Response Types
    
    struct SubscribeResponse: Decodable {
        let checkoutUrl: String
        
        enum CodingKeys: String, CodingKey {
            case checkoutUrl = "checkout_url"
        }
    }
    
    struct PortalResponse: Decodable {
        let portalUrl: String
        
        enum CodingKeys: String, CodingKey {
            case portalUrl = "portal_url"
        }
    }
    
    struct RestoreResponse: Decodable {
        let success: Bool
        let tier: String
        let minutesLimit: Double
        
        enum CodingKeys: String, CodingKey {
            case success
            case tier
            case minutesLimit = "minutes_limit"
        }
    }
    
    struct AppleVerifyResponse: Decodable {
        let success: Bool
        let tier: String
        let minutesLimit: Double
        let resetsAt: Date
        let subscriptionStatus: String?
        
        enum CodingKeys: String, CodingKey {
            case success
            case tier
            case minutesLimit = "minutes_limit"
            case resetsAt = "resets_at"
            case subscriptionStatus = "subscription_status"
        }
        
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            success = try container.decode(Bool.self, forKey: .success)
            tier = try container.decode(String.self, forKey: .tier)
            resetsAt = try container.decode(Date.self, forKey: .resetsAt)
            subscriptionStatus = try container.decodeIfPresent(String.self, forKey: .subscriptionStatus)
            if let val = try? container.decode(Double.self, forKey: .minutesLimit) {
                minutesLimit = val
            } else {
                let str = try container.decode(String.self, forKey: .minutesLimit)
                minutesLimit = Double(str) ?? 5000
            }
        }
    }
    
    // MARK: - Errors
    
    enum ServiceError: LocalizedError {
        case limitReached(minutesUsed: Double, resetsAt: Date?)
        case deviceDisabled
        case networkError(Error)
        case invalidResponse
        case serverError(String)
        case rateLimited
        /// Managed mode has no device account yet (enrollment pending or failed).
        case notEnrolled
        /// The server revoked this installation; local credentials were cleared.
        case authRevoked
        /// The managed Jev classifier proxy is not configured or not deployed (503/404);
        /// callers fall back to GPT or the local heuristics.
        case classifierUnavailable
        /// A route whose error contract the client maps by code (restore, A2e). The generic
        /// `serverError` keeps carrying only the message because four callers match on it.
        case apiError(code: String, message: String, status: Int)
        
        var errorDescription: String? {
            switch self {
            case .notEnrolled:
                return "Miniti is still setting up this device. Check your connection and try again."
            case .authRevoked:
                return "This device was signed out of its Miniti account. Restore it with your recovery key in Settings → Account."
            case .limitReached(let used, _):
                return "Monthly limit reached (\(Int(used)) min used)."
            case .deviceDisabled:
                return "Your account has been disabled. Contact support."
            case .networkError(let error):
                return "Network error: \(error.localizedDescription)"
            case .invalidResponse:
                return "Invalid response from server."
            case .serverError(let message):
                return "Server error: \(message)"
            case .rateLimited:
                return "Too many requests. Please wait a moment."
            case .classifierUnavailable:
                return "The speaker and sales classifier is not available right now."
            case .apiError(_, let message, _):
                return message
            }
        }
    }
    
    // MARK: - JSON Decoder
    
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            try MinitiAPIService.decodeFlexibleDate(from: decoder)
        }
        return decoder
    }()
    
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    
    static func decodeFlexibleDate(from decoder: Decoder) throws -> Date {
        let container = try decoder.singleValueContainer()
        
        if let seconds = try? container.decode(Double.self) {
            return timestampToDate(seconds)
        }
        if let milliseconds = try? container.decode(Int64.self) {
            return timestampToDate(Double(milliseconds))
        }
        if let string = try? container.decode(String.self) {
            if let asDouble = Double(string) {
                return timestampToDate(asDouble)
            }
            let withFractional = ISO8601DateFormatter()
            withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let withoutFractional = ISO8601DateFormatter()
            withoutFractional.formatOptions = [.withInternetDateTime]
            if let parsed = withFractional.date(from: string)
                ?? withoutFractional.date(from: string) {
                return parsed
            }
        }
        
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported date format"
        )
    }
    
    static func timestampToDate(_ value: Double) -> Date {
        // Accept both seconds and milliseconds timestamps.
        if value > 10_000_000_000 {
            return Date(timeIntervalSince1970: value / 1_000)
        }
        return Date(timeIntervalSince1970: value)
    }
    
    private static func fallbackResetDate() -> Date {
        let calendar = Calendar(identifier: .gregorian)
        let now = Date()
        let startOfMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        return calendar.date(byAdding: .month, value: 1, to: startOfMonth) ?? now.addingTimeInterval(30 * 24 * 60 * 60)
    }

    /// Decode an optional integer that Vercel KV may return as an Int or a String,
    /// under either a snake_case or camelCase key.
    fileprivate static func decodeOptionalInt<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        _ key: K,
        _ camelKey: K
    ) -> Int? {
        if let val = try? container.decode(Int.self, forKey: key) { return val }
        if let val = try? container.decode(Int.self, forKey: camelKey) { return val }
        if let val = try? container.decode(Double.self, forKey: key) { return Int(val) }
        if let val = try? container.decode(Double.self, forKey: camelKey) { return Int(val) }
        if let str = (try? container.decode(String.self, forKey: key)) ??
            (try? container.decode(String.self, forKey: camelKey)) {
            return Int(str)
        }
        return nil
    }
    
    /// A whole number that may arrive as a number or as a string of digits (Vercel KV). Absent,
    /// null, a fraction, a non-numeric string, a boolean or a container all read as nil;
    /// nothing throws and no size of number can trap.
    fileprivate static func decodeTolerantWholeNumber<K: CodingKey>(
        _ container: KeyedDecodingContainer<K>,
        _ key: K
    ) -> Int? {
        if let value = try? container.decode(Int.self, forKey: key) { return value }
        if let value = try? container.decode(Double.self, forKey: key), value.isFinite, value == value.rounded() {
            if value >= Double(Int.max) { return Int.max }
            if value <= Double(Int.min) { return Int.min }
            return Int(value)
        }
        if let text = try? container.decode(String.self, forKey: key) {
            return Int(text.trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    // MARK: - Version Check
    
    struct VersionInfo: Decodable {
        let latestVersion: String
        let minVersion: String?
        let downloadUrl: String
        let releaseNotes: String?
        
        enum CodingKeys: String, CodingKey {
            case latestVersion = "latest_version"
            case minVersion = "min_version"
            case downloadUrl = "download_url"
            case releaseNotes = "release_notes"
        }
    }
    
    /// Check if a newer version is available and optionally register the device.
    func checkVersion(deviceId: String? = nil, appMode: String? = nil) async throws -> VersionInfo {
        var request = URLRequest(url: URL(string: "\(Self.baseURL)/version")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown", forHTTPHeaderField: "X-App-Version")
        request.setValue(Self.platformHeader, forHTTPHeaderField: "X-Platform")
        if let deviceId { request.setValue(deviceId, forHTTPHeaderField: "X-Device-ID") }
        if let appMode { request.setValue(appMode, forHTTPHeaderField: "X-App-Mode") }
        
        // Public metadata: works before enrollment (and for BYOK); enrolled devices send
        // their bearer so the dashboard sees them, exactly like the Linux client.
        let (data, response) = try await send(request, requiresAuth: false)
        try validateResponse(response, data: data)
        
        return try decode(VersionInfo.self, from: data, endpoint: "/version")
    }
    
    // MARK: - API Methods
    
    /// Check current usage for a device.
    func checkUsage(deviceId: String) async throws -> UsageInfo {
        let request = makeRequest(path: "/usage", deviceId: deviceId)
        
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        
        return try decode(UsageInfo.self, from: data, endpoint: "/usage")
    }
    
    /// Request a new transcription session. Returns a short-lived Deepgram grant JWT.
    /// The backend validates the device, checks usage limits, and mints `access_token` (Bearer).
    func requestSession(deviceId: String, model: String, language: String = "en", recordingID: UUID? = nil, renewalSessionID: String? = nil,
                        expectedOwner: (account: String, generation: Int)? = nil) async throws -> SessionResponse {
        var body: [String: Any] = ["model": model, "language": language]
        if let recordingID {
            body["accounting_version"] = 2
            body["recording_id"] = recordingID.uuidString.lowercased()
            if let renewalSessionID { body["renew_session_id"] = renewalSessionID }
        }
        let request = makeRequest(
            path: "/session",
            method: "POST",
            deviceId: deviceId,
            body: body
        )
        
        let (data, response) = try await send(request, expectedOwner: expectedOwner)
        try validateResponse(response, data: data)
        
        return try decode(SessionResponse.self, from: data, endpoint: "/session")
    }

    struct TransientSessionError: Error { let retryAfter: Date? }

    /// A Deepgram grant for transcribing a saved recording (Apple Watch). Same gates as
    /// `/session`; the backend meters the audio length the client reports on `/session/end`.
    func requestPrerecordedSession(deviceId: String, language: String, recordingID: String) async throws -> SessionResponse {
        let request = makeRequest(
            path: "/session/prerecorded",
            method: "POST",
            deviceId: deviceId,
            body: ["model": "nova-3", "language": language, "recording_id": recordingID]
        )
        let (data, response) = try await send(request)
        if let http = response as? HTTPURLResponse, http.statusCode == 429 || http.statusCode >= 500 {
            throw TransientSessionError(retryAfter: http.statusCode == 429 ? ClientAuthManager.retryDate(http.value(forHTTPHeaderField: "Retry-After"), now: Date()) : nil)
        }
        try validateResponse(response, data: data)
        return try decode(SessionResponse.self, from: data, endpoint: "/session/prerecorded")
    }
    
    /// End a transcription session and report duration. Backend increments usage counter.
    func endSession(deviceId: String, sessionId: String, durationMinutes: Double, recordingID: UUID? = nil,
                    durationMS: Int? = nil, expectedOwner: (account: String, generation: Int)? = nil) async throws -> EndSessionResponse {
        func sendRequest(path: String) async throws -> EndSessionResponse {
            var body: [String: Any] = ["session_id": sessionId, "duration_minutes": durationMinutes]
            if let recordingID, let durationMS {
                body = ["session_id": sessionId, "accounting_version": 2,
                        "recording_id": recordingID.uuidString.lowercased(), "duration_ms": durationMS]
            }
            let request = makeRequest(
                path: path,
                method: "POST",
                deviceId: deviceId,
                body: body
            )
            DebugLogger.shared.log(.app, "API request: POST \(Self.baseURL)\(path)")
            
            let (data, response) = try await send(request, expectedOwner: expectedOwner)
            if let http = response as? HTTPURLResponse, [400, 403, 409, 410].contains(http.statusCode) {
                throw ManagedSessionJournal.DeliveryError.terminal
            }
            try validateResponse(response, data: data)
            if recordingID != nil {
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      json["accounting_version"] as? Int == 2,
                      json["accepted_duration_ms"] is NSNumber else { throw ManagedSessionJournal.DeliveryError.incompatibleSession }
            }
            return try decode(EndSessionResponse.self, from: data, endpoint: path)
        }

        do {
            return try await sendRequest(path: "/session/end")
        } catch let error as ServiceError {
            if case .serverError(let message) = error, message == "HTTP 405" {
                DebugLogger.shared.log(.app, "API 405 on /session/end — retrying with trailing slash")
                return try await sendRequest(path: "/session/end/")
            }
            throw error
        }
    }
    
    /// Proxy insights generation through the backend (managed mode).
    /// Backend calls OpenAI with its own API key and returns parsed insights.
    func generateInsights(
        deviceId: String,
        transcript: String,
        existingSummary: String?,
        existingTitle: String?,
        mode: String,
        model: String,
        incrementalPayload: IncrementalInsightsPayload? = nil,
        requestSeq: Int? = nil,
        language: String = "en",
        attendees: [[String: String]]? = nil,
        template: InsightTemplate? = nil,
        previousTemplateSections: [String: String]? = nil
    ) async throws -> ManagedInsightsResponse {
        let startedAt = CFAbsoluteTimeGetCurrent()
        var body: [String: Any] = [
            "transcript": transcript,
            "mode": mode,
            "model": model,
            "language": language
        ]
        if let existingSummary { body["existing_summary"] = existingSummary }
        if let existingTitle { body["existing_title"] = existingTitle }
        if let requestSeq { body["request_seq"] = requestSeq }
        if let attendees, !attendees.isEmpty { body["attendees"] = attendees }
        if let incrementalPayload {
            body["incremental"] = true
            body["incremental_payload"] = incrementalPayload.dictionary
        }
        if let template {
            body["template"] = template.requestDictionary
            if let previousTemplateSections, !previousTemplateSections.isEmpty {
                // The backend treats a baseline as its lightweight incremental mode.
                body["previous_sections"] = previousTemplateSections
                body["incremental"] = true
            }
        }
        
        let request = makeRequest(
            path: "/insights",
            method: "POST",
            deviceId: deviceId,
            body: body
        )
        DebugLogger.shared.log(
            .app,
            "API insights request: mode=\(mode), model=\(model), transcriptChars=\(transcript.count), hasSummary=\(existingSummary != nil), hasTitle=\(existingTitle != nil), incremental=\(incrementalPayload != nil)"
        )
        
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(ManagedInsightsResponse.self, from: data, endpoint: "/insights")
        let duration = CFAbsoluteTimeGetCurrent() - startedAt
        let meddpiccFieldCount = [
            decoded.metrics,
            decoded.economicBuyer,
            decoded.decisionCriteria,
            decoded.decisionProcess,
            decoded.paperProcess,
            decoded.identifiedPain,
            decoded.champion,
            decoded.competition
        ]
        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && $0.lowercased() != "null" }
        .count
        DebugLogger.shared.log(
            .app,
            "API insights response: mode=\(mode), duration=\(String(format: "%.2fs", duration)), summaryChars=\(decoded.summary.count), actionItems=\(decoded.actionItems.count), topics=\(decoded.topics.count), meddpiccFields=\(meddpiccFieldCount)"
        )
        return decoded
    }

    /// Managed-mode docs playbook: backend retrieves from user MCP URL then grounds answers.
    /// Managed docs lookup for a single topic. The backend uses `topic` as the MCP
    /// search query (falling back to the transcript for older deployments) and
    /// grounds an answer. This request counts against the docs-lookup quota.
    func generateDocsPlaybook(
        deviceId: String,
        transcript: String,
        docsMcpURL: String,
        model: String,
        topic: String? = nil,
        requestSeq: Int? = nil,
        language: String = "en"
    ) async throws -> ManagedDocsPlaybookResponse {
        let startedAt = CFAbsoluteTimeGetCurrent()
        var body: [String: Any] = [
            "transcript": transcript,
            "mode": "docs",
            "model": model,
            "language": language,
            "docs_mcp_url": docsMcpURL,
        ]
        if let topic, !topic.isEmpty { body["topic"] = topic }
        if let requestSeq { body["request_seq"] = requestSeq }

        let request = makeRequest(
            path: "/insights",
            method: "POST",
            deviceId: deviceId,
            body: body
        )
        DebugLogger.shared.log(
            .app,
            "API docs playbook request: transcriptChars=\(transcript.count), topic=\(topic ?? "-"), mcpURL=\(docsMcpURL)"
        )

        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(ManagedDocsPlaybookResponse.self, from: data, endpoint: "/insights docs")
        let duration = CFAbsoluteTimeGetCurrent() - startedAt
        DebugLogger.shared.log(
            .app,
            "API docs playbook response: duration=\(String(format: "%.2fs", duration)), cards=\(decoded.docs.count), degraded=\(decoded.meta?.degraded ?? false)"
        )
        return decoded
    }

    /// Managed extraction of lookup-worthy docs topics (`mode: "docs_topics"`).
    /// Topic extraction is free — it does not count against the docs-lookup quota.
    /// Older backend deployments that don't know this mode decode to empty topics
    /// and the caller no-ops gracefully.
    func extractDocsTopics(
        deviceId: String,
        transcript: String,
        docsMcpURL: String,
        model: String,
        language: String = "en"
    ) async throws -> ManagedDocsTopicsResponse {
        let body: [String: Any] = [
            "transcript": transcript,
            "mode": "docs_topics",
            "model": model,
            "language": language,
            "docs_mcp_url": docsMcpURL,
        ]

        let request = makeRequest(
            path: "/insights",
            method: "POST",
            deviceId: deviceId,
            body: body
        )

        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(ManagedDocsTopicsResponse.self, from: data, endpoint: "/insights docs_topics")
    }

    /// Managed-mode proxy for the "i zoned out" catch-up feature.
    /// Posts to /api/insights with mode="catchup" and expects a dedicated catchup payload back.
    /// If the backend hasn't been updated to support this mode yet, the response will decode
    /// with empty fields and the caller should surface a graceful "not available" state.
    func generateCatchUp(
        deviceId: String,
        recentTranscript: String,
        fullTranscript: String?,
        model: String,
        language: String = "en"
    ) async throws -> CatchUpResult {
        let startedAt = CFAbsoluteTimeGetCurrent()
        var body: [String: Any] = [
            "transcript": recentTranscript,
            "mode": "catchup",
            "model": model,
            "language": language
        ]
        if let fullTranscript, !fullTranscript.isEmpty, fullTranscript != recentTranscript {
            body["full_transcript"] = fullTranscript
        }

        let request = makeRequest(
            path: "/insights",
            method: "POST",
            deviceId: deviceId,
            body: body
        )
        DebugLogger.shared.log(
            .app,
            "API catchup request: model=\(model), recentChars=\(recentTranscript.count), fullChars=\(fullTranscript?.count ?? 0), language=\(language)"
        )

        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(CatchUpResult.self, from: data, endpoint: "/insights catchup")
        let duration = CFAbsoluteTimeGetCurrent() - startedAt
        DebugLogger.shared.log(
            .app,
            "API catchup response: duration=\(String(format: "%.2fs", duration)), topicChars=\(decoded.currentTopic.count), questions=\(decoded.questionsForYou.count), discussion=\(decoded.recentDiscussion.count), decisions=\(decoded.keyDecisions.count)"
        )
        return decoded
    }

    /// Managed-mode OpenAI investigation. Web scope enables server-side web
    /// search; codebase scope sends only the bounded local excerpts selected by
    /// the macOS client.
    func generateInvestigation(
        deviceId: String,
        focus: String,
        meetingContext: String,
        scope: InvestigationScope,
        codebaseContext: String?,
        referencedFiles: [String],
        model: String,
        language: String = "en"
    ) async throws -> InvestigationResult {
        let startedAt = CFAbsoluteTimeGetCurrent()
        var body: [String: Any] = [
            "transcript": meetingContext,
            "mode": "investigation",
            "investigation_scope": scope.rawValue,
            "focus": focus,
            "referenced_files": referencedFiles,
            "model": model,
            "language": language
        ]
        if let codebaseContext, !codebaseContext.isEmpty {
            body["codebase_context"] = codebaseContext
        }

        let request = makeRequest(
            path: "/insights",
            method: "POST",
            deviceId: deviceId,
            body: body
        )
        DebugLogger.shared.log(
            .app,
            "API investigation request: scope=\(scope.rawValue), meetingChars=\(meetingContext.count), codeChars=\(codebaseContext?.count ?? 0), files=\(referencedFiles.count)"
        )

        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(InvestigationResult.self, from: data, endpoint: "/insights investigation")
        DebugLogger.shared.log(
            .app,
            "API investigation response: duration=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - startedAt)), answerChars=\(decoded.answer.count), sources=\(decoded.sources.count)"
        )
        return decoded
    }

    /// Managed-mode folder suggestions (3.10.0 FO2.4). Posts to /api/insights with
    /// mode="folders": titles and existing summaries only. Throws on any failure, and the
    /// caller then keeps its local proposals.
    func suggestFolders(
        deviceId: String,
        items: [FolderSuggestions.Item],
        folders: [FolderSuggestions.FolderRef],
        expectedOwner: (account: String, generation: Int)? = nil,
        mayDispatch: (@MainActor @Sendable () -> Bool)? = nil
    ) async throws -> [FolderSuggestions.Suggestion] {
        guard !items.isEmpty else { return [] }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let request = makeRequest(path: "/insights", method: "POST", deviceId: deviceId,
                                  body: FolderSuggestions.requestBody(items: items, folders: folders))
        DebugLogger.shared.log(.app, "API folder suggestions request: meetings=\(items.count), folders=\(folders.count)")
        let (data, response) = try await send(request, expectedOwner: expectedOwner, mayDispatch: mayDispatch)
        try validateResponse(response, data: data)
        let suggestions = FolderSuggestions.parseManaged(try? JSONSerialization.jsonObject(with: data), items: items, folders: folders)
        DebugLogger.shared.log(.app, "API folder suggestions response: duration=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - startedAt)), placed=\(suggestions.count)")
        return suggestions
    }

    /// Managed-mode template drafting. Posts to /api/insights with mode="template_draft" and
    /// decodes `{ "template": { name, summary, sections } }`.
    func draftInsightTemplate(
        deviceId: String,
        description: String,
        model: String,
        language: String = "en"
    ) async throws -> InsightTemplateDraft {
        struct Envelope: Decodable {
            let template: InsightTemplateDraftPayload
        }
        let startedAt = CFAbsoluteTimeGetCurrent()
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        // The backend's shared parser needs at least 10 transcript characters; pad short
        // descriptions there while `description` carries the real text.
        let transcript = trimmed.count >= 10 ? trimmed : trimmed.padding(toLength: 10, withPad: " ", startingAt: 0)
        let body: [String: Any] = [
            "transcript": transcript,
            "description": trimmed,
            "mode": "template_draft",
            "model": model,
            "language": language
        ]
        let request = makeRequest(path: "/insights", method: "POST", deviceId: deviceId, body: body)
        DebugLogger.shared.log(.app, "API template draft request: chars=\(trimmed.count), language=\(language)")
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(Envelope.self, from: data, endpoint: "/insights template_draft")
        let draft = decoded.template.normalizedDraft
        DebugLogger.shared.log(.app, "API template draft response: duration=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - startedAt)), sections=\(draft.sections.count)")
        return draft
    }

    /// Managed-mode speaker name inference. Posts to /api/insights with mode="speaker_names".
    /// Transcript is expected to include `[SpeakerID:N] ...` tags so the backend prompt can
    /// map internal IDs to real names. `candidates` is a list of known attendee names used
    /// to bias the model. If the backend hasn't been updated to support this mode yet, the
    /// response decodes with an empty speakers map and callers should treat that as a no-op.
    func inferSpeakerNames(
        deviceId: String,
        transcript: String,
        candidates: [String],
        model: String,
        language: String = "en"
    ) async throws -> [String: String] {
        let startedAt = CFAbsoluteTimeGetCurrent()
        var body: [String: Any] = [
            "transcript": transcript,
            "mode": "speaker_names",
            "model": model,
            "language": language
        ]
        let cleanedCandidates = candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedCandidates.isEmpty {
            body["candidates"] = cleanedCandidates
        }

        let request = makeRequest(
            path: "/insights",
            method: "POST",
            deviceId: deviceId,
            body: body
        )
        DebugLogger.shared.log(
            .app,
            "API speaker-names request: model=\(model), transcriptChars=\(transcript.count), candidates=\(cleanedCandidates.count), language=\(language)"
        )

        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(ManagedSpeakerNamesResponse.self, from: data, endpoint: "/insights speaker_names")
        let cleaned = SpeakerNamesResponse.sanitize(decoded.speakers)
        let duration = CFAbsoluteTimeGetCurrent() - startedAt
        DebugLogger.shared.log(
            .app,
            "API speaker-names response: duration=\(String(format: "%.2fs", duration)), identified=\(cleaned.count)/\(decoded.speakers.count)"
        )
        return cleaned
    }

    func readFolders(accountID: String, credentialGeneration: Int) async throws -> FolderCatalog {
        let request = makeRequest(path: "/sync/folders", deviceId: DeviceIdentifier.getOrCreateDeviceId(), timeoutInterval: 15)
        let (data, response) = try await send(request, expectedOwner: (accountID, credentialGeneration))
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 409 { throw CloudSyncError.server(code: "folder_conflict", status: 409) }
            if http.statusCode == 503,
               (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "busy" {
                throw CloudSyncError.busy(retryAfter: 2)
            }
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(FolderCatalog.self, from: data)
    }

    func writeFolders(_ catalog: FolderCatalog, accountID: String, credentialGeneration: Int) async throws -> FolderCatalog {
        var request = makeRequest(path: "/sync/folders", method: "PUT", deviceId: DeviceIdentifier.getOrCreateDeviceId(), timeoutInterval: 15)
        request.httpBody = try JSONEncoder().encode(catalog)
        let (data, response) = try await send(request, expectedOwner: (accountID, credentialGeneration))
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 409 { throw CloudSyncError.server(code: "folder_conflict", status: 409) }
            if http.statusCode == 503,
               (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String == "busy" {
                throw CloudSyncError.busy(retryAfter: 2)
            }
        }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(FolderCatalog.self, from: data)
    }

    func sendRecordingUsage(_ report: RecordingUsageQueue.Report, credentialGeneration: Int) async throws -> UUID {
        struct Payload: Encodable {
            let schema_version = 1
            let engine = "on_device"
            let report_id: UUID
            let account_id: String
            let day: String
            let duration_ms: Int
        }
        var request = makeRequest(path: "/recording-usage", method: "POST", deviceId: report.owner.deviceID)
        request.httpBody = try Self.encoder.encode(Payload(report_id: report.id, account_id: report.owner.accountID, day: report.day, duration_ms: report.durationMS))
        let (data, response) = try await send(request, expectedOwner: (report.owner.accountID, credentialGeneration))
        if let http = response as? HTTPURLResponse,
           let code = try? Self.decoder.decode(APIError.self, from: data).error,
           (http.statusCode == 400 && code == "invalid_report") ||
           (http.statusCode == 409 && ["report_conflict", "report_owner_mismatch"].contains(code)) ||
           (http.statusCode == 403 && code == "device_disabled") {
            throw RecordingUsageQueue.DeliveryError.rejected
        }
        try validateResponse(response, data: data)
        struct Receipt: Decodable { let accepted_id: UUID }
        return try Self.decoder.decode(Receipt.self, from: data).accepted_id
    }

    func sendClientEvents(deviceId: String, events: [ClientEventPayload]) async throws -> Set<UUID> {
        guard !events.isEmpty else { return [] }

        struct ClientEventsRequest: Encodable {
            let events: [ClientEventPayload]
        }

        var request = makeRequest(
            path: "/client-events",
            method: "POST",
            deviceId: deviceId
        )
        request.httpBody = try Self.encoder.encode(ClientEventsRequest(events: events))

        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        struct Receipt: Decodable { let accepted_ids: [UUID]?; let rejected_ids: [UUID]?; let accepted: Int }
        let receipt = try Self.decoder.decode(Receipt.self, from: data)
        // Deploy the additive server receipt first. An old server's full-batch response
        // remains compatible; a partial response cannot identify which events it accepted.
        if let ids = receipt.accepted_ids { return Set(ids + (receipt.rejected_ids ?? [])) }
        return receipt.accepted == events.count ? Set(events.map(\.id)) : []
    }

    // MARK: - Subscription

    func purchaseStatus(checkoutID: UUID) async throws -> String {
        let request = makeRequest(path: "/subscribe/status?checkout_id=\(checkoutID.uuidString.lowercased())",
            deviceId: DeviceIdentifier.getOrCreateDeviceId(), timeoutInterval: 5)
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse else { throw PurchaseConfirmationError.unavailable }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if http.statusCode == 429 {
            throw PurchaseConfirmationError.throttled(Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60)
        }
        if body?["error"] as? String == "purchase_account_changed" { throw PurchaseConfirmationError.differentAccount }
        if http.statusCode == 404 { throw PurchaseConfirmationError.missing }
        guard http.statusCode == 200, let status = body?["status"] as? String else { throw PurchaseConfirmationError.unavailable }
        return status
    }
    
    /// Get a Polar checkout URL for upgrading to Pro.
    func getSubscribeURL(deviceId: String) async throws -> URL {
        let request = makeRequest(path: "/subscribe", deviceId: deviceId)
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let result = try decode(SubscribeResponse.self, from: data, endpoint: "/subscribe")
        guard let url = URL(string: result.checkoutUrl) else {
            throw ServiceError.invalidResponse
        }
        return url
    }
    
    /// Get a Polar customer portal URL for managing an existing subscription.
    func getPortalURL(deviceId: String) async throws -> URL {
        let request = makeRequest(path: "/portal", deviceId: deviceId)
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let result = try decode(PortalResponse.self, from: data, endpoint: "/portal")
        guard let url = URL(string: result.portalUrl) else {
            throw ServiceError.invalidResponse
        }
        return url
    }
    
    /// Restore a subscription on this device using a Polar license key.
    func restoreSubscription(deviceId: String, licenseKey: String) async throws -> RestoreResponse {
        let request = makeRequest(
            path: "/restore",
            method: "POST",
            deviceId: deviceId,
            body: ["license_key": licenseKey]
        )
        let (data, response) = try await send(request)
        // The restore contract (miniti-api docs/agents/04-api-reference.md): invalid_key,
        // no_active_subscription, activation_refused, provider_config, provider_unavailable,
        // rate_limited. Each reaches the caller with its code so the copy can say what happened.
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode),
           let apiError = try? Self.decoder.decode(APIError.self, from: data) {
            throw ServiceError.apiError(code: apiError.error, message: apiError.message ?? apiError.error, status: http.statusCode)
        }
        try validateResponse(response, data: data)
        return try decode(RestoreResponse.self, from: data, endpoint: "/restore")
    }
    
    /// Send an App Store subscription transaction to the server (`POST /api/apple/verify`).
    /// Returning means the server processed it, whatever it then decided about Pro: the plan
    /// is read from `/api/usage`, so the body is decoded only when it has the known shape.
    ///
    /// A refusal that carries a code reaches the caller as `ServiceError.apiError`, so
    /// `409 subscription_owned_elsewhere` can be told from every other failure (3.11.0).
    /// `expectedOwner` keeps a transaction from being sent under another sign-in.
    @discardableResult
    func verifyAppleSubscription(
        deviceId: String,
        signedTransactionJWS: String,
        expectedOwner: (account: String, generation: Int)? = nil,
        timeoutInterval: TimeInterval? = nil
    ) async throws -> AppleVerifyResponse? {
        let request = makeRequest(
            path: "/apple/verify",
            method: "POST",
            deviceId: deviceId,
            body: ["signed_transaction_jws": signedTransactionJWS],
            timeoutInterval: timeoutInterval
        )
        let (data, response) = try await send(request, expectedOwner: expectedOwner)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode), http.statusCode != 401,
           let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let code = body["error"] as? String {
            DebugLogger.shared.log(.app, "Apple verify refused: status=\(http.statusCode), code=\(code)")
            throw ServiceError.apiError(code: code, message: body["message"] as? String ?? code, status: http.statusCode)
        }
        try validateResponse(response, data: data)
        return try? Self.decoder.decode(AppleVerifyResponse.self, from: data)
    }
    
    // MARK: - Google Calendar
    
    func googleConnectStart(deviceId: String, callbackScheme: String = "miniti-google") async throws -> GoogleConnectStartResponse {
        let request = makeRequest(
            path: "/google/connect/start",
            method: "POST",
            deviceId: deviceId,
            body: ["callback_scheme": callbackScheme]
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(GoogleConnectStartResponse.self, from: data, endpoint: "/google/connect/start")
    }

    func googleStatus(deviceId: String) async throws -> GoogleStatusResponse {
        let request = makeRequest(path: "/google/status", deviceId: deviceId)
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(GoogleStatusResponse.self, from: data, endpoint: "/google/status")
    }

    func googleEvents(
        deviceId: String,
        timeMin: String? = nil,
        timeMax: String? = nil,
        maxResults: Int = 20,
        includeFiltered: Bool = false
    ) async throws -> [CalendarEvent] {
        var path = "/google/events?max_results=\(maxResults)"
        if let timeMin { path += "&time_min=\(timeMin)" }
        if let timeMax { path += "&time_max=\(timeMax)" }
        if includeFiltered { path += "&include_filtered=true" }
        let request = makeRequest(path: path, deviceId: deviceId)
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(GoogleEventsResponse.self, from: data, endpoint: "/google/events").events
    }

    func googleDisconnect(deviceId: String) async throws -> GoogleDisconnectResponse {
        let request = makeRequest(
            path: "/google/disconnect",
            method: "POST",
            deviceId: deviceId
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(GoogleDisconnectResponse.self, from: data, endpoint: "/google/disconnect")
    }

    // MARK: - Attio
    
    func attioConnectStart(deviceId: String, callbackScheme: String = "miniti-attio") async throws -> AttioConnectStartResponse {
        let request = makeRequest(
            path: "/attio/connect/start",
            method: "POST",
            deviceId: deviceId,
            body: ["callback_scheme": callbackScheme],
            timeoutInterval: 15
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioConnectStartResponse.self, from: data, endpoint: "/attio/connect/start")
    }

    func attioStatus(deviceId: String) async throws -> AttioStatusResponse {
        let request = makeRequest(path: "/attio/status", deviceId: deviceId, timeoutInterval: 10)
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioStatusResponse.self, from: data, endpoint: "/attio/status")
    }

    func attioSearch(deviceId: String, query: String, objects: [String]) async throws -> [AttioSearchRecord] {
        let request = makeRequest(
            path: "/attio/search",
            method: "POST",
            deviceId: deviceId,
            body: ["query": query, "objects": objects],
            timeoutInterval: 15
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioSearchResponse.self, from: data, endpoint: "/attio/search").data
    }

    func attioSendMeeting(
        deviceId: String,
        meetingPayload: AttioMeetingPayload,
        targetObject: String,
        targetRecordID: String,
        createTasksFromActionItems: Bool,
        tasks: [CRMTaskPayload]? = nil
    ) async throws -> AttioSendResponse {
        var body: [String: Any] = [
            "target_object": targetObject,
            "target_record_id": targetRecordID,
            "meeting": meetingPayload.dictionary,
            "create_tasks_from_action_items": createTasksFromActionItems
        ]
        if let tasks {
            // Explicit tasks are backward-safe: an older backend ignores `tasks`
            // and sees the legacy switch disabled, so it cannot create deselected items.
            body["create_tasks_from_action_items"] = false
            body["tasks"] = tasks.map(\.dictionary)
        }
        let request = makeRequest(
            path: "/attio/send",
            method: "POST",
            deviceId: deviceId,
            body: body,
            timeoutInterval: 30
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioSendResponse.self, from: data, endpoint: "/attio/send")
    }

    // Twenty deliberately mirrors the Attio response contract so the macOS CRM
    // send surface can share connection, record-selection, and result handling.
    func twentyConnectStart(deviceId: String, callbackScheme: String = "miniti-twenty") async throws -> AttioConnectStartResponse {
        let request = makeRequest(
            path: "/twenty/connect/start",
            method: "POST",
            deviceId: deviceId,
            body: ["callback_scheme": callbackScheme],
            timeoutInterval: 15
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioConnectStartResponse.self, from: data, endpoint: "/twenty/connect/start")
    }

    func twentyStatus(deviceId: String) async throws -> AttioStatusResponse {
        let request = makeRequest(path: "/twenty/status", deviceId: deviceId, timeoutInterval: 10)
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioStatusResponse.self, from: data, endpoint: "/twenty/status")
    }

    func twentySearch(deviceId: String, query: String, objects: [String]) async throws -> [AttioSearchRecord] {
        let request = makeRequest(
            path: "/twenty/search",
            method: "POST",
            deviceId: deviceId,
            body: ["query": query, "objects": objects],
            timeoutInterval: 15
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioSearchResponse.self, from: data, endpoint: "/twenty/search").data
    }

    func twentySendMeeting(
        deviceId: String,
        meetingPayload: AttioMeetingPayload,
        targetObject: String,
        targetRecordID: String,
        createTasksFromActionItems: Bool,
        tasks: [CRMTaskPayload]? = nil
    ) async throws -> AttioSendResponse {
        var body: [String: Any] = [
            "target_object": targetObject,
            "target_record_id": targetRecordID,
            "meeting": meetingPayload.dictionary,
            "create_tasks_from_action_items": createTasksFromActionItems
        ]
        if let tasks {
            body["create_tasks_from_action_items"] = false
            body["tasks"] = tasks.map(\.dictionary)
        }
        let request = makeRequest(
            path: "/twenty/send",
            method: "POST",
            deviceId: deviceId,
            body: body,
            timeoutInterval: 30
        )
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        return try decode(AttioSendResponse.self, from: data, endpoint: "/twenty/send")
    }
    
    // MARK: - Response Validation
    
    private func decode<T: Decodable>(_ type: T.Type, from data: Data, endpoint: String) throws -> T {
        do {
            return try Self.decoder.decode(type, from: data)
        } catch {
            let responseSnippet = Self.redactedBodySnippet(from: data)
            let errorSummary = Self.describeDecodingError(error)
            DebugLogger.shared.log(
                .app,
                "API decode FAILED: endpoint=\(endpoint), type=\(String(describing: type)), error=\(errorSummary), body=\(responseSnippet)"
            )
            
            if let apiError = try? Self.decoder.decode(APIError.self, from: data) {
                throw ServiceError.serverError(apiError.message ?? apiError.error)
            }
            throw ServiceError.invalidResponse
        }
    }
    
    private static func redactedBodySnippet(from data: Data) -> String {
        guard var text = String(data: data, encoding: .utf8) else {
            return "<non-utf8 body (\(data.count) bytes)>"
        }
        
        text = text.replacingOccurrences(
            of: #""access_token"\s*:\s*"[^"]+""#,
            with: #""access_token":"<redacted>""#,
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #""temp_api_key"\s*:\s*"[^"]+""#,
            with: #""temp_api_key":"<redacted>""#,
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #""api_key"\s*:\s*"[^"]+""#,
            with: #""api_key":"<redacted>""#,
            options: .regularExpression
        )
        
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(220))
    }
    
    private static func describeDecodingError(_ error: Error) -> String {
        switch error {
        case let DecodingError.keyNotFound(key, context):
            return "keyNotFound(\(key.stringValue)) path=\(format(codingPath: context.codingPath)) \(context.debugDescription)"
        case let DecodingError.typeMismatch(type, context):
            return "typeMismatch(\(type)) path=\(format(codingPath: context.codingPath)) \(context.debugDescription)"
        case let DecodingError.valueNotFound(type, context):
            return "valueNotFound(\(type)) path=\(format(codingPath: context.codingPath)) \(context.debugDescription)"
        case let DecodingError.dataCorrupted(context):
            return "dataCorrupted path=\(format(codingPath: context.codingPath)) \(context.debugDescription)"
        default:
            return error.localizedDescription
        }
    }
    
    private static func format(codingPath: [CodingKey]) -> String {
        if codingPath.isEmpty { return "<root>" }
        return codingPath.map { $0.stringValue }.joined(separator: ".")
    }

    func validateResponse(_ response: URLResponse, data: Data) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ServiceError.invalidResponse
        }
        
        if !(200...299).contains(httpResponse.statusCode) {
            let bodySnippet = Self.redactedBodySnippet(from: data)
            let urlString = httpResponse.url?.absoluteString ?? "unknown_url"
            DebugLogger.shared.log(.app, "API response error: status=\(httpResponse.statusCode), url=\(urlString), body=\(bodySnippet)")
        }
        
        if !(200...299).contains(httpResponse.statusCode),
           let error = try? Self.decoder.decode(APIError.self, from: data),
           error.error.hasPrefix("connection_") || ["google_not_connected", "attio_not_connected", "twenty_not_connected"].contains(error.error) {
            throw ServiceError.apiError(code: error.error, message: error.message ?? "Review this connection in Settings.", status: httpResponse.statusCode)
        }
        switch httpResponse.statusCode {
        case 200...299:
            return // OK
        case 402:
            if let apiError = try? Self.decoder.decode(APIError.self, from: data) {
                throw ServiceError.limitReached(
                    minutesUsed: apiError.minutesUsed ?? 500,
                    resetsAt: apiError.resetsAt
                )
            }
            throw ServiceError.limitReached(minutesUsed: 500, resetsAt: nil)
        case 403:
            if let apiError = try? Self.decoder.decode(APIError.self, from: data),
               apiError.error == "device_disabled" {
                throw ServiceError.deviceDisabled
            }
            throw ServiceError.serverError("Access denied")
        case 429:
            throw ServiceError.rateLimited
        case 401:
            if let apiError = try? Self.decoder.decode(APIError.self, from: data),
               ["installation_revoked", "device_auth_required"].contains(apiError.error) {
                throw ServiceError.authRevoked
            }
            if let apiError = try? Self.decoder.decode(APIError.self, from: data) {
                throw ServiceError.serverError(apiError.message ?? apiError.error)
            }
            throw ServiceError.serverError("HTTP 401")
        default:
            if let apiError = try? Self.decoder.decode(APIError.self, from: data) {
                if apiError.error == "classifier_unavailable" { throw ServiceError.classifierUnavailable }
                throw ServiceError.serverError(apiError.message ?? apiError.error)
            }
            throw ServiceError.serverError("HTTP \(httpResponse.statusCode)")
        }
    }

    // MARK: - Jev classifier (managed)

    struct ClassifyAttendee: Encodable, Equatable, Sendable {
        let name: String
        let role: String?
        let isSelf: Bool
    }

    struct ClassifySalesResult: Decodable, Equatable, Sendable {
        /// Raw probability the window is a commercial conversation, 0…1.
        let isSales: Double
        /// 0…4 commercial-stage rubric position; display only.
        let stage: Double?
    }

    struct ClassifySpeakerChoice: Decodable, Equatable, Sendable {
        let choice: String
        let confidence: Double
    }

    struct ClassifySpeakerNamesResult: Decodable, Equatable, Sendable {
        let speakers: [String: ClassifySpeakerChoice]

        /// Attendee names chosen for speaker IDs, `unknown` dropped.
        var namedSpeakers: [String: String] {
            speakers.reduce(into: [:]) { out, entry in
                if entry.value.choice != "unknown" { out[entry.key] = entry.value.choice }
            }
        }
    }

    /// Managed sales-conversation judgment over a bounded recent-transcript window.
    /// Throws `ServiceError.classifierUnavailable` against a backend without the proxy.
    func classifySalesConversation(
        deviceId: String,
        meetingTitle: String?,
        transcriptWindow: String
    ) async throws -> ClassifySalesResult {
        var body: [String: Any] = ["kind": "sales_nudge", "transcriptWindow": transcriptWindow]
        if let meetingTitle, !meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["meetingTitle"] = meetingTitle
        }
        let request = makeRequest(path: "/classify", method: "POST", deviceId: deviceId, body: body)
        let startedAt = CFAbsoluteTimeGetCurrent()
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(ClassifySalesResult.self, from: data, endpoint: "/classify sales_nudge")
        DebugLogger.shared.log(.app, "API classify sales: chars=\(transcriptWindow.count), isSales=\(String(format: "%.2f", decoded.isSales)), duration=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - startedAt))")
        return decoded
    }

    /// Managed attendee speaker naming: one Choice per speaker ID over the attendee list.
    func classifySpeakerNames(
        deviceId: String,
        transcript: String,
        attendees: [ClassifyAttendee],
        speakerIDs: [String]
    ) async throws -> ClassifySpeakerNamesResult {
        let body: [String: Any] = [
            "kind": "speaker_names",
            "transcript": transcript,
            "attendees": attendees.map { attendee -> [String: Any] in
                var dict: [String: Any] = ["name": attendee.name, "isSelf": attendee.isSelf]
                if let role = attendee.role { dict["role"] = role }
                return dict
            },
            "speakerIDs": speakerIDs,
        ]
        let request = makeRequest(path: "/classify", method: "POST", deviceId: deviceId, body: body)
        let startedAt = CFAbsoluteTimeGetCurrent()
        let (data, response) = try await send(request)
        try validateResponse(response, data: data)
        let decoded = try decode(ClassifySpeakerNamesResult.self, from: data, endpoint: "/classify speaker_names")
        DebugLogger.shared.log(.app, "API classify speakers: chars=\(transcript.count), ids=\(speakerIDs.count), named=\(decoded.namedSpeakers.count), duration=\(String(format: "%.2fs", CFAbsoluteTimeGetCurrent() - startedAt))")
        return decoded
    }
}

// MARK: - CRM Task + Meeting Payload

struct CRMTaskPayload: Equatable, Sendable {
    let content: String
    let deadlineAt: String?

    static func fromActionItems(_ items: [String], deadlineAt: String?) -> [CRMTaskPayload] {
        AttioMeetingPayload.normalizedActionItems(from: items).map {
            CRMTaskPayload(content: $0, deadlineAt: deadlineAt)
        }
    }

    static func localISODate(for date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0
        )
    }

    var dictionary: [String: Any] {
        var result: [String: Any] = ["content": content]
        if let deadlineAt { result["deadline_at"] = deadlineAt }
        return result
    }
}

struct AttioMeetingPayload: Sendable {
    let title: String
    let startedAt: String
    let endedAt: String?
    let durationText: String
    let summary: String?
    let discussionFlow: [String]
    let actionItems: [String]
    let keyDecisions: [String]
    let topics: [String]
    let notes: String?
    let meddpicc: [String: String]
    /// Filled template sections in template order (2.9.0): `name` plus `[title, value]` pairs.
    let template: TemplateSections?
    let transcriptEditedAt: Date?
    let transcriptRevision: Int?
    let insightsStale: Bool

    struct TemplateSections: Sendable {
        struct Entry: Sendable, Equatable {
            let title: String
            let value: String
        }

        let name: String
        let sections: [Entry]

        init?(template: InsightTemplate?, sections: [String: String]) {
            guard let template else { return nil }
            let ordered = template.orderedSections(from: sections).map { Entry(title: $0.section.title, value: $0.value) }
            guard !ordered.isEmpty else { return nil }
            name = template.name
            self.sections = ordered
        }

        var dictionary: [String: Any] {
            ["name": name, "sections": sections.map { ["title": $0.title, "value": $0.value] }]
        }
    }

    static func normalizedActionItems(from items: [String]) -> [String] {
        let placeholders: Set<String> = [
            "none",
            "n/a",
            "na",
            "null",
            "no action items",
            "no action items mentioned",
            "no follow-up actions"
        ]

        var normalized: [String] = []
        var seen = Set<String>()

        for item in items {
            // Some persisted meetings store multiple bullets in one string; split and normalize each line.
            for rawLine in item.components(separatedBy: .newlines) {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                let withoutBullet = trimmed.replacingOccurrences(
                    of: #"^\s*(?:(?:[-*•])|(?:\d+[.)]))\s*(?:\[(?: |x|X)\]\s*)?"#,
                    with: "",
                    options: .regularExpression
                )

                let withoutCheckbox = withoutBullet.replacingOccurrences(
                    of: #"^\s*\[(?: |x|X)\]\s*"#,
                    with: "",
                    options: .regularExpression
                )

                let noControls = withoutCheckbox.unicodeScalars.filter { scalar in
                    !CharacterSet.controlCharacters.contains(scalar)
                }
                let collapsedWhitespace = String(String.UnicodeScalarView(noControls))
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                guard !collapsedWhitespace.isEmpty else { continue }
                guard collapsedWhitespace.range(of: #"^[\-\*•\s]+$"#, options: .regularExpression) == nil else { continue }

                let lower = collapsedWhitespace.lowercased()
                guard !placeholders.contains(lower) else { continue }
                guard seen.insert(lower).inserted else { continue }

                normalized.append(collapsedWhitespace)
            }
        }

        return normalized
    }

    static func from(meeting: Meeting) -> AttioMeetingPayload {
        let iso = ISO8601DateFormatter()
        let meddpiccPairs: [(String, String?)] = [
            ("metrics", meeting.meddpiccMetrics),
            ("economic_buyer", meeting.meddpiccEconomicBuyer),
            ("decision_criteria", meeting.meddpiccDecisionCriteria),
            ("decision_process", meeting.meddpiccDecisionProcess),
            ("paper_process", meeting.meddpiccPaperProcess),
            ("identified_pain", meeting.meddpiccIdentifiedPain),
            ("champion", meeting.meddpiccChampion),
            ("competition", meeting.meddpiccCompetition),
        ]
        var meddpicc: [String: String] = [:]
        for (key, value) in meddpiccPairs {
            guard let value else { continue }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                meddpicc[key] = trimmed
            }
        }

        let notesTrimmed = meeting.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryTrimmed = meeting.summaryText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let actionItems = normalizedActionItems(from: meeting.actionItems)

        return AttioMeetingPayload(
            title: meeting.title,
            startedAt: iso.string(from: meeting.startTime),
            endedAt: meeting.endTime.map { iso.string(from: $0) },
            durationText: meeting.formattedDuration,
            summary: (summaryTrimmed?.isEmpty == false) ? summaryTrimmed : nil,
            discussionFlow: meeting.discussionFlow,
            actionItems: actionItems,
            keyDecisions: meeting.keyDecisions,
            topics: meeting.topics,
            notes: notesTrimmed.isEmpty ? nil : notesTrimmed,
            meddpicc: meddpicc,
            template: TemplateSections(template: meeting.insightTemplate, sections: meeting.templateSections),
            transcriptEditedAt: meeting.transcriptEditedAt,
            transcriptRevision: meeting.hasTranscriptEdits ? meeting.transcriptRevision : nil,
            insightsStale: false
        )
    }

    var dictionary: [String: Any] {
        var result: [String: Any] = [
            "title": title,
            "started_at": startedAt,
            "duration_text": durationText,
            "discussion_flow": discussionFlow,
            "action_items": actionItems,
            "key_decisions": keyDecisions,
            "topics": topics,
            "meddpicc": meddpicc,
        ]
        if let endedAt { result["ended_at"] = endedAt }
        if let summary { result["summary"] = summary }
        if let notes { result["notes"] = notes }
        if let template { result["template"] = template.dictionary }
        if let transcriptEditedAt {
            result["transcript_edited_at"] = ISO8601DateFormatter().string(from: transcriptEditedAt)
        }
        if let transcriptRevision {
            result["transcript_revision"] = transcriptRevision
        }
        result["insights_stale"] = insightsStale
        return result
    }
}

// MARK: - Managed Insights Response

/// Meta from backend insights response. When degraded is true, client must NOT advance ack cursor.
struct ManagedInsightsMeta: Codable {
    let degraded: Bool
    let fallbackReason: String?
    let requestSeq: Int?

    enum CodingKeys: String, CodingKey {
        case degraded
        case fallbackReason = "fallback_reason"
        case requestSeq = "request_seq"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        degraded = try container.decodeIfPresent(Bool.self, forKey: .degraded) ?? false
        fallbackReason = try container.decodeIfPresent(String.self, forKey: .fallbackReason)
        requestSeq = try container.decodeIfPresent(Int.self, forKey: .requestSeq)
    }
}

/// Mirrors the InsightsService.LiveInsights structure but is Codable for backend responses.
struct ManagedInsightsResponse: Codable {
    let summary: String
    let actionItems: [String]
    let topics: [String]
    let discussionFlow: [String]
    let title: String?
    let metrics: String?
    let economicBuyer: String?
    let decisionCriteria: String?
    let decisionProcess: String?
    let paperProcess: String?
    let identifiedPain: String?
    let champion: String?
    let competition: String?
    let questions: [SuggestedQuestion]
    let docs: [DocPlaybookCard]
    let templateID: String?
    let templateSections: [String: String?]?
    let meta: ManagedInsightsMeta?

    enum CodingKeys: String, CodingKey {
        case summary
        case actionItems = "action_items"
        case topics
        case discussionFlow = "discussion_flow"
        case title
        case metrics
        case economicBuyer = "economic_buyer"
        case decisionCriteria = "decision_criteria"
        case decisionProcess = "decision_process"
        case paperProcess = "paper_process"
        case identifiedPain = "identified_pain"
        case champion
        case competition
        case questions
        case docs
        case templateID = "template_id"
        case templateSections = "template_sections"
        case meta
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        actionItems = try container.decodeIfPresent([String].self, forKey: .actionItems) ?? []
        topics = try container.decodeIfPresent([String].self, forKey: .topics) ?? []
        discussionFlow = try container.decodeIfPresent([String].self, forKey: .discussionFlow) ?? []
        title = try container.decodeIfPresent(String.self, forKey: .title)
        metrics = try container.decodeIfPresent(String.self, forKey: .metrics)
        economicBuyer = try container.decodeIfPresent(String.self, forKey: .economicBuyer)
        decisionCriteria = try container.decodeIfPresent(String.self, forKey: .decisionCriteria)
        decisionProcess = try container.decodeIfPresent(String.self, forKey: .decisionProcess)
        paperProcess = try container.decodeIfPresent(String.self, forKey: .paperProcess)
        identifiedPain = try container.decodeIfPresent(String.self, forKey: .identifiedPain)
        champion = try container.decodeIfPresent(String.self, forKey: .champion)
        competition = try container.decodeIfPresent(String.self, forKey: .competition)
        questions = try container.decodeIfPresent([SuggestedQuestion].self, forKey: .questions) ?? []
        docs = try container.decodeIfPresent([DocPlaybookCard].self, forKey: .docs) ?? []
        templateID = try container.decodeIfPresent(String.self, forKey: .templateID)
        templateSections = try container.decodeIfPresent([String: String?].self, forKey: .templateSections)
        meta = try container.decodeIfPresent(ManagedInsightsMeta.self, forKey: .meta)
    }
    
    func toLiveInsights(template: InsightTemplate? = nil) -> InsightsService.LiveInsights {
        InsightsService.LiveInsights(
            summary: summary,
            actionItems: actionItems,
            topics: topics,
            discussionFlow: discussionFlow,
            suggestedTitle: title,
            metrics: metrics,
            economicBuyer: economicBuyer,
            decisionCriteria: decisionCriteria,
            decisionProcess: decisionProcess,
            paperProcess: paperProcess,
            identifiedPain: identifiedPain,
            champion: champion,
            competition: competition,
            questions: questions,
            docs: docs,
            templateID: templateID ?? template?.id,
            templateSections: template.map {
                InsightTemplateSections.normalize(templateSections ?? [:], for: $0)
            } ?? [:]
        )
    }
}

/// Backend response for `mode: "docs"` on `/api/insights`.
struct ManagedDocsPlaybookResponse: Codable {
    let docs: [DocPlaybookCard]
    let meta: ManagedInsightsMeta?

    enum CodingKeys: String, CodingKey {
        case docs
        case meta
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        docs = try container.decodeIfPresent([DocPlaybookCard].self, forKey: .docs) ?? []
        meta = try container.decodeIfPresent(ManagedInsightsMeta.self, forKey: .meta)
    }
}

/// Backend response for `mode: "docs_topics"`. Older deployments that don't know
/// this mode return no `topics` and decode to an empty list.
struct ManagedDocsTopicsResponse: Codable {
    let topics: [String]
    let meta: ManagedInsightsMeta?

    enum CodingKeys: String, CodingKey {
        case topics
        case meta
    }

    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            topics = []
            meta = nil
            return
        }
        topics = (try? container.decodeIfPresent([String].self, forKey: .topics)) ?? nil ?? []
        meta = (try? container.decodeIfPresent(ManagedInsightsMeta.self, forKey: .meta)) ?? nil
    }
}

/// Backend response for `mode: "speaker_names"` on `/api/insights`.
/// Older backend deployments that don't know about this mode may return `{}` or a standard
/// insights response — in both cases we decode to an empty `speakers` map and no-op.
struct ManagedSpeakerNamesResponse: Decodable {
    let speakers: [String: String]

    enum CodingKeys: String, CodingKey {
        case speakers
    }

    init(from decoder: Decoder) throws {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        if let map = try? container?.decodeIfPresent([String: String].self, forKey: .speakers) {
            speakers = map
        } else {
            speakers = [:]
        }
    }
}

/// Sends a request only if a permission still holds at the moment it leaves the device.
///
/// The check and the start of the network task happen in one step on the main actor, with
/// no suspension between them, so the permission cannot change in the gap. With no gate
/// this is `session.data(for:)`.
enum GatedDispatch {
    static func data(for request: URLRequest, session: URLSession,
                     mayDispatch: (@MainActor @Sendable () -> Bool)?) async throws -> (Data, URLResponse) {
        guard let mayDispatch else { return try await session.data(for: request) }
        return try await gated(request, session: session, mayDispatch: mayDispatch)
    }

    @MainActor
    private static func gated(_ request: URLRequest, session: URLSession,
                              mayDispatch: @MainActor @Sendable () -> Bool) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        // From here to `resume()` nothing suspends: the answer below is still true when
        // the request starts.
        guard mayDispatch() else { throw CancellationError() }
        let pending = Pending()
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                pending.finish(.failure((error as? URLError)?.code == .cancelled ? CancellationError() : error))
            } else if let data, let response {
                pending.finish(.success((data, response)))
            } else {
                pending.finish(.failure(URLError(.badServerResponse)))
            }
        }
        task.resume()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { pending.wait($0) }
        } onCancel: {
            task.cancel()
        }
    }

    /// The task's outcome, whichever of "finished" and "someone is waiting" comes first.
    private final class Pending: @unchecked Sendable {
        private let lock = NSLock()
        private var result: Result<(Data, URLResponse), Error>?
        private var waiter: CheckedContinuation<(Data, URLResponse), Error>?

        func finish(_ outcome: Result<(Data, URLResponse), Error>) {
            lock.lock()
            guard result == nil else { lock.unlock(); return }
            result = outcome
            let waiting = waiter
            waiter = nil
            lock.unlock()
            waiting?.resume(with: outcome)
        }

        func wait(_ continuation: CheckedContinuation<(Data, URLResponse), Error>) {
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}

/// Complimentary Pro as the last usage answer described it.
struct CompProStatus: Equatable {
    /// When the grant ends. Nil when the server's date could not be read.
    let until: Date?

    /// The answer is older than the grant: it has ended. Settings then shows the free plan
    /// with its upgrade path, and the plan is read again.
    func hasEnded(now: Date = Date()) -> Bool {
        guard let until else { return false }
        return now >= until
    }
}

/// Plan wording shared by Mac and iOS Settings.
enum PlanCopy {
    /// Under the plan row for complimentary Pro: there is no subscription and no charge.
    static let compCaption = "Added by miniti. Nothing to pay."

    private static func day(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }

    /// "Pro until 31 Dec 2026" in the reader's own date style and time zone, or plain "Pro"
    /// when the date is unknown. For a grant that is still running.
    static func compPlan(_ comp: CompProStatus, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let until = comp.until else { return "Pro" }
        return "Pro until \(day(until, locale: locale, timeZone: timeZone))"
    }

    /// The line under the mode picker for a grant that is still running.
    static func compSummary(_ comp: CompProStatus, minutesLimit: Int, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard comp.until != nil else { return "Pro, added by miniti. \(minutesLimit) minutes per month." }
        return "\(compPlan(comp, locale: locale, timeZone: timeZone)). \(minutesLimit) minutes per month."
    }

    /// Under the free plan row once a grant's date has passed.
    static func compEnded(_ comp: CompProStatus, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        guard let until = comp.until else { return "Complimentary Pro has ended." }
        return "Complimentary Pro ended \(day(until, locale: locale, timeZone: timeZone))."
    }
}
