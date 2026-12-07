import Foundation

/// Rejection reason emitted by `AIOpsReadOnlyCommandValidator` (strict fail-closed).
public enum AIOpsCommandValidationError: Error, Equatable, Hashable, Sendable {
    case empty
    case tooLong(bytes: Int, limit: Int)
    case forbiddenControlCharacter
    case forbiddenShellSyntax(String)
    case commandNotAllowed(String)
    case subcommandNotAllowed(command: String, subcommand: String)
    case flagNotAllowed(command: String, flag: String)
    case invalidArgument(command: String, detail: String)
    case lineLimitExceeded(command: String, limit: Int)
    case missingRequiredFlag(command: String, flag: String)
}

/// Fail-closed client-side mirror of the Go `mesh/aiops` read-only diagnostic command whitelist.
/// Splits directly on ASCII spaces with zero shell invocation and rejects all chaining,
/// redirection, substitution, control scalars, path traversal, and mutating flags.
public enum AIOpsReadOnlyCommandValidator {
    public static let maxCommandBytes = 512
    public static let maxLogLines = 200
    public static let maxArgCount = 24

    private static let forbiddenTokens = [
        "&&", "||", "$(", "${", "$", ";", "|", "&", "`", ">", "<",
        "\\", "~", "(", ")", "{", "}", "*", "?", "[", "]", "!", "#", "'", "\"",
    ]

    public static func isAllowed(_ command: String) -> Bool {
        if case .success = validate(command) { return true }
        return false
    }

    /// Validates a single read-only command string and returns its parsed argv array.
    public static func validate(_ command: String) -> Result<[String], AIOpsCommandValidationError> {
        let utf8Count = command.utf8.count
        guard utf8Count <= maxCommandBytes else {
            return .failure(.tooLong(bytes: utf8Count, limit: maxCommandBytes))
        }
        for scalar in command.unicodeScalars {
            let v = scalar.value
            if v == 0x00 || v == 0x0A || v == 0x0D || v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) {
                return .failure(.forbiddenControlCharacter)
            }
        }
        for token in forbiddenTokens where command.contains(token) {
            return .failure(.forbiddenShellSyntax(token))
        }

        let argv = command.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let binary = argv.first else { return .failure(.empty) }
        guard argv.count <= maxArgCount else {
            return .failure(.invalidArgument(command: binary, detail: "too many arguments"))
        }
        guard !binary.contains("/") else { return .failure(.commandNotAllowed(binary)) }

        let args = Array(argv.dropFirst())
        switch binary {
        case "ps": return validatePS(args).map { argv }
        case "top": return validateTop(args).map { argv }
        case "free": return validateFree(args).map { argv }
        case "df": return validateDF(args).map { argv }
        case "du": return validateDU(args).map { argv }
        case "ss": return validateSS(args).map { argv }
        case "journalctl": return validateJournalctl(args).map { argv }
        case "docker": return validateDocker(args).map { argv }
        case "dmesg": return validateDmesg(args).map { argv }
        case "systemctl": return validateSystemctl(args).map { argv }
        case "nvidia-smi": return validateNvidiaSMI(args).map { argv }
        default: return .failure(.commandNotAllowed(binary))
        }
    }

    static func validatePS(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        // Strictly omit BSD un-hyphenated "ef" (dumps /proc/<pid>/environ secrets on Linux procps-ng).
        let simple: Set<String> = ["aux", "ax", "-e", "-f", "-ef", "-aux", "-ax", "-l", "-w", "-ww", "-H", "--no-headers"]
        var i = 0
        while i < args.count {
            let a = args[i]
            if simple.contains(a) { i += 1; continue }
            if a == "-p" {
                guard i + 1 < args.count, isStrictNumericCSV(args[i + 1]) else {
                    return .failure(.invalidArgument(command: "ps", detail: "-p"))
                }
                i += 2; continue
            }
            if a == "-u" || a == "-o" || a == "--sort" {
                guard i + 1 < args.count,
                      isSafeIdentifierList(args[i + 1], allowPercent: a == "-o" || a == "--sort", allowLeadingDash: a == "--sort") else {
                    return .failure(.invalidArgument(command: "ps", detail: a))
                }
                i += 2; continue
            }
            if a.hasPrefix("--sort="),
               isSafeIdentifierList(String(a.dropFirst(7)), allowPercent: true, allowLeadingDash: true) {
                i += 1; continue
            }
            return .failure(.flagNotAllowed(command: "ps", flag: a))
        }
        return .success(())
    }

    static func validateTop(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        var hasBatch = false
        var hasMacSampleOne = false
        var nValue: Int?
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-b" {
                guard !hasMacSampleOne else { return .failure(.flagNotAllowed(command: "top", flag: a)) }
                hasBatch = true; i += 1; continue
            }
            if a == "-bn1" {
                guard !hasMacSampleOne else { return .failure(.flagNotAllowed(command: "top", flag: a)) }
                guard nValue == nil else { return .failure(.invalidArgument(command: "top", detail: "duplicate -n")) }
                hasBatch = true; nValue = 1; i += 1; continue
            }
            if a == "-c" || a == "-H" { i += 1; continue }
            if a == "-l1" {
                guard !hasBatch, !hasMacSampleOne else { return .failure(.flagNotAllowed(command: "top", flag: a)) }
                hasMacSampleOne = true; i += 1; continue
            }
            if a == "-l" {
                guard !hasBatch, !hasMacSampleOne else { return .failure(.flagNotAllowed(command: "top", flag: a)) }
                guard i + 1 < args.count, args[i + 1] == "1" else {
                    return .failure(.invalidArgument(command: "top", detail: "-l must be 1"))
                }
                hasMacSampleOne = true; i += 2; continue
            }
            if a == "-n1" {
                guard nValue == nil else { return .failure(.invalidArgument(command: "top", detail: "duplicate -n")) }
                nValue = 1; i += 1; continue
            }
            if a == "-n" {
                guard nValue == nil else { return .failure(.invalidArgument(command: "top", detail: "duplicate -n")) }
                guard i + 1 < args.count, let n = parseStrictPositiveInt(args[i + 1], max: 100) else {
                    return .failure(.invalidArgument(command: "top", detail: "-n"))
                }
                nValue = n; i += 2; continue
            }
            if a == "-o" || a == "-stats" {
                guard i + 1 < args.count,
                      isSafeIdentifierList(args[i + 1], allowPercent: true, allowLeadingDash: a == "-o") else {
                    return .failure(.invalidArgument(command: "top", detail: a))
                }
                i += 2; continue
            }
            return .failure(.flagNotAllowed(command: "top", flag: a))
        }
        if hasBatch {
            guard nValue == 1 else {
                return .failure(nValue == nil
                    ? .missingRequiredFlag(command: "top", flag: "-n 1")
                    : .invalidArgument(command: "top", detail: "-n must be 1 with -b"))
            }
            return .success(())
        }
        if hasMacSampleOne {
            return .success(())
        }
        return .failure(.missingRequiredFlag(command: "top", flag: "-b -n 1 or -l 1"))
    }

    static func validateFree(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let allowed: Set<String> = ["-b", "-k", "-m", "-g", "-h", "-t", "-w", "--bytes", "--kilo", "--mega", "--giga", "--human", "--total", "--wide"]
        for a in args where !allowed.contains(a) {
            return .failure(.flagNotAllowed(command: "free", flag: a))
        }
        return .success(())
    }

    static func validateDF(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let simple: Set<String> = ["-h", "-H", "-k", "-m", "-g", "-T", "-i", "-P", "-l", "-hT", "-Th", "-hi", "--human-readable", "--print-type", "--inodes", "--local"]
        var i = 0
        while i < args.count {
            let a = args[i]
            if simple.contains(a) { i += 1; continue }
            if a == "-t" || a == "-x" {
                guard i + 1 < args.count, isSafeIdentifierList(args[i + 1]) else {
                    return .failure(.invalidArgument(command: "df", detail: a))
                }
                i += 2; continue
            }
            if a.hasPrefix("--output="), isSafeIdentifierList(String(a.dropFirst(9))) { i += 1; continue }
            if !a.hasPrefix("-"), isSafeReadOnlyPath(a) { i += 1; continue }
            return .failure(.flagNotAllowed(command: "df", flag: a))
        }
        return .success(())
    }

    static func validateDU(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let simple: Set<String> = ["-s", "-h", "-H", "-k", "-m", "-g", "-c", "-x", "-a", "-sh", "-sk", "-sm", "-xh", "-sxh", "-hs", "--summarize", "--human-readable", "--one-file-system", "--apparent-size"]
        var i = 0
        while i < args.count {
            let a = args[i]
            if simple.contains(a) { i += 1; continue }
            if a == "-d" {
                guard i + 1 < args.count, parseStrictNonNegativeInt(args[i + 1], max: 5) != nil else {
                    return .failure(.invalidArgument(command: "du", detail: "-d must be 0...5"))
                }
                i += 2; continue
            }
            if a.hasPrefix("--max-depth="), parseStrictNonNegativeInt(String(a.dropFirst(12)), max: 5) != nil { i += 1; continue }
            if !a.hasPrefix("-"), isSafeReadOnlyPath(a) { i += 1; continue }
            return .failure(.flagNotAllowed(command: "du", flag: a))
        }
        return .success(())
    }

    static func validateSS(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let allowedChars = Set("tulnpawxreimos46H")
        for a in args {
            guard a.hasPrefix("-"), !a.hasPrefix("--"), a.count >= 2,
                  a.dropFirst().allSatisfy({ allowedChars.contains($0) }) else {
                return .failure(.flagNotAllowed(command: "ss", flag: a))
            }
        }
        return .success(())
    }
}
