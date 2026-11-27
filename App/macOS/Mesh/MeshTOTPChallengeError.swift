import Foundation

/// Structured two-factor authentication challenge returned by `/v1/auth/login`
/// when primary password credentials succeed (`totpRequired == true`) or when
/// a submitted TOTP / recovery code fails verification.
struct MeshTOTPChallengeError: LocalizedError, Equatable, Sendable {
    let statusCode: Int
    let message: String

    var errorDescription: String? {
        message
    }
}
