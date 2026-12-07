import CryptoKit
import Foundation

/// Independent client-side SHA-256 verifier for the AirTTY team audit log chain.
/// Matches Go's `json.Marshal([]any{teamId, seq, actorUserId, action, targetType, targetId,
/// summaryRedacted, createdAtUnixMs, prevHash})` byte-for-byte, including HTML escaping
/// (`<`, `>`, `&`), `\u2028`/`\u2029`, `\b`/`\f`/`\n`/`\r`/`\t`, unescaped `/`, and lowercase hex.
public enum AuditChainLocalVerifier {
    public static let canonicalPrefix = "airtty-audit-v1:"
    public static let genesisPrevHash = String(repeating: "0", count: 64)
    private static let hexDigits = Array("0123456789abcdef".utf8)

    public static func canonicalPayload(for entry: TeamAuditEntry) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(256 + entry.summaryRedacted.utf8.count)
        bytes.append(contentsOf: canonicalPrefix.utf8)
        bytes.append(0x5B) // '['
        appendGoJSONString(entry.teamId, to: &bytes)
        bytes.append(0x2C) // ','
        bytes.append(contentsOf: String(entry.seq).utf8)
        bytes.append(0x2C)
        appendGoJSONString(entry.actorUserId, to: &bytes)
        bytes.append(0x2C)
        appendGoJSONString(entry.action, to: &bytes)
        bytes.append(0x2C)
        appendGoJSONString(entry.targetType, to: &bytes)
        bytes.append(0x2C)
        appendGoJSONString(entry.targetId, to: &bytes)
        bytes.append(0x2C)
        appendGoJSONString(entry.summaryRedacted, to: &bytes)
        bytes.append(0x2C)
        bytes.append(contentsOf: String(entry.createdAtUnixMs).utf8)
        bytes.append(0x2C)
        appendGoJSONString(entry.prevHash, to: &bytes)
        bytes.append(0x5D) // ']'
        return String(decoding: bytes, as: UTF8.self)
    }

    public static func computeEntryHash(for entry: TeamAuditEntry) -> String {
        let digest = SHA256.hash(data: Data(canonicalPayload(for: entry).utf8))
        var out: [UInt8] = []
        out.reserveCapacity(64)
        for byte in digest {
            out.append(hexDigits[Int(byte >> 4)])
            out.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Verifies a full team audit chain starting at `seq == 1` and `genesisPrevHash`.
    /// Entries may arrive in descending pagination order; they are sorted ascending by `seq` first,
    /// and any gap, duplicate `seq`, tenant mismatch, broken `prevHash`, or hash tamper fails closed.
    public static func verify(teamId: String, entries: [TeamAuditEntry]) -> AuditChainVerification {
        guard !entries.isEmpty else {
            return AuditChainVerification(
                teamId: teamId, valid: true, checkedCount: 0, headSeq: 0, headHash: ""
            )
        }
        let ordered = entries.sorted { $0.seq < $1.seq }
        var expectedSeq: Int64 = 1
        var expectedPrevHash = genesisPrevHash
        var validCount = 0
        var lastValidSeq: Int64 = 0
        var lastValidHash = ""

        for entry in ordered {
            if entry.teamId != teamId {
                return AuditChainVerification(
                    teamId: teamId,
                    valid: false,
                    checkedCount: validCount,
                    headSeq: lastValidSeq,
                    headHash: lastValidHash,
                    firstBrokenSeq: max(1, entry.seq),
                    error: "entry teamId mismatch at seq \(entry.seq)"
                )
            }
            if entry.seq != expectedSeq {
                return AuditChainVerification(
                    teamId: teamId,
                    valid: false,
                    checkedCount: validCount,
                    headSeq: lastValidSeq,
                    headHash: lastValidHash,
                    firstBrokenSeq: max(1, min(entry.seq, expectedSeq)),
                    error: "expected seq \(expectedSeq), found \(entry.seq)"
                )
            }
            if entry.prevHash != expectedPrevHash {
                return AuditChainVerification(
                    teamId: teamId,
                    valid: false,
                    checkedCount: validCount,
                    headSeq: lastValidSeq,
                    headHash: lastValidHash,
                    firstBrokenSeq: entry.seq,
                    error: "prevHash mismatch at seq \(entry.seq)"
                )
            }
            let computed = computeEntryHash(for: entry)
            if entry.entryHash != computed {
                return AuditChainVerification(
                    teamId: teamId,
                    valid: false,
                    checkedCount: validCount,
                    headSeq: lastValidSeq,
                    headHash: lastValidHash,
                    firstBrokenSeq: entry.seq,
                    error: "entryHash mismatch at seq \(entry.seq)"
                )
            }
            validCount += 1
            lastValidSeq = entry.seq
            lastValidHash = entry.entryHash
            expectedSeq += 1
            expectedPrevHash = entry.entryHash
        }

        return AuditChainVerification(
            teamId: teamId,
            valid: true,
            checkedCount: validCount,
            headSeq: lastValidSeq,
            headHash: lastValidHash
        )
    }

    private static func appendGoJSONString(_ text: String, to out: inout [UInt8]) {
        out.append(0x22) // '"'
        for scalar in text.unicodeScalars {
            let v = scalar.value
            switch v {
            case 0x22: out.append(contentsOf: [0x5C, 0x22]) // \"
            case 0x5C: out.append(contentsOf: [0x5C, 0x5C]) // \\
            case 0x08: out.append(contentsOf: [0x5C, 0x62]) // \b
            case 0x09: out.append(contentsOf: [0x5C, 0x74]) // \t
            case 0x0A: out.append(contentsOf: [0x5C, 0x6E]) // \n
            case 0x0C: out.append(contentsOf: [0x5C, 0x66]) // \f
            case 0x0D: out.append(contentsOf: [0x5C, 0x72]) // \r
            case 0x26: out.append(contentsOf: "\\u0026".utf8) // &
            case 0x3C: out.append(contentsOf: "\\u003c".utf8) // <
            case 0x3E: out.append(contentsOf: "\\u003e".utf8) // >
            case 0x2028: out.append(contentsOf: "\\u2028".utf8)
            case 0x2029: out.append(contentsOf: "\\u2029".utf8)
            case 0x00..<0x20:
                out.append(contentsOf: [0x5C, 0x75, 0x30, 0x30]) // \u00
                out.append(hexDigits[Int((v >> 4) & 0x0F)])
                out.append(hexDigits[Int(v & 0x0F)])
            default:
                out.append(contentsOf: scalar.utf8)
            }
        }
        out.append(0x22) // '"'
    }
}
