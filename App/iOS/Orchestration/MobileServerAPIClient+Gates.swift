import CryptoKit
import Foundation
import SSHMonCore
import SSHMonShared

/// Wire body for `POST /api/v1/gates/{id}/decide` signed with the device's registered Ed25519 key.
public struct SignedDecisionGatePayload: Codable, Equatable, Sendable {
    public var gateId: String
    public var allow: Bool
    public var selectedOption: String
    public var nonce: String
    public var decidedAtUnixMs: Int64
    public var actorDeviceId: String
    public var signature: String
    public var source: String
    public var reason: String?

    public init(
        gateId: String,
        allow: Bool,
        selectedOption: String = "",
        nonce: String,
        decidedAtUnixMs: Int64,
        actorDeviceId: String,
        signature: String,
        source: String = CanonicalDecisionSource.userMobile.rawValue,
        reason: String? = nil
    ) {
        self.gateId = gateId
        self.allow = allow
        self.selectedOption = selectedOption
        self.nonce = nonce
        self.decidedAtUnixMs = decidedAtUnixMs
        self.actorDeviceId = actorDeviceId
        self.signature = signature
        self.source = source
        self.reason = reason
    }
}

/// Wire response returned by `GET /api/v1/gates/pending` (optionally carrying active runs & AIOps cards).
public struct PendingDecisionGatesResponse: Decodable, Sendable {
    public var gates: [DecisionGateRecord]
    public var runs: [DAGRunRecord]
    public var aiopsCards: [AIOpsDiagnosticCard]

    private enum CodingKeys: String, CodingKey {
        case gates, runs, aiopsCards, cards, incidents
    }

    public init(
        gates: [DecisionGateRecord] = [],
        runs: [DAGRunRecord] = [],
        aiopsCards: [AIOpsDiagnosticCard] = []
    ) {
        self.gates = gates
        self.runs = runs
        self.aiopsCards = aiopsCards
    }

    public init(from decoder: Decoder) throws {
        if let rawArray = try? decoder.singleValueContainer().decode([DecisionGateRecord].self) {
            self.gates = rawArray
            self.runs = []
            self.aiopsCards = []
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.gates = try c.decodeIfPresent([DecisionGateRecord].self, forKey: .gates) ?? []
        self.runs = (try? c.decodeIfPresent([DAGRunRecord].self, forKey: .runs)) ?? []
        var mergedCards = (try? c.decodeIfPresent([AIOpsDiagnosticCard].self, forKey: .aiopsCards))
            ?? (try? c.decodeIfPresent([AIOpsDiagnosticCard].self, forKey: .cards))
            ?? []
        let incidents = (try? c.decodeIfPresent([AIOpsIncidentRecord].self, forKey: .incidents)) ?? []
        var seen = Set(mergedCards.map(\.id))
        for incident in incidents {
            if let card = incident.card, seen.insert(card.id).inserted {
                mergedCards.append(card)
            }
        }
        self.aiopsCards = mergedCards
    }
}

/// Additional wire-parity errors matching Go `mesh/dispatch` & `mesh/server` gate validation.
public enum DecisionGateValidationError: Error, LocalizedError, Equatable, Sendable {
    case gateExpired
    case selectedOptionTooLong

    public var errorDescription: String? {
        switch self {
        case .gateExpired:
            return String(localized: "该决策门已超时过期，无法签名。")
        case .selectedOptionTooLong:
            return String(localized: "所选决策项超出长度上限（最多 128 字符 / 256 字节）。")
        }
    }
}

/// Signs and verifies `DecisionGateRecord` decisions using `Curve25519.Signing` (Ed25519) over
/// the exact throwing canonical payload from `SSHMonCore`:
/// `"airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>"`.
public enum DecisionGateSigner {
    public static let maxSelectedOptionBytes = 256
    public static let maxSelectedOptionScalars = 128

    public static func isValidSelectedOptionLength(_ option: String) -> Bool {
        option.utf8.count <= maxSelectedOptionBytes && option.unicodeScalars.count <= maxSelectedOptionScalars
    }

    public static func signDecision(
        gate: DecisionGateRecord,
        allow: Bool,
        selectedOption: String = "",
        actorDeviceID: String,
        reason: String? = nil,
        timestampMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        privateKey: Curve25519.Signing.PrivateKey? = nil,
        requireRegisteredIdentity: Bool = false,
        stateDirectory: URL = MobileBridgeClient.defaultStateDirectoryURL(),
        keychain: MobileKeychainStore = .shared
    ) throws -> SignedDecisionGatePayload {
        // Match Go `BuildGateDecisionSigningMessage` (`tsMs > 0`), `expiresAtUnixMs`, and option caps.
        guard timestampMs > 0 else {
            throw DecisionGateSigningError.negativeTimestamp(timestampMs)
        }
        guard isValidSelectedOptionLength(selectedOption) else {
            throw DecisionGateValidationError.selectedOptionTooLong
        }
        if gate.expiresAtUnixMs > 0 && timestampMs >= gate.expiresAtUnixMs {
            throw DecisionGateValidationError.gateExpired
        }
        // Strict validation via throwing canonical payload (rejects empty/padded id/nonce
        // and C0/DEL/C1/U+2028/U+2029 control scalars before touching key).
        let canonicalData = try gate.canonicalSigningData(
            allow: allow,
            selectedOption: selectedOption,
            timestampUnixMs: timestampMs
        )

        let key: Curve25519.Signing.PrivateKey
        let identityNodeID: String?
        if let privateKey {
            key = privateKey
            identityNodeID = nil
        } else {
            let resolved = try ApprovalDecisionSigner.resolveSigningIdentity(
                requireRegisteredIdentity: requireRegisteredIdentity,
                stateDirectory: stateDirectory,
                keychain: keychain
            )
            key = resolved.privateKey
            identityNodeID = resolved.nodeID
        }

        let trimmedActor = actorDeviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveActor = !trimmedActor.isEmpty ? trimmedActor : (identityNodeID ?? "")
        guard !effectiveActor.isEmpty else {
            throw ApprovalSigningError.missingActorDeviceID
        }
        guard !containsForbiddenControl(effectiveActor) else {
            throw ApprovalSigningError.invalidField("actorDeviceID")
        }

        let signatureBytes = try key.signature(for: canonicalData)
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        return SignedDecisionGatePayload(
            gateId: gate.id,
            allow: allow,
            selectedOption: selectedOption,
            nonce: gate.nonce,
            decidedAtUnixMs: timestampMs,
            actorDeviceId: effectiveActor,
            signature: ApprovalDecisionSigner.encodeBase64RawURL(signatureBytes),
            source: CanonicalDecisionSource.userMobile.rawValue,
            reason: (trimmedReason?.isEmpty == false) ? trimmedReason : nil
        )
    }

    public static func verifyDecision(
        _ payload: SignedDecisionGatePayload,
        publicKey: Curve25519.Signing.PublicKey
    ) -> Bool {
        guard payload.decidedAtUnixMs > 0,
              isValidSelectedOptionLength(payload.selectedOption),
              let sigBytes = ApprovalDecisionSigner.decodeFlexibleBase64(payload.signature),
              sigBytes.count == 64,
              let canonical = try? DecisionGateRecord.canonicalSigningPayload(
                  id: payload.gateId,
                  allow: payload.allow,
                  selectedOption: payload.selectedOption,
                  nonce: payload.nonce,
                  timestampUnixMs: payload.decidedAtUnixMs
              ) else {
            return false
        }
        return publicKey.isValidSignature(sigBytes, for: Data(canonical.utf8))
    }

    private static func containsForbiddenControl(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029
        }
    }
}

public extension MobileServerAPIClient {
    /// Strictly validates a single decision-gate path segment (`<= 64B`, no traversal, control, or reserved chars).
    static func sanitizeGatePathID(_ raw: String) -> String? {
        guard !raw.isEmpty, raw == raw.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        guard raw.utf8.count <= 64 else { return nil }
        let hasControl = raw.unicodeScalars.contains { scalar in
            let v = scalar.value
            return v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029
        }
        let forbidden: [Character] = ["/", "\\", "%", "?", "#", ";"]
        guard !hasControl,
              raw != ".",
              raw != "..",
              !raw.contains(".."),
              !raw.contains(where: { forbidden.contains($0) }) else {
            return nil
        }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/\\?#;%+")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    /// Fetches pending human-in-the-loop decision gates from `GET /api/v1/gates/pending`.
    func fetchPendingDecisionGates(
        serverURL: String,
        accessToken: String
    ) async throws -> PendingDecisionGatesResponse {
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: "GET",
            path: "/api/v1/gates/pending"
        )
        let serverErrMsg = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
        if let httpErr = MobileAPIError.fromHTTPResponse(statusCode: http.statusCode, serverErrorMessage: serverErrMsg) {
            throw httpErr
        }
        return try JSONDecoder().decode(PendingDecisionGatesResponse.self, from: data)
    }

    /// Posts an Ed25519-signed decision to `POST /api/v1/gates/{id}/decide`.
    func decideDecisionGate(
        serverURL: String,
        accessToken: String,
        gateID: String,
        payload: SignedDecisionGatePayload
    ) async throws -> CockpitDecisionHTTPResult {
        guard let encodedID = Self.sanitizeGatePathID(gateID) else {
            return .rejected(statusCode: 400, message: String(localized: "无效的决策门 ID。"))
        }
        let body = try JSONEncoder().encode(payload)
        let (data, http) = try await sendRaw(
            baseURL: serverURL,
            bearer: accessToken,
            method: "POST",
            path: "/api/v1/gates/\(encodedID)/decide",
            body: body
        )
        let serverErr = (try? JSONDecoder().decode([String: String].self, from: data))?["error"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch http.statusCode {
        case 200..<300:
            return .accepted
        case 409:
            return .conflictAlreadyResolved
        case 410:
            return .goneExpired
        case 401:
            if let serverErr, !serverErr.isEmpty {
                return .rejected(statusCode: 401, message: serverErr)
            }
            throw MobileAPIError.unauthorized
        default:
            let msg = (serverErr?.isEmpty == false ? serverErr : nil)
                ?? String(localized: "决策门提交失败（HTTP \(http.statusCode)）。")
            return .rejected(statusCode: http.statusCode, message: msg)
        }
    }
}
