import Foundation

// The API client is the app's only door to a sync backend. Everything it reads back from the
// network is external data, so every unexpected response is handled as an error and never
// asserted. Requests carry explicit timeouts and cache policies so that a Foundation default
// changing cannot change what the app sends.

enum HTTPStatusClassification: Equatable {
    case accepted
    case authError
    case transient
    case permanent
}

// Defer this part without holding up unrelated exports. A later sync can retry it.
enum RouteAcknowledgementError: LocalizedError {
    case pending, ignored, withdrawn, unconfirmed

    var errorDescription: String? {
        switch self {
        case .pending: "Route waiting for the backend. Part kept for retry."
        case .ignored: "Route declined by the backend. Part kept for retry."
        case .withdrawn: "Backend reports a withdrawn route. Part kept for reconciliation."
        case .unconfirmed: "Route retention unconfirmed. Part kept for retry."
        }
    }
}

enum APIClientError: LocalizedError, Equatable {
    case noStorageDestination
    case invalidBackendURL
    case missingBackendURL
    case missingToken
    case authRejected
    case paymentRequired
    case routeEndpointUnsupported
    case transientFailure(String)
    case serverRejected(Int)
    case invalidResponse

    var userMessage: String {
        switch self {
        case .noStorageDestination:
            "Choose where to store your health data before syncing."
        case .invalidBackendURL:
            "Enter a valid backend URL."
        case .missingBackendURL:
            "Backend URL is required before syncing."
        case .missingToken:
            "Auth token is required before syncing."
        case .authRejected:
            "The saved backend token was rejected. For hosted storage, create hosted storage "
                + "again; for your own backend, update the auth token."
        case .paymentRequired:
            "Hosted storage requires an active subscription ($5/month or $15/year). "
                + "Open Settings to subscribe."
        case .routeEndpointUnsupported:
            "This backend does not support workout routes. Route sync is disabled for this "
                + "destination until the app is updated."
        case let .transientFailure(message):
            message.isEmpty ? "Network unavailable or server temporarily unavailable." : message
        case let .serverRejected(statusCode):
            "The backend rejected the sync request with status \(statusCode)."
        case .invalidResponse:
            "The backend returned an invalid response."
        }
    }

    var errorDescription: String? {
        userMessage
    }
}

struct UploadConfiguration: Equatable {
    let baseURL: String
    let token: String
    let deviceID: String
    let appVersion: String

    /// Identifies the upload destination; queued batches only upload to the destination they
    /// were queued for.
    var destination: String { Self.destinationKey(for: baseURL) }
    var workoutRouteCapabilityVersion: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(appVersion)+\(build)"
    }

    static func destinationKey(for baseURL: String) -> String {
        guard let url = try? APIClient.validatedRootURL(from: baseURL) else { return "" }
        let key = url.absoluteString
        return key.hasSuffix("/") ? String(key.dropLast()) : key
    }

    static func host(of destination: String) -> String {
        URL(string: destination)?.host ?? "an unknown destination"
    }
}

struct HostedWorkspaceProvisioningResponse: Codable, Equatable {
    let workspaceID: String
    let backendURL: String
    let ingestToken: String
    let agentEndpoint: String
    let agentToken: String

    private enum CodingKeys: String, CodingKey {
        case workspaceID = "workspace_id"
        case backendURL = "backend_url"
        case ingestToken = "ingest_token"
        case agentEndpoint = "agent_endpoint"
        case agentToken = "agent_token"
    }
}

struct HostedAgentTokenRefreshResponse: Codable, Equatable {
    let workspaceID: String
    let agentEndpoint: String
    let agentToken: String

    private enum CodingKeys: String, CodingKey {
        case workspaceID = "workspace_id"
        case agentEndpoint = "agent_endpoint"
        case agentToken = "agent_token"
    }
}

struct HostedWorkspaceProvisioningRequest: Codable {
    let label: String?
}

enum HostedBillingPlanSlug: String, CaseIterable, Codable, Identifiable, Equatable {
    case hostedMonthly = "hosted_monthly"
    case hostedYearly = "hosted_yearly"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hostedMonthly: "Monthly"
        case .hostedYearly: "Annual"
        }
    }

    var priceLabel: String {
        switch self {
        case .hostedMonthly: "$5/month"
        case .hostedYearly: "$15/year"
        }
    }

    var detailLabel: String {
        switch self {
        case .hostedMonthly: "Billed monthly"
        case .hostedYearly: "Save 75% vs monthly"
        }
    }

    var appleProductID: String {
        switch self {
        case .hostedMonthly: "monthly"
        case .hostedYearly: "yearly_hosted_storage"
        }
    }

    static let allAppleProductIDs = Set(allCases.map(\.appleProductID)).union([
        "com.megabyte0x.HealthSync.plus.yearly",
        "com.megabyte0x.HealthSync.plus.lifetime",
    ])
}

enum HostedBillingStatusValue: String, Codable, Equatable {
    case unpaid
    case grace
    case active
    case pastDue = "past_due"
    case onHold = "on_hold"
    case paused
    case cancelled
    case expired
}

struct HostedBillingPlan: Codable, Equatable, Identifiable {
    let slug: HostedBillingPlanSlug
    let name: String
    let priceCents: Int
    let currency: String
    let interval: String
    let displayPrice: String
    let appleProductID: String?

    var id: String { slug.rawValue }

    private enum CodingKeys: String, CodingKey {
        case slug
        case name
        case priceCents = "price_cents"
        case currency
        case interval
        case displayPrice = "display_price"
        case appleProductID = "apple_product_id"
    }
}

struct HostedBillingStatusResponse: Codable, Equatable {
    let workspaceID: String
    let enforcementMode: String
    let accessAllowed: Bool
    let billingStatus: HostedBillingStatusValue
    let billingProvider: String?
    let planSlug: HostedBillingPlanSlug?
    let graceEndsAt: String?
    let currentPeriodEnd: String?
    let cancelAtPeriodEnd: Bool
    let hasCustomerPortal: Bool
    let plans: [HostedBillingPlan]

    private enum CodingKeys: String, CodingKey {
        case workspaceID = "workspace_id"
        case enforcementMode = "enforcement_mode"
        case accessAllowed = "access_allowed"
        case billingStatus = "billing_status"
        case billingProvider = "billing_provider"
        case planSlug = "plan_slug"
        case graceEndsAt = "grace_ends_at"
        case currentPeriodEnd = "current_period_end"
        case cancelAtPeriodEnd = "cancel_at_period_end"
        case hasCustomerPortal = "has_customer_portal"
        case plans
    }
}

struct AppleBillingTransactionRequest: Codable {
    let signedTransaction: String

    private enum CodingKeys: String, CodingKey {
        case signedTransaction = "signed_transaction"
    }
}

struct AppleHostedPlanResponse: Codable, Equatable {
    let state: String
    let paywallEnforced: Bool?
    let accessAllowed: Bool?
    let plusExpiresAt: String?

    private enum CodingKeys: String, CodingKey {
        case state
        case paywallEnforced = "paywall_enforced"
        case accessAllowed = "access_allowed"
        case plusExpiresAt = "plus_expires_at"
    }
}

protocol SyncUploading {
    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult
}

protocol WorkoutRouteUploading {
    func upload(routeBatch: WorkoutRouteBatch, configuration: UploadConfiguration) async throws
}

final class APIClient: SyncUploading, WorkoutRouteUploading {
    /// How long a health sync request may take. Batches hold at most a hundred records.
    static let syncRequestTimeoutSeconds: TimeInterval = 20
    /// How long a workout route request may take. Route parts carry many points, so they get
    /// more time than a health batch.
    static let workoutRouteRequestTimeoutSeconds: TimeInterval = 30
    /// How long a hosted workspace request may take.
    static let hostedRequestTimeoutSeconds: TimeInterval = 20
    /// The most attempts any caller in this app asks for. The retry backoff doubles per attempt,
    /// so a larger number would keep a sync waiting for minutes.
    static let uploadAttemptsMax = 3
    /// The first retry waits this long; each later retry waits twice as long as the one before.
    private static let retryDelayBaseNanoseconds: Double = 250_000_000
    private static let networkUnavailableMessage =
        "Network unavailable or server temporarily unavailable."

    private let session: URLSession
    private let maxAttempts: Int

    /// The default session is the shared one, whose configuration Foundation owns: requests set
    /// their own timeouts and cache policies, so they do not depend on its defaults.
    init(session: URLSession = .shared, maxAttempts: Int = 3) {
        self.session = session
        self.maxAttempts = max(1, maxAttempts)
        assert(maxAttempts <= APIClient.uploadAttemptsMax, "Callers ask for at most three.")
        assert(self.maxAttempts >= 1, "Every upload makes at least one attempt.")
    }

    static func classify(statusCode: Int) -> HTTPStatusClassification {
        switch statusCode {
        case 200, 201, 202:
            .accepted
        case 401, 403:
            .authError
        case 429, 500...599:
            .transient
        default:
            .permanent
        }
    }

    static func networkFailureMessage(for error: URLError) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost:
            "This iPhone lost network access. Check Wi-Fi or cellular and try again."
        case .cannotFindHost, .dnsLookupFailed:
            "Cannot find the backend host. Check the backend URL."
        case .cannotConnectToHost, .secureConnectionFailed:
            "Cannot connect to the backend. Check that the server is running and reachable from "
                + "this iPhone."
        case .timedOut:
            "The backend connection timed out. Check the server and network, then try again."
        case .appTransportSecurityRequiresSecureConnection:
            "iOS blocked this connection. Use HTTPS for production, or a reachable LAN HTTP URL "
                + "for local testing."
        default:
            networkUnavailableMessage
        }
    }

    static func makeSyncRequest(
        baseURL: String,
        token: String,
        deviceID: String,
        appVersion: String,
        payload: SyncPayload
    ) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw APIClientError.missingToken }
        let rootURL = try validatedRootURL(from: baseURL)

        let endpoint = rootURL
            .appendingPathComponent("api")
            .appendingPathComponent("apple-health")
            .appendingPathComponent("sync")
        var request = postRequest(url: endpoint, timeoutSeconds: syncRequestTimeoutSeconds)
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")
        request.setValue(appVersion, forHTTPHeaderField: "X-App-Version")
        request.httpBody = try PayloadJSON.encoder.encode(payload)
        assert(request.httpBody != nil, "A sync request always carries its payload.")
        return request
    }

    static func makeWorkoutRouteRequest(
        baseURL: String,
        token: String,
        appVersion: String,
        payload: WorkoutRouteUploadPayload
    ) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw APIClientError.missingToken }
        let endpoint = try validatedRootURL(from: baseURL)
            .appendingPathComponent("api")
            .appendingPathComponent("apple-health")
            .appendingPathComponent("routes")
        var request = postRequest(url: endpoint, timeoutSeconds: workoutRouteRequestTimeoutSeconds)
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(payload.deviceID, forHTTPHeaderField: "X-Device-Id")
        request.setValue(appVersion, forHTTPHeaderField: "X-App-Version")
        request.httpBody = try PayloadJSON.encoder.encode(payload)
        // Only negotiate for data parts. A deletion has no retained part to acknowledge.
        if payload.part != nil {
            request.setValue("1", forHTTPHeaderField: "X-Route-Ack")
        }
        assert(request.httpBody != nil, "A route request always carries its payload.")
        return request
    }

    static func makeHostedWorkspaceRequest(baseURL: String, label: String?) throws -> URLRequest {
        let rootURL = try validatedRootURL(from: baseURL)
        let endpoint = rootURL
            .appendingPathComponent("api")
            .appendingPathComponent("hosted")
            .appendingPathComponent("workspaces")

        var request = postRequest(url: endpoint, timeoutSeconds: hostedRequestTimeoutSeconds)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try hostedRequestEncoder().encode(
            HostedWorkspaceProvisioningRequest(label: label)
        )
        return request
    }

    static func makeHostedAgentTokenRefreshRequest(
        baseURL: String, token: String
    ) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw APIClientError.missingToken }
        let rootURL = try validatedRootURL(from: baseURL)
        let endpoint = rootURL
            .appendingPathComponent("api")
            .appendingPathComponent("hosted")
            .appendingPathComponent("agent-token")

        var request = postRequest(url: endpoint, timeoutSeconds: hostedRequestTimeoutSeconds)
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        assert(request.httpBody == nil, "A token refresh sends no body.")
        return request
    }

    static func makeHostedWorkspaceResetRequest(
        baseURL: String, token: String, label: String?
    ) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw APIClientError.missingToken }
        let rootURL = try validatedRootURL(from: baseURL)
        let endpoint = rootURL
            .appendingPathComponent("api")
            .appendingPathComponent("hosted")
            .appendingPathComponent("workspaces")
            .appendingPathComponent("reset")

        var request = postRequest(url: endpoint, timeoutSeconds: hostedRequestTimeoutSeconds)
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try hostedRequestEncoder().encode(
            HostedWorkspaceProvisioningRequest(label: label)
        )
        return request
    }

    static func makeHostedBillingStatusRequest(
        baseURL: String, token: String
    ) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw APIClientError.missingToken }
        let endpoint = try validatedRootURL(from: baseURL)
            .appendingPathComponent("api")
            .appendingPathComponent("hosted")
            .appendingPathComponent("billing")
            .appendingPathComponent("status")

        var request = URLRequest(
            url: endpoint,
            cachePolicy: .useProtocolCachePolicy,
            timeoutInterval: hostedRequestTimeoutSeconds
        )
        request.httpMethod = "GET"
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    static func makeAppleBillingTransactionRequest(
        baseURL: String, token: String, signedTransaction: String
    ) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw APIClientError.missingToken }
        let endpoint = try validatedRootURL(from: baseURL)
            .appendingPathComponent("api")
            .appendingPathComponent("billing")
            .appendingPathComponent("apple")
            .appendingPathComponent("transaction")

        var request = postRequest(url: endpoint, timeoutSeconds: hostedRequestTimeoutSeconds)
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try hostedRequestEncoder().encode(
            AppleBillingTransactionRequest(signedTransaction: signedTransaction)
        )
        return request
    }

    static func makeHostedLicenseRedemptionRequest(
        baseURL: String, token: String, licenseKey: String
    ) throws -> URLRequest {
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else { throw APIClientError.missingToken }
        let endpoint = try validatedRootURL(from: baseURL)
            .appendingPathComponent("api")
            .appendingPathComponent("hosted")
            .appendingPathComponent("billing")
            .appendingPathComponent("redeem-license")
        var request = postRequest(url: endpoint, timeoutSeconds: hostedRequestTimeoutSeconds)
        request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try hostedRequestEncoder().encode(["license_key": licenseKey])
        return request
    }

    /// Builds a POST request with an explicit cache policy and timeout. The cache policy is the
    /// protocol default, written out so that the request never depends on Foundation's default.
    private static func postRequest(url: URL, timeoutSeconds: TimeInterval) -> URLRequest {
        assert(timeoutSeconds > 0, "Every request has a positive timeout.")
        var request = URLRequest(
            url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: timeoutSeconds
        )
        request.httpMethod = "POST"
        assert(request.timeoutInterval == timeoutSeconds, "The request keeps its timeout.")
        return request
    }

    /// The hosted workspace requests use the plain JSON encoder settings, written out so that a
    /// Foundation default changing cannot change the body the hosted API receives.
    private static func hostedRequestEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = []
        encoder.keyEncodingStrategy = .useDefaultKeys
        encoder.dateEncodingStrategy = .deferredToDate
        encoder.dataEncodingStrategy = .base64
        encoder.nonConformingFloatEncodingStrategy = .throw
        return encoder
    }

    /// Responses use the plain JSON decoder settings, written out for the same reason. The
    /// response types map their snake case keys with coding keys, not with a strategy.
    private static func responseDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        decoder.dateDecodingStrategy = .deferredToDate
        decoder.dataDecodingStrategy = .base64
        decoder.nonConformingFloatDecodingStrategy = .throw
        return decoder
    }

    func upload(batch: SyncBatch, configuration: UploadConfiguration) async throws -> UploadResult {
        let request = try Self.makeSyncRequest(
            baseURL: configuration.baseURL,
            token: configuration.token,
            deviceID: configuration.deviceID,
            appVersion: configuration.appVersion,
            payload: batch.payload
        )
        assert(maxAttempts >= 1, "Every upload makes at least one attempt.")
        var lastTransientError = APIClientError.transientFailure(Self.networkUnavailableMessage)
        // The loop is bounded by maxAttempts, which callers keep at most uploadAttemptsMax.
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(for: request)
                return try Self.uploadResult(data: data, response: response, batch: batch)
            } catch {
                lastTransientError = try Self.retryableFailure(from: error)
            }
            if attempt < maxAttempts - 1 {
                try await sleepBeforeRetry(attempt: attempt)
            }
        }
        throw lastTransientError
    }

    func upload(routeBatch: WorkoutRouteBatch, configuration: UploadConfiguration) async throws {
        let request = try Self.makeWorkoutRouteRequest(
            baseURL: configuration.baseURL,
            token: configuration.token,
            appVersion: configuration.appVersion,
            payload: routeBatch.payload
        )
        assert(maxAttempts >= 1, "Every upload makes at least one attempt.")
        var lastTransientError = APIClientError.transientFailure(Self.networkUnavailableMessage)
        // The loop is bounded by maxAttempts, which callers keep at most uploadAttemptsMax.
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            do {
                let (data, response) = try await session.data(for: request)
                try Self.checkWorkoutRouteResponse(
                    response, data: data, payload: routeBatch.payload
                )
                return
            } catch let error as RouteAcknowledgementError {
                throw error
            } catch {
                lastTransientError = try Self.retryableFailure(from: error)
            }
            if attempt < maxAttempts - 1 {
                try await sleepBeforeRetry(attempt: attempt)
            }
        }
        throw lastTransientError
    }

    /// Reads one sync response. Returns the result when the backend accepted the batch, and
    /// throws otherwise: a transient failure for a status worth retrying, and a final error for
    /// the rest. An accepted status whose body does not decode is a final invalid response: the
    /// backend may already have stored the batch, so sending it twice more in a row only repeats
    /// that work. The batch stays pending, and the next sync sends it once, where the backend
    /// counts its records as duplicates.
    private static func uploadResult(
        data: Data, response: URLResponse, batch: SyncBatch
    ) throws -> UploadResult {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIClientError.invalidResponse
        }
        if httpResponse.statusCode == 402 {
            throw APIClientError.paymentRequired
        }
        switch classify(statusCode: httpResponse.statusCode) {
        case .accepted:
            if data.isEmpty {
                return UploadResult(
                    ok: true,
                    received: batch.payload.metrics.count + batch.payload.workouts.count,
                    duplicates: 0
                )
            }
            do {
                return try responseDecoder().decode(UploadResult.self, from: data)
            } catch {
                throw APIClientError.invalidResponse
            }
        case .authError:
            throw APIClientError.authRejected
        case .permanent:
            throw APIClientError.serverRejected(httpResponse.statusCode)
        case .transient:
            throw serverUnavailableFailure(statusCode: httpResponse.statusCode)
        }
    }

    private struct RouteReceipt: Decodable {
        let routeAck: Int
        let exportId: UUID
        let part: Int
        let outcome: String
        let retained: Bool
    }

    private static func checkRouteReceipt(
        _ data: Data, status: Int, payload: WorkoutRouteUploadPayload
    ) throws {
        // Older endpoints acknowledge by status alone or return ordinary upload counts.
        guard let part = payload.part, !data.isEmpty else { return }
        guard let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            if status == 503 { return }
            throw RouteAcknowledgementError.unconfirmed
        }
        let keys: Set<String> = ["route_ack", "export_id", "part", "outcome", "retained"]
        if keys.subtracting(["export_id"]).isDisjoint(with: fields.keys) {
            if let export = fields["export_id"] {
                guard let id = export as? String, UUID(uuidString: id) == payload.exportID,
                      fields["ok"] as? Bool == true, fields["received"] != nil
                else { throw RouteAcknowledgementError.unconfirmed }
            }
            if let ignored = fields["ignored"], (ignored as? Int) != 0 {
                throw RouteAcknowledgementError.ignored
            }
            if let ok = fields["ok"], (ok as? Bool) != true {
                throw RouteAcknowledgementError.unconfirmed
            }
            return
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        // The v1 object is flat with five scalar fields. Reject duplicate keys too,
        // since Foundation may otherwise choose one of two contradictory values.
        guard keys == Set(fields.keys),
              data.filter({ $0 == 0x3A }).count == keys.count,
              let receipt = try? decoder.decode(RouteReceipt.self, from: data),
              receipt.routeAck == 1, receipt.exportId == payload.exportID,
              receipt.part == part
        else { throw RouteAcknowledgementError.unconfirmed }
        switch (status, receipt.retained, receipt.outcome) {
        case (200, true, "partial"), (200, true, "complete"), (200, true, "duplicate"):
            return // Only this part can be retired, even on complete.
        case (503, false, "pending_parent"), (503, false, "temporary_failure"):
            throw RouteAcknowledgementError.pending
        case (200, false, "withdrawn"):
            throw RouteAcknowledgementError.withdrawn
        case (200, false, "ignored"), (200, false, "rejected"):
            throw RouteAcknowledgementError.ignored
        default:
            throw RouteAcknowledgementError.unconfirmed
        }
    }

    /// Checks one route response. Returns when the backend accepted the route part and throws
    /// the same errors as a sync response otherwise. A 404 means that the backend predates
    /// workout routes, which stops route sync rather than retrying.
    static func checkWorkoutRouteResponse(
        _ response: URLResponse, data: Data, payload: WorkoutRouteUploadPayload
    ) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIClientError.invalidResponse
        }
        if httpResponse.statusCode == 404 {
            throw APIClientError.routeEndpointUnsupported
        }
        if httpResponse.statusCode == 402 {
            throw APIClientError.paymentRequired
        }
        if httpResponse.statusCode == 503 {
            try checkRouteReceipt(data, status: 503, payload: payload)
        }
        switch classify(statusCode: httpResponse.statusCode) {
        case .accepted:
            try checkRouteReceipt(data, status: httpResponse.statusCode, payload: payload)
        case .authError:
            throw APIClientError.authRejected
        case .permanent:
            throw APIClientError.serverRejected(httpResponse.statusCode)
        case .transient:
            throw serverUnavailableFailure(statusCode: httpResponse.statusCode)
        }
    }

    private static func serverUnavailableFailure(statusCode: Int) -> APIClientError {
        assert(classify(statusCode: statusCode) == .transient, "Only retryable statuses get here.")
        return .transientFailure("Server temporarily unavailable (\(statusCode)).")
    }

    /// Sorts an error from one attempt. Returns the transient failure to remember when the
    /// attempt is worth retrying, and throws the error when it is final or a cancellation.
    private static func retryableFailure(from error: Error) throws -> APIClientError {
        if error is CancellationError {
            throw CancellationError()
        }
        if let apiError = error as? APIClientError {
            switch apiError {
            case .authRejected, .paymentRequired, .routeEndpointUnsupported, .serverRejected,
                 .noStorageDestination, .invalidBackendURL, .missingBackendURL, .missingToken,
                 .invalidResponse:
                throw apiError
            case .transientFailure:
                return apiError
            }
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                throw CancellationError()
            }
            return .transientFailure(networkFailureMessage(for: urlError))
        }
        return .transientFailure(networkUnavailableMessage)
    }

    func provisionHostedWorkspace(
        baseURL: String, label: String?
    ) async throws -> HostedWorkspaceProvisioningResponse {
        let request = try Self.makeHostedWorkspaceRequest(baseURL: baseURL, label: label)
        return try await hostedResponse(HostedWorkspaceProvisioningResponse.self, for: request)
    }

    func refreshHostedAgentToken(
        baseURL: String, token: String
    ) async throws -> HostedAgentTokenRefreshResponse {
        let request = try Self.makeHostedAgentTokenRefreshRequest(baseURL: baseURL, token: token)
        return try await hostedResponse(HostedAgentTokenRefreshResponse.self, for: request)
    }

    func resetHostedWorkspace(
        baseURL: String, token: String, label: String?
    ) async throws -> HostedWorkspaceProvisioningResponse {
        let request = try Self.makeHostedWorkspaceResetRequest(
            baseURL: baseURL, token: token, label: label
        )
        return try await hostedResponse(HostedWorkspaceProvisioningResponse.self, for: request)
    }

    func fetchHostedBillingStatus(
        baseURL: String, token: String
    ) async throws -> HostedBillingStatusResponse {
        let request = try Self.makeHostedBillingStatusRequest(baseURL: baseURL, token: token)
        return try await hostedResponse(HostedBillingStatusResponse.self, for: request)
    }

    func submitAppleBillingTransaction(
        baseURL: String, token: String, signedTransaction: String
    ) async throws -> AppleHostedPlanResponse {
        let request = try Self.makeAppleBillingTransactionRequest(
            baseURL: baseURL, token: token, signedTransaction: signedTransaction
        )
        return try await hostedResponse(AppleHostedPlanResponse.self, for: request)
    }

    func redeemHostedLicense(
        baseURL: String, token: String, licenseKey: String
    ) async throws -> HostedBillingStatusResponse {
        let request = try Self.makeHostedLicenseRedemptionRequest(
            baseURL: baseURL, token: token, licenseKey: licenseKey
        )
        return try await hostedResponse(HostedBillingStatusResponse.self, for: request)
    }

    /// Sends one hosted workspace request once, without retries, and decodes the response. A
    /// body that does not decode is an invalid response, and every non-accepted status other
    /// than an auth error is a rejection with its status code.
    private func hostedResponse<Response: Decodable>(
        _ responseType: Response.Type, for request: URLRequest
    ) async throws -> Response {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw APIClientError.invalidResponse
        }

        if httpResponse.statusCode == 402 {
            throw APIClientError.paymentRequired
        }
        switch Self.classify(statusCode: httpResponse.statusCode) {
        case .accepted:
            do {
                return try Self.responseDecoder().decode(responseType, from: data)
            } catch {
                throw APIClientError.invalidResponse
            }
        case .authError:
            throw APIClientError.authRejected
        case .transient, .permanent:
            throw APIClientError.serverRejected(httpResponse.statusCode)
        }
    }

    private func sleepBeforeRetry(attempt: Int) async throws {
        assert(attempt >= 0, "Attempts count from zero.")
        assert(attempt < maxAttempts - 1, "The last attempt never sleeps.")
        let delay = UInt64(pow(2.0, Double(attempt)) * Self.retryDelayBaseNanoseconds)
        try await Task.sleep(nanoseconds: delay)
    }

    static func validatedRootURL(from baseURL: String) throws -> URL {
        let trimmedURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { throw APIClientError.missingBackendURL }
        guard
            let rootURL = URL(string: trimmedURL),
            let scheme = rootURL.scheme?.lowercased(),
            ["http", "https"].contains(scheme),
            rootURL.host != nil
        else {
            throw APIClientError.invalidBackendURL
        }
        return rootURL
    }
}
