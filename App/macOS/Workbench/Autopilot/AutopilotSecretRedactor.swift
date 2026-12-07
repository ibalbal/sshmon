import Foundation

/// Linear-time, pre-compiled client-side secret scrubber for `AutopilotAcceptanceReport`.
/// Guarantees PKCS#8, traditional, and truncated/unclosed PEM private keys cannot leak or cause ReDoS.
enum AutopilotSecretRedactor {
    private static let beginPrefix = "-----BEGIN "
    private static let privateKeySuffix = "PRIVATE KEY-----"
    private static let maxLabelLength = 32

    private static let tokenRules: [(regex: NSRegularExpression, template: String)] = {
        let specs: [(String, String)] = [
            ("([a-zA-Z][a-zA-Z0-9+.-]{1,15}://)([^\\s/@:?#]+):([^\\s/@?#]+)@", "$1$2:[REDACTED]@"),
            ("(?i)(bearer[ \\t]+)[A-Za-z0-9._\\-+/=]{12,}", "$1[REDACTED]"),
            (
                "\\b(sk-[A-Za-z0-9_\\-]{16,}|gh[pousr]_[A-Za-z0-9]{16,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_\\-]{16,}|xox[baprs]-[A-Za-z0-9\\-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\\-]{20,})\\b",
                "[REDACTED_TOKEN]"
            ),
            (
                "(?i)(['\"]?(?:api[_-]?key|secret|token|password|passwd)['\"]?[ \\t]*[:=][ \\t]*['\"]?)([^\\s'\",;&#)\\]}]{6,})",
                "$1[REDACTED]"
            )
        ]
        return specs.compactMap { pattern, template in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return (regex, template)
        }
    }()

    static func redact(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        var output = scrubPEMPrivateKeys(input)
        for rule in tokenRules {
            let range = NSRange(output.startIndex..., in: output)
            output = rule.regex.stringByReplacingMatches(in: output, range: range, withTemplate: rule.template)
        }
        return output
    }

    /// Strict `O(N)` single-pass scanner scrubbing closed AND truncated/unclosed PEM private key blocks,
    /// including PKCS#8 (`-----BEGIN PRIVATE KEY-----`) and labeled headers (`RSA`, `EC`, `OPENSSH`, etc.).
    static func scrubPEMPrivateKeys(_ input: String) -> String {
        guard input.contains(beginPrefix) else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        var cursor = input.startIndex

        while cursor < input.endIndex {
            guard let beginRange = input.range(of: beginPrefix, range: cursor..<input.endIndex) else {
                output.append(contentsOf: input[cursor...])
                break
            }
            output.append(contentsOf: input[cursor..<beginRange.lowerBound])

            let labelStart = beginRange.upperBound
            let maxScanLen = maxLabelLength + 1 + privateKeySuffix.count
            let scanLimit = input.index(labelStart, offsetBy: maxScanLen, limitedBy: input.endIndex) ?? input.endIndex
            if let suffixRange = input.range(of: privateKeySuffix, range: labelStart..<scanLimit),
               isValidPEMLabel(input[labelStart..<suffixRange.lowerBound]) {
                let label = input[labelStart..<suffixRange.lowerBound]
                let endMarker = "-----END \(label)\(privateKeySuffix)"
                output.append("[REDACTED_PRIVATE_KEY]")
                if let endRange = input.range(of: endMarker, range: suffixRange.upperBound..<input.endIndex) {
                    cursor = endRange.upperBound
                } else {
                    // Truncated or unclosed PEM private key: redact through EOF in a single pass.
                    return output
                }
            } else {
                output.append(contentsOf: input[beginRange])
                cursor = beginRange.upperBound
            }
        }
        return output
    }

    private static func isValidPEMLabel(_ label: Substring) -> Bool {
        if label.isEmpty { return true }
        guard label.count <= maxLabelLength + 1, label.hasSuffix(" ") else { return false }
        for scalar in label.unicodeScalars {
            let v = scalar.value
            let isUpper = v >= 0x41 && v <= 0x5A
            let isDigit = v >= 0x30 && v <= 0x39
            let isSpace = v == 0x20
            if !(isUpper || isDigit || isSpace) { return false }
        }
        return true
    }
}
