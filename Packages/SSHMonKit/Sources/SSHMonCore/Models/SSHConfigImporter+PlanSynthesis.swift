import Foundation

extension SSHConfigImporter {
    public static func makeServerDefinition(from entry: ImportedSSHHostEntry) -> ServerDefinition {
        let plan = synthesizeImportPlan(entries: [entry], selectedAliases: [entry.alias], existingJumpChannels: [])
        return plan.servers.first ?? fallbackServerDefinition(from: entry, jumpChannelID: nil)
    }

    /// Builds `ServerDefinition`s for `selectedAliases` (or all `entries` if nil) and synthesizes
    /// cycle-free single- or multi-hop `SSHJumpChannel`s for every `ProxyJump` directive.
    public static func synthesizeImportPlan(
        entries: [ImportedSSHHostEntry],
        selectedAliases: Set<String>? = nil,
        existingJumpChannels: [SSHJumpChannel] = []
    ) -> SSHConfigImportPlan {
        let entryByAlias = Dictionary(entries.map { ($0.alias.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var allChannels = existingJumpChannels
        var synthesized: [SSHJumpChannel] = []

        func findOrCreateJumpChannel(
            hopSpec: ResolvedJumpHopSpec,
            parentID: UUID?
        ) -> SSHJumpChannel {
            if let existing = allChannels.first(where: { ch in
                ch.host.caseInsensitiveCompare(hopSpec.host) == .orderedSame &&
                    ch.port == hopSpec.port &&
                    ch.username == hopSpec.username &&
                    ch.parentJumpChannelID == parentID
            }) {
                return existing
            }

            let primaryKey = hopSpec.identityFiles.first ?? ""
            let hasKey = !primaryKey.isEmpty
            let hasCustomAgent = !(hopSpec.identityAgent?.isEmpty ?? true) && hopSpec.identityAgent?.lowercased() != "none"
            let auth: SSHAuthenticationMethod
            if hasKey {
                auth = .privateKey
            } else if hasCustomAgent {
                auth = .automatic
            } else {
                auth = .password
            }

            let channel = SSHJumpChannel(
                name: hopSpec.displayName,
                host: hopSpec.host,
                port: hopSpec.port,
                username: hopSpec.username,
                authentication: auth,
                identityFile: primaryKey,
                identityFiles: hopSpec.identityFiles,
                certificatePath: hopSpec.certificateFile,
                identityAgent: hopSpec.identityAgent,
                parentJumpChannelID: parentID
            )
            allChannels.append(channel)
            synthesized.append(channel)
            return channel
        }

        func resolveJumpLeafID(proxyJump: String?, defaultUsername: String, visitingAliases: Set<String>) -> UUID? {
            guard let rawPJ = proxyJump?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawPJ.isEmpty,
                  rawPJ.caseInsensitiveCompare("none") != .orderedSame else {
                return nil
            }
            let hopTokens = rawPJ
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !hopTokens.isEmpty else { return nil }

            var parentChannelID: UUID?
            for token in hopTokens {
                guard let parsed = parseProxyJumpToken(token) else { continue }
                let lookupKey = parsed.host.lowercased()
                if parsed.explicitPort == nil,
                   let hopEntry = entryByAlias[lookupKey],
                   !visitingAliases.contains(lookupKey) {
                    var nextVisiting = visitingAliases
                    nextVisiting.insert(lookupKey)
                    if parentChannelID == nil, let upstreamID = resolveJumpLeafID(
                        proxyJump: hopEntry.proxyJump,
                        defaultUsername: hopEntry.username.isEmpty ? defaultUsername : hopEntry.username,
                        visitingAliases: nextVisiting
                    ) {
                        parentChannelID = upstreamID
                    }
                    let effectiveUser = parsed.explicitUser
                        ?? (!hopEntry.username.isEmpty ? hopEntry.username : defaultUsername)
                    let spec = ResolvedJumpHopSpec(
                        displayName: hopEntry.alias,
                        host: hopEntry.hostName.isEmpty ? hopEntry.alias : hopEntry.hostName,
                        port: (1...65535).contains(hopEntry.port) ? hopEntry.port : 22,
                        username: effectiveUser.isEmpty ? NSUserName() : effectiveUser,
                        identityFiles: hopEntry.identityFiles,
                        certificateFile: hopEntry.certificateFile,
                        identityAgent: hopEntry.identityAgent
                    )
                    parentChannelID = findOrCreateJumpChannel(hopSpec: spec, parentID: parentChannelID).id
                } else {
                    let effectiveUser = parsed.explicitUser ?? (!defaultUsername.isEmpty ? defaultUsername : NSUserName())
                    let spec = ResolvedJumpHopSpec(
                        displayName: parsed.host,
                        host: parsed.host,
                        port: parsed.explicitPort ?? 22,
                        username: effectiveUser,
                        identityFiles: [],
                        certificateFile: nil,
                        identityAgent: nil
                    )
                    parentChannelID = findOrCreateJumpChannel(hopSpec: spec, parentID: parentChannelID).id
                }
            }
            return parentChannelID
        }

        let targetEntries = entries.filter { selectedAliases?.contains($0.alias) ?? true }
        var builtServers: [ServerDefinition] = []
        builtServers.reserveCapacity(targetEntries.count)

        for entry in targetEntries {
            let jumpLeafID = resolveJumpLeafID(
                proxyJump: entry.proxyJump,
                defaultUsername: entry.username,
                visitingAliases: [entry.alias.lowercased()]
            )
            builtServers.append(fallbackServerDefinition(from: entry, jumpChannelID: jumpLeafID))
        }

        return SSHConfigImportPlan(servers: builtServers, synthesizedJumpChannels: synthesized)
    }

    private struct ResolvedJumpHopSpec {
        var displayName: String
        var host: String
        var port: Int
        var username: String
        var identityFiles: [String]
        var certificateFile: String?
        var identityAgent: String?
    }

    private static func fallbackServerDefinition(
        from entry: ImportedSSHHostEntry,
        jumpChannelID: UUID?
    ) -> ServerDefinition {
        let trimmedHost = entry.hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        let primaryKey = entry.identityFiles.first?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? entry.identityFile?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? ""
        let hasKey = !primaryKey.isEmpty
        let hasAgent = !(entry.identityAgent?.isEmpty ?? true) && entry.identityAgent?.lowercased() != "none"
        let auth: AuthenticationMethod
        if hasKey {
            auth = .privateKey
        } else if hasAgent {
            auth = .agent
        } else {
            auth = .password
        }
        let rawUser = entry.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveUser = (!rawUser.isEmpty || jumpChannelID == nil) ? rawUser : NSUserName()

        return ServerDefinition(
            name: entry.alias,
            host: trimmedHost.isEmpty ? entry.alias : trimmedHost,
            port: (1...65535).contains(entry.port) ? entry.port : 22,
            username: effectiveUser,
            authentication: auth,
            privateKeyPath: primaryKey,
            identityFiles: entry.identityFiles,
            certificatePath: entry.certificateFile,
            identityAgent: entry.identityAgent,
            usesSSHConfig: false,
            connectionTimeoutSeconds: entry.connectTimeout.map { min(300, max(5, $0)) } ?? 30,
            jumpChannelID: jumpChannelID,
            sshEngineMode: .native,
            portForwards: entry.portForwards
        )
    }

    // MARK: - OpenSSH Forward & ProxyJump Token Parsers

    static func parseProxyJumpToken(_ raw: String) -> (explicitUser: String?, host: String, explicitPort: Int?)? {
        var remainder = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else { return nil }
        if remainder.lowercased().hasPrefix("ssh://") {
            remainder = String(remainder.dropFirst("ssh://".count))
        }
        var user: String?
        if let atIdx = remainder.lastIndex(of: "@") {
            let u = String(remainder[..<atIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            remainder = String(remainder[remainder.index(after: atIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !u.isEmpty { user = u }
        }
        guard !remainder.isEmpty else { return nil }
        if remainder.hasPrefix("[") {
            guard let closeIdx = remainder.firstIndex(of: "]") else { return nil }
            let h = String(remainder[remainder.index(after: remainder.startIndex)..<closeIdx])
            let suffix = remainder[remainder.index(after: closeIdx)...]
            if suffix.hasPrefix(":"), let p = Int(suffix.dropFirst()), (1...65535).contains(p) {
                return (user, h, p)
            }
            return suffix.isEmpty ? (user, h, nil) : nil
        }
        if remainder.filter({ $0 == ":" }).count == 1, let colonIdx = remainder.firstIndex(of: ":") {
            let h = String(remainder[..<colonIdx])
            if let p = Int(remainder[remainder.index(after: colonIdx)...]), (1...65535).contains(p), !h.isEmpty {
                return (user, h, p)
            }
        }
        return (user, remainder, nil)
    }

    static func parseForwardRule(rawValue: String, isRemote: Bool) -> SSHPortForwardRule? {
        let args = tokenizeHostPatterns(rawValue)
        guard args.count >= 2 else { return nil }
        let bindToken = args[0]
        let targetToken = args[1]

        let bindIsUnix = bindToken.hasPrefix("/") || bindToken.hasPrefix("~/")
        let targetIsUnix = targetToken.hasPrefix("/") || targetToken.hasPrefix("~/")

        var bindHost = "127.0.0.1"
        var bindPort = 0
        var bindSocketPath = ""

        if bindIsUnix {
            bindSocketPath = bindToken
        } else {
            guard let parsedBind = parseHostPortSpec(bindToken, defaultHost: "127.0.0.1") else { return nil }
            bindHost = parsedBind.host
            bindPort = parsedBind.port
        }

        var targetHost = "127.0.0.1"
        var targetPort = 0
        var targetSocketPath = ""

        if targetIsUnix {
            targetSocketPath = targetToken
        } else {
            guard let parsedTarget = parseHostPortSpec(targetToken, defaultHost: nil) else { return nil }
            targetHost = parsedTarget.host
            targetPort = parsedTarget.port
        }

        let kind: SSHPortForwardKind
        if bindIsUnix {
            kind = isRemote ? .remoteUnix : .localUnix
        } else {
            kind = isRemote ? .remote : .local
        }

        return SSHPortForwardRule(
            enabled: true,
            label: "",
            kind: kind,
            bindHost: bindHost,
            bindPort: bindPort,
            targetHost: targetHost,
            targetPort: targetPort,
            bindSocketPath: bindSocketPath,
            targetSocketPath: targetSocketPath
        )
    }

    static func parseDynamicForwardRule(rawValue: String) -> SSHPortForwardRule? {
        let args = tokenizeHostPatterns(rawValue)
        guard let spec = args.first,
              let parsed = parseHostPortSpec(spec, defaultHost: "127.0.0.1") else {
            return nil
        }
        return SSHPortForwardRule(
            enabled: true,
            label: "",
            kind: .dynamicSOCKS5,
            bindHost: parsed.host,
            bindPort: parsed.port
        )
    }

    static func parseHostPortSpec(_ raw: String, defaultHost: String?) -> (host: String, port: Int)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let onlyPort = Int(s), (1...65535).contains(onlyPort), let defaultHost {
            return (defaultHost, onlyPort)
        }
        if s.hasPrefix("[") {
            guard let closeIdx = s.firstIndex(of: "]") else { return nil }
            let h = String(s[s.index(after: s.startIndex)..<closeIdx])
            let rest = s[s.index(after: closeIdx)...]
            guard rest.hasPrefix(":"), let p = Int(rest.dropFirst()), (1...65535).contains(p) else { return nil }
            return (h.isEmpty || h == "*" ? "0.0.0.0" : h, p)
        }
        guard let colonIdx = s.lastIndex(of: ":") else { return nil }
        let hostPart = String(s[..<colonIdx])
        let portPart = String(s[s.index(after: colonIdx)...])
        guard let p = Int(portPart), (1...65535).contains(p) else { return nil }
        let normalizedHost: String
        if hostPart.isEmpty {
            normalizedHost = defaultHost ?? "127.0.0.1"
        } else if hostPart == "*" {
            normalizedHost = "0.0.0.0"
        } else {
            normalizedHost = hostPart
        }
        return (normalizedHost, p)
    }
}
