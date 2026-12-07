import Foundation

extension AIOpsReadOnlyCommandValidator {
    static func validateJournalctl(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let simple: Set<String> = ["--no-pager", "-r", "--reverse", "-k", "--dmesg", "-b", "--boot", "-x", "-e", "--utc"]
        let outputs: Set<String> = ["short", "short-iso", "short-precise", "json", "cat"]
        var hasBoundedLines = false
        var i = 0
        while i < args.count {
            let a = args[i]
            if simple.contains(a) { i += 1; continue }
            if a == "-n" || a == "--lines" {
                guard i + 1 < args.count, parseStrictPositiveInt(args[i + 1], max: maxLogLines) != nil else {
                    return .failure(.lineLimitExceeded(command: "journalctl", limit: maxLogLines))
                }
                hasBoundedLines = true; i += 2; continue
            }
            if a.hasPrefix("-n"), a.count > 2, parseStrictPositiveInt(String(a.dropFirst(2)), max: maxLogLines) != nil {
                hasBoundedLines = true; i += 1; continue
            }
            if a.hasPrefix("--lines="), parseStrictPositiveInt(String(a.dropFirst(8)), max: maxLogLines) != nil {
                hasBoundedLines = true; i += 1; continue
            }
            if a == "-u" || a == "--unit" || a == "-p" || a == "--priority" || a == "--since" || a == "--until" {
                guard i + 1 < args.count, isSafeUnitOrTime(args[i + 1]) else {
                    return .failure(.invalidArgument(command: "journalctl", detail: a))
                }
                i += 2; continue
            }
            if let eq = splitLongOption(a), ["--unit", "--priority", "--since", "--until"].contains(eq.0),
               isSafeUnitOrTime(eq.1) { i += 1; continue }
            if a == "-o" || a == "--output" {
                guard i + 1 < args.count, outputs.contains(args[i + 1]) else {
                    return .failure(.invalidArgument(command: "journalctl", detail: a))
                }
                i += 2; continue
            }
            if let eq = splitLongOption(a), eq.0 == "--output", outputs.contains(eq.1) { i += 1; continue }
            return .failure(.flagNotAllowed(command: "journalctl", flag: a))
        }
        guard hasBoundedLines else {
            return .failure(.missingRequiredFlag(command: "journalctl", flag: "-n <=200"))
        }
        return .success(())
    }

    static func validateDocker(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        guard let sub = args.first else {
            return .failure(.subcommandNotAllowed(command: "docker", subcommand: ""))
        }
        let rest = Array(args.dropFirst())
        if sub == "ps" {
            return validateDockerPS(rest)
        }
        if sub == "logs" {
            return validateDockerLogs(rest)
        }
        return .failure(.subcommandNotAllowed(command: "docker", subcommand: sub))
    }

    private static func validateDockerPS(_ rest: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let simple: Set<String> = ["-a", "--all", "-q", "--quiet", "-s", "--size", "--no-trunc"]
        var i = 0
        while i < rest.count {
            let a = rest[i]
            if simple.contains(a) { i += 1; continue }
            if a == "-n" || a == "--last" {
                guard i + 1 < rest.count, parseStrictPositiveInt(rest[i + 1], max: maxLogLines) != nil else {
                    return .failure(.lineLimitExceeded(command: "docker ps", limit: maxLogLines))
                }
                i += 2; continue
            }
            if a == "--filter" || a == "-f" {
                guard i + 1 < rest.count, isSafeFilterKV(rest[i + 1]) else {
                    return .failure(.invalidArgument(command: "docker ps", detail: a))
                }
                i += 2; continue
            }
            return .failure(.flagNotAllowed(command: "docker ps", flag: a))
        }
        return .success(())
    }

    private static func validateDockerLogs(_ rest: [String]) -> Result<Void, AIOpsCommandValidationError> {
        var hasTail = false
        var containerCount = 0
        var i = 0
        while i < rest.count {
            let a = rest[i]
            if a == "-t" || a == "--timestamps" || a == "--details" { i += 1; continue }
            if a == "--tail" {
                guard i + 1 < rest.count, parseStrictPositiveInt(rest[i + 1], max: maxLogLines) != nil else {
                    return .failure(.lineLimitExceeded(command: "docker logs", limit: maxLogLines))
                }
                hasTail = true; i += 2; continue
            }
            if a.hasPrefix("--tail="), parseStrictPositiveInt(String(a.dropFirst(7)), max: maxLogLines) != nil {
                hasTail = true; i += 1; continue
            }
            if a == "--since" || a == "--until" {
                guard i + 1 < rest.count, isSafeUnitOrTime(rest[i + 1]) else {
                    return .failure(.invalidArgument(command: "docker logs", detail: a))
                }
                i += 2; continue
            }
            if let eq = splitLongOption(a), ["--since", "--until"].contains(eq.0), isSafeUnitOrTime(eq.1) {
                i += 1; continue
            }
            if !a.hasPrefix("-"), isSafeContainerName(a) { containerCount += 1; i += 1; continue }
            return .failure(.flagNotAllowed(command: "docker logs", flag: a))
        }
        guard hasTail else { return .failure(.missingRequiredFlag(command: "docker logs", flag: "--tail <=200")) }
        guard containerCount == 1 else {
            return .failure(.invalidArgument(command: "docker logs", detail: "requires exactly one container"))
        }
        return .success(())
    }

    static func validateDmesg(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let simple: Set<String> = ["-T", "--ctime", "-H", "--human", "--nopager", "-x", "-k", "-u", "-P"]
        var hasTimestamp = false
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-T" || a == "--ctime" { hasTimestamp = true; i += 1; continue }
            if simple.contains(a) { i += 1; continue }
            if a == "-l" || a == "--level" {
                guard i + 1 < args.count, isSafeIdentifierList(args[i + 1]) else {
                    return .failure(.invalidArgument(command: "dmesg", detail: a))
                }
                i += 2; continue
            }
            if let eq = splitLongOption(a), eq.0 == "--level", isSafeIdentifierList(eq.1) { i += 1; continue }
            return .failure(.flagNotAllowed(command: "dmesg", flag: a))
        }
        guard hasTimestamp else { return .failure(.missingRequiredFlag(command: "dmesg", flag: "-T")) }
        return .success(())
    }

    static func validateSystemctl(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        guard args.first == "status" else {
            return .failure(.subcommandNotAllowed(command: "systemctl", subcommand: args.first ?? ""))
        }
        let simple: Set<String> = ["--no-pager", "-l", "--full", "--user", "--system"]
        var i = 1
        while i < args.count {
            let a = args[i]
            if simple.contains(a) { i += 1; continue }
            if a == "-n" || a == "--lines" {
                guard i + 1 < args.count, parseStrictNonNegativeInt(args[i + 1], max: maxLogLines) != nil else {
                    return .failure(.lineLimitExceeded(command: "systemctl status", limit: maxLogLines))
                }
                i += 2; continue
            }
            if let eq = splitLongOption(a), eq.0 == "--lines", parseStrictNonNegativeInt(eq.1, max: maxLogLines) != nil {
                i += 1; continue
            }
            if !a.hasPrefix("-"), isSafeUnitOrTime(a) { i += 1; continue }
            return .failure(.flagNotAllowed(command: "systemctl status", flag: a))
        }
        return .success(())
    }

    static func validateNvidiaSMI(_ args: [String]) -> Result<Void, AIOpsCommandValidationError> {
        let simple: Set<String> = ["-L", "--list-gpus", "-q", "--query", "-x", "--xml-format"]
        let queryDisplays: Set<String> = ["MEMORY", "UTILIZATION", "TEMPERATURE", "POWER", "CLOCK", "COMPUTE", "PIDS", "PERFORMANCE", "ECC"]
        var i = 0
        while i < args.count {
            let a = args[i]
            if simple.contains(a) { i += 1; continue }
            if a == "-d" || a == "--display" {
                guard i + 1 < args.count else { return .failure(.invalidArgument(command: "nvidia-smi", detail: a)) }
                let parts = args[i + 1].split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && queryDisplays.contains($0.uppercased()) }) else {
                    return .failure(.invalidArgument(command: "nvidia-smi", detail: args[i + 1]))
                }
                i += 2; continue
            }
            if a == "-i" || a == "--id" {
                guard i + 1 < args.count, isSafeIdentifierList(args[i + 1]) else {
                    return .failure(.invalidArgument(command: "nvidia-smi", detail: a))
                }
                i += 2; continue
            }
            if let eq = splitLongOption(a),
               ["--id", "--query-gpu", "--query-compute-apps", "--format"].contains(eq.0),
               isSafeIdentifierList(eq.1) { i += 1; continue }
            return .failure(.flagNotAllowed(command: "nvidia-smi", flag: a))
        }
        return .success(())
    }

    static func splitLongOption(_ arg: String) -> (String, String)? {
        guard arg.hasPrefix("--"), let idx = arg.firstIndex(of: "=") else { return nil }
        let value = String(arg[arg.index(after: idx)...])
        return value.isEmpty ? nil : (String(arg[..<idx]), value)
    }

    static func parseStrictPositiveInt(_ raw: String, max: Int) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(raw), (1...max).contains(n) else { return nil }
        return n
    }

    static func parseStrictNonNegativeInt(_ raw: String, max: Int) -> Int? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let n = Int(raw), (0...max).contains(n) else { return nil }
        return n
    }

    static func isStrictNumericCSV(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 160 else { return false }
        let items = raw.split(separator: ",", omittingEmptySubsequences: false)
        return !items.isEmpty && items.allSatisfy { !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }
    }

    static func isASCIIAlphaNum(_ s: UnicodeScalar) -> Bool {
        (0x30...0x39).contains(s.value) || (0x41...0x5A).contains(s.value) || (0x61...0x7A).contains(s.value)
    }

    static func isSafeIdentifierList(
        _ raw: String,
        allowPercent: Bool = false,
        allowLeadingDash: Bool = false
    ) -> Bool {
        guard !raw.isEmpty, raw.count <= 160, !raw.contains("..") else { return false }
        let items = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard !items.isEmpty else { return false }
        return items.allSatisfy { item in
            guard !item.isEmpty else { return false }
            if !allowLeadingDash && item.hasPrefix("-") { return false }
            if item.hasPrefix("--") || item == "-" || item == "+" { return false }
            return item.unicodeScalars.allSatisfy { s in
                isASCIIAlphaNum(s) || s == "." || s == "_" || s == "-" || s == ":"
                    || (allowPercent && (s == "%" || s == "+"))
            }
        }
    }

    static func isSafeReadOnlyPath(_ raw: String) -> Bool {
        !raw.isEmpty && raw.count <= 256 && !raw.contains("..") && raw.unicodeScalars.allSatisfy { s in
            isASCIIAlphaNum(s) || s == "/" || s == "." || s == "_" || s == "-" || s == "+" || s == "@" || s == ":"
        }
    }

    static func isSafeUnitOrTime(_ raw: String) -> Bool {
        !raw.isEmpty && raw.count <= 128 && !raw.hasPrefix("-") && !raw.contains("..") && raw.unicodeScalars.allSatisfy { s in
            isASCIIAlphaNum(s) || s == "." || s == "_" || s == "-" || s == "@" || s == ":" || s == "+"
        }
    }

    static func isSafeContainerName(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 128, let first = raw.unicodeScalars.first, isASCIIAlphaNum(first) else {
            return false
        }
        return raw.unicodeScalars.allSatisfy { isASCIIAlphaNum($0) || $0 == "." || $0 == "_" || $0 == "-" }
    }

    static func isSafeFilterKV(_ raw: String) -> Bool {
        guard let idx = raw.firstIndex(of: "=") else { return false }
        return isSafeIdentifierList(String(raw[..<idx])) && isSafeUnitOrTime(String(raw[raw.index(after: idx)...]))
    }
}
