import Foundation
import SSHMonCore

/// Drives the same store, binding and editor actions as the iOS application, with an isolated Keychain.
@MainActor
struct R2FleetScenarios {
    let run: String

    func runAll() async {
        await scenario("testD5bLegacyPEMMetadataOnlyUntilUserAction") { store, env in
            var server = R2Fixture.server(UUID(), host: "pem.invalid")
            server.authentication = .privateKey
            let ref = AirTTYCredentialRef.server(server.id)
            try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode([server]).write(to: env.directory.appendingPathComponent("servers.json"))
            try env.keychain.saveString(P209R2KeyFixtures.rsaAES128PEM,
                                        account: MobileKeychainStore.legacyAccount(ref, field: .privateKey))
            try env.keychain.saveString(P209R2KeyFixtures.passphrase,
                                        account: MobileKeychainStore.legacyAccount(ref, field: .passphrase))
            try store.loadLocalConfigurations()
            let reads = env.backend.dataReads
            let preview = store.endpoint(for: server.id, daemonStatus: .init(), purpose: .terminal)
            try r2Check(preview != nil && env.backend.dataReads == reads, "旧 PEM 主机未显示或预览提前读密钥")
            env.backend.failDataReads(errSecInteractionNotAllowed)
            try r2Check(store.resolveConnectionTarget(for: server.id, daemonStatus: .init()) == nil &&
                        store.credentialVault.manifest.isLegacy(ref), "锁定时迁移或丢失旧 PEM")
            env.backend.failDataReads(nil)
            let action = try XCTUnwrapR2(store.resolveConnectionTarget(for: server.id, daemonStatus: .init()))
            let source = try XCTUnwrapR2(action.credentialSource)
            try r2Check(action.connectionTarget.inlineIdentity?.publicKey == P209R2KeyFixtures.rsaAES128PublicKey,
                        "用户操作未先迁移旧 PEM")
            let key = try await R2Fixture.pull(source, for: action.connectionTarget, need: ["privateKey"])
            try r2Check(key?.privateKeyPEM == P209R2KeyFixtures.rsaAES128PEM && key?.passphrase == nil, "私钥应答夹带口令")
        }
        await scenario("testD5bReadOnlyRequestedFieldAndOverride") { store, env in
            var server = R2Fixture.server(UUID(), host: "key.invalid")
            server.authentication = .privateKey
            try store.upsertServer(server, basis: .unsaved, password: nil,
                                   privateKeyPEM: P209R2KeyFixtures.rsaAES128PEM, passphrase: P209R2KeyFixtures.passphrase)
            let saved = store.localServers[0]
            let action = try XCTUnwrapR2(store.resolveConnectionTarget(for: server.id, daemonStatus: .init()))
            let source = try XCTUnwrapR2(action.credentialSource)
            let reads = env.backend.dataReads
            let key = try await R2Fixture.pull(source, for: action.connectionTarget, need: ["privateKey"])
            try r2Check(key?.privateKeyPEM != nil && key?.passphrase == nil && env.backend.dataReads == reads + 1,
                        "读取了未请求的口令")
            let pass = try await R2Fixture.pull(source, for: action.connectionTarget, need: ["passphrase"])
            try r2Check(pass?.passphrase == P209R2KeyFixtures.passphrase && pass?.privateKeyPEM == nil, "口令应答夹带密钥")
            let override = try test(store, saved, store.editor(for: saved), override: "once")
            let before = env.backend.dataReads
            let first = try await R2Fixture.pull(override.credentialSource, for: override.target)
            let second = try await R2Fixture.pull(override.credentialSource, for: override.target)
            try r2Check(first?.password == "once" && second == nil && before == env.backend.dataReads, "覆盖复用或读取已存私钥")
        }
        await scenario("testD5bLegacyPEMEditorUsesMigratedOrigin") { store, env in
            var server = R2Fixture.server(UUID(), host: "legacy-editor.invalid")
            server.authentication = .privateKey
            let ref = AirTTYCredentialRef.server(server.id)
            try JSONEncoder().encode([server]).write(to: env.directory.appendingPathComponent("servers.json"))
            try env.keychain.saveString(P209R2KeyFixtures.rsaAES128PEM,
                                        account: MobileKeychainStore.legacyAccount(ref, field: .privateKey))
            try env.keychain.saveString(P209R2KeyFixtures.passphrase,
                                        account: MobileKeychainStore.legacyAccount(ref, field: .passphrase))
            try store.loadLocalConfigurations()
            let editor = store.editor(for: store.localServers[0])
            let action = try test(store, server, editor, override: "once")
            let response = try await R2Fixture.pull(action.credentialSource, for: action.target)
            try r2Check(response?.password == "once" && !store.credentialVault.manifest.isLegacy(ref),
                        "迁移后编辑器未使用已提交的记录")
        }
        await scenario("testFleetOldEditorRefusesNewRecord") { store, env in
            let a = try save(store)
            let basis = store.editor(for: a)
            var b = a
            b.host = "new.invalid"
            try store.upsertServer(b, basis: basis, password: "new", privateKeyPEM: "", passphrase: "")
            let reads = env.backend.dataReads
            let stale = store.editor(for: a)
            try r2Check(stale.isUnreadable && env.backend.dataReads == reads, "旧记录按 UUID 读到了新修订")
        }
        await scenario("testFleetOldEditorCannotTestOrSaveAfterJumpChange") { store, _ in
            let jump = R2Fixture.jump(UUID(), host: "jump.invalid")
            try store.upsertJumpChannel(jump, basis: .unsaved, secrets: .init(password: "one"))
            let a = try save(store, jump: jump.id)
            let editor = store.editor(for: a)
            let original = store.jumpChannels[0]
            try store.upsertJumpChannel(original, basis: store.editor(for: original), secrets: .init(password: "two"))
            try r2Check((try? test(store, a, editor)) == nil, "跳板已变化，仍为旧编辑器构造了目标")
            try r2Check((try? store.upsertServer(a, basis: editor, password: nil, privateKeyPEM: "", passphrase: "")) == nil,
                        "跳板已变化，仍保存了旧编辑器")
        }
        await scenario("testFleetOldSFTPSheetCannotReadReplacement") { store, env in
            let saved = try save(store)
            guard let action = store.resolveConnectionTarget(for: saved.id, daemonStatus: .init()),
                  let source = action.credentialSource else { throw R2CheckFailure(description: "缺失 SFTP 来源") }
            let service = FakeConnectionService()
            let ctx = AirTTYConnectionRequestContext(source: .foreground)
            let files = try await service.openSFTP(action.connectionTarget, interactive: true, credentialSource: source, requestContext: ctx)
            await files.close()
            try store.upsertServer(saved, basis: store.editor(for: saved), password: "replacement", privateKeyPEM: "", passphrase: "")
            let reads = env.backend.dataReads
            do {
                _ = try await service.openSFTP(action.connectionTarget, interactive: true, credentialSource: source, requestContext: ctx)
                throw R2CheckFailure(description: "旧 SFTP 来源仍可打开")
            } catch let error as AirTTYConnError {
                try r2Check(error.authRequiredReason == .configChanged, "旧 SFTP 返回错误原因不符")
            }
            try r2Check(env.backend.dataReads == reads && service.openedSFTPRequests.count == 1, "旧 SFTP 重连发起新请求或读取了替换材料")
        }
        await scenario("testFleetSavedEditorSharesBound") { store, _ in
            let a = try save(store)
            let editor = store.editor(for: a)
            let probe = try test(store, a, editor)
            let saved = store.resolveConnectionTarget(for: a.id, daemonStatus: .init())
            try r2Check(probe.credentialSource.snapshot.configVersion == saved?.credentialSource?.snapshot.configVersion,
                        "未覆盖的测试连接没有复用已保存授权")
        }
        await scenario("testFleetManualOverridesTrackOriginalRecord") { store, _ in
            let a = try save(store)
            let editor = store.editor(for: a)
            let first = try test(store, a, editor, override: "first")
            let second = try test(store, a, editor, override: "second")
            try r2Check(first.credentialSource.snapshot.revisions.target != second.credentialSource.snapshot.revisions.target,
                        "两次覆盖共用了授权修订")
            let creds = try await R2Fixture.pull(first.credentialSource, for: first.target)
            try r2Check(creds?.password == "first", "未使用覆盖密码")
            try store.deleteServer(id: a.id)
            try r2Check(!second.credentialSource.isCurrent(for: second.target), "删除主机后覆盖仍然有效")
        }
        await scenario("testFleetDynamicHostHasOneActionSource") { store, env in
            let node = MeshNodeInfo(id: "peer", name: "peer", allowHostSSH: true, hostSSHPort: 2222, hostSSHUser: "ops")
            var daemon = MeshDaemonStatus()
            daemon.peers = [.init(node: node)]
            let id = DeterministicNodeUUID.uuid(forNodeID: node.id)
            let resolved = store.resolveConnectionTarget(for: id, daemonStatus: daemon)
            try r2Check(resolved?.connectionTarget.port == 2222 && resolved?.credentialSource != nil, "动态主机无临时来源")
            try r2Check(env.backend.dataReads == 0, "动态主机解析读取了凭据")
            store.credentialBindingRegistry.switchAccount(scope: AirTTYCredentialBindingRegistry.localAccountScope)
            if let resolved {
                try r2Check(resolved.credentialSource?.isCurrent(for: resolved.connectionTarget) == false, "切换账号后动态来源仍有效")
            }
        }
        await scenario("testFleetQuickConnectPTYFilesAndForward") { store, env in
            let jump = R2Fixture.jump(UUID(), host: "jump.invalid")
            try store.upsertJumpChannel(jump, basis: .unsaved, secrets: .init(password: "hop"))
            let server = R2Fixture.server(UUID(), host: "quick.invalid", jump: jump.id)
            let action = try store.quickConnection(for: server, password: "once", privateKeyPEM: "", passphrase: "")
            let second = try store.quickConnection(for: server, password: "again", privateKeyPEM: "", passphrase: "")
            let (target, source) = action
            try r2Check(source.snapshot.revisions.target != second.credentialSource.snapshot.revisions.target &&
                        store.localServers.isEmpty, "新建连接复用了上次动作或意外保存主机")
            let service = FakeConnectionService()
            let ctx = AirTTYConnectionRequestContext(source: .foreground)
            let size = TerminalSize(cols: 80, rows: 24)
            let pty = try await service.openPTY(target, size: size, term: "xterm", interactive: true,
                                                credentialSource: source, requestContext: ctx)
            let input = try await R2Fixture.pull(source, for: target)
            let transit = try await R2Fixture.pull(source, for: target, hop: 0)
            try r2Check(input?.password == "once" && transit?.password == "hop", "终端未同时使用一次性输入和保存的跳板")
            let reads = env.backend.dataReads
            let files = try await service.openSFTP(target, interactive: true, credentialSource: source, requestContext: ctx)
            let rule = ForwardSpec(id: "quick-fwd", kind: .local, bindPort: 18081, targetHost: "127.0.0.1", targetPort: 80)
            _ = try await service.syncForwards(serverID: target.serverID, target: target, rules: [rule], interactive: true,
                                               credentialSource: source, mayAuthenticate: false, requestContext: ctx)
            let revision = source.snapshot.revisions.target
            try r2Check(service.openedPTYRequests.first?.target.credentialRevision == revision &&
                        service.openedSFTPRequests.first?.target.credentialRevision == revision &&
                        service.recordedForwardSyncs.first?.target?.credentialRevision == revision &&
                        env.backend.dataReads == reads, "跨入口声明不一致或提前取材")
            let again = try await R2Fixture.pull(source, for: target)
            try r2Check(again == nil, "重新认证时重用了临时密码")
            await files.close()
            await pty.close()
            let current = store.jumpChannels[0]
            try store.upsertJumpChannel(current, basis: store.editor(for: current), secrets: .init(password: "changed"))
            try r2Check(!source.isCurrent(for: target) && !second.credentialSource.isCurrent(for: second.target),
                        "跳板更新后临时来源仍有效")
        }
        await scenario("testFleetLiveHostPortAndOffload") { store, env in
            let server = ServerDefinition(host: ServerDefinition.hostSSHPlaceholderHost, username: "ops",
                                          authentication: .password, usesSSHConfig: false,
                                          peerNodeID: "peer", peerRouteMode: .hostSSH)
            try store.upsertServer(server, basis: .unsaved, password: "saved", privateKeyPEM: "", passphrase: "")
            let saved = store.localServers[0]
            let node = MeshNodeInfo(id: "peer", name: "peer", allowHostSSH: true, hostSSHPort: 2222, hostSSHUser: "ops")
            var daemon = MeshDaemonStatus()
            daemon.peers = [.init(node: node)]
            let reads = env.backend.dataReads
            guard let action = store.resolveConnectionTarget(for: server.id, daemonStatus: daemon),
                  let source = action.credentialSource else { throw R2CheckFailure(description: "动态端口缺失来源") }
            let target = action.connectionTarget
            try r2Check(target.port == 2222 && source.isCurrent(for: target), "动态端口未绑定已保存记录")
            let service = FakeConnectionService()
            let ctx = AirTTYConnectionRequestContext(source: .foreground)
            let files = try await service.openSFTP(target, interactive: false, credentialSource: source, requestContext: ctx)
            await files.close()
            try r2Check(reads == env.backend.dataReads, "peer 卸载读取了凭据")
            let basis = store.editor(for: saved, hostSSHPort: node.effectiveHostSSHPort)
            var draft = saved
            draft.port = 2222
            let probe = try test(store, draft, basis)
            try r2Check(probe.target.port == 2222 && probe.credentialSource.snapshot.configVersion == source.snapshot.configVersion,
                        "测试连接未使用对端通告的端口与修订")
            draft.port = 2223
            try r2Check(!basis.inherits(draft), "任意改端口仍沿用原凭据")
        }
        await scenario("testFleetDanglingJumpNeverOffloads") { store, env in
            let invalid = ServerDefinition(
                host: ServerDefinition.hostSSHPlaceholderHost, username: "ops", jumpChannelID: UUID(),
                peerNodeID: "peer", peerRouteMode: .hostSSH
            )
            try r2Check((try? store.credentialVault.commit(servers: [invalid], jumps: [], changes: [])) == nil, "悬空跳板仍能提交")
            let resolved = store.resolveConnectionTarget(for: invalid.id, daemonStatus: .init(), purpose: .metrics)
            try r2Check(resolved == nil && env.backend.dataReads == 0, "跳板未解析时仍构造了 peer 目标")
        }
        await scenario("testFleetJumpChangeDoesNotCopyOldMaterial") { store, env in
            let jump = R2Fixture.jump(UUID(), host: "before.invalid")
            try store.upsertJumpChannel(jump, basis: .unsaved, secrets: .init(password: "original"))
            var updated = store.jumpChannels[0]
            let basis = store.editor(for: updated)
            updated.host = "after.invalid"
            try store.upsertJumpChannel(updated, basis: basis, secrets: basis.material)
            try r2Check(try env.vault().currentMaterial(for: .jump(jump.id)) == nil, "跳板改址仍保存原材料")
        }
        await scenario("testFleetStaleEmptyEditorCannotRecreateDeletedRecord") { store, _ in
            let server = R2Fixture.server(UUID(), host: "empty.invalid")
            try store.upsertServer(server, basis: .unsaved, password: nil, privateKeyPEM: "", passphrase: "")
            let editor = store.editor(for: server)
            try store.deleteServer(id: server.id)
            try r2Check((try? store.upsertServer(server, basis: editor, password: nil, privateKeyPEM: "", passphrase: "")) == nil,
                        "空材料旧编辑器复活已删除记录")
        }
        await scenario("testFleetMigrationAndPasswordConfirmation") { store, env in
            let jump = R2Fixture.jump(UUID(), host: "jump.invalid")
            let server = R2Fixture.server(UUID(), host: "legacy.invalid", jump: jump.id)
            let ref = AirTTYCredentialRef.server(server.id)
            try FileManager.default.createDirectory(at: env.directory, withIntermediateDirectories: true)
            try JSONEncoder().encode([server]).write(to: env.directory.appendingPathComponent("servers.json"))
            try JSONEncoder().encode([jump]).write(to: env.directory.appendingPathComponent("jumps.json"))
            try env.keychain.saveString("legacy", account: MobileKeychainStore.legacyAccount(ref, field: .password))
            try env.keychain.saveString("jump", account: MobileKeychainStore.legacyAccount(.jump(jump.id), field: .password))
            try store.loadLocalConfigurations()
            let reads = env.backend.dataReads
            guard let tuple = store.resolveConnectionTarget(for: server.id, daemonStatus: .init()),
                  let source = tuple.credentialSource else { throw R2CheckFailure(description: "未构造旧目标") }
            let target = tuple.connectionTarget
            try r2Check(source.isCurrent(for: target) && env.backend.dataReads == reads, "迁移前快照失效或提前取材")
            let commits = R2Counter()
            store.credentialVault.faultHook = { step, _ in if step == .manifestCommitted { commits.increment() } }
            let creds = try await R2Fixture.pull(source, for: target)
            let hop = try await R2Fixture.pull(source, for: target, hop: 0)
            try r2Check(commits.value == 1 && source.isCurrent(for: target), "迁移应只提交一次，且不撤销当前请求")
            try r2Check(creds?.password == "legacy" && hop?.password == "jump",
                        "无法读取迁移后的主机和跳板")
            let cold = FleetConfigurationStore(directory: env.directory, keychain: env.keychain)
            try cold.loadLocalConfigurations()
            let reopened = cold.resolveConnectionTarget(for: server.id, daemonStatus: .init())
            try r2Check(reopened?.credentialSource?.snapshot.revisions == source.snapshot.revisions, "迁移后重启认证修订变更")
            let tx = AirTTYPasswordSaveTransaction(password: "new", reference: ref, target: target,
                                                  jumpHop: nil, snapshot: source.snapshot)!
            let result = try tx.resolve(.confirmed) { try store.commitConfirmedPassword($0, transaction: tx) }
            try r2Check(result == .saved && commits.value == 2, "受控迁移后无法保存同一绑定确认的密码")
            try r2Check(!source.isCurrent(for: target), "写入后旧来源仍有效")
        }
        await scenario("testFleetUntrustedReloadKeepsPublishedRecords") { store, env in
            let saved = try save(store)
            let accounts = Set(env.accounts())
            let url = store.credentialVault.disk.manifestURL
            try Data("invalid".utf8).write(to: url)
            try r2Check((try? store.loadLocalConfigurations()) == nil, "损坏清单仍加载成功")
            try r2Check(store.localServers == [saved] && !store.canCommitConfirmedPasswords && Set(env.accounts()) == accounts,
                        "损坏清单覆盖已发布主机或删除材料")
        }
    }

    private func save(_ store: FleetConfigurationStore, jump: UUID? = nil) throws -> ServerDefinition {
        let a = R2Fixture.server(UUID(), host: "original.invalid", jump: jump)
        try store.upsertServer(a, basis: .unsaved, password: "saved", privateKeyPEM: "", passphrase: "")
        return store.localServers[0]
    }

    private func test(_ store: FleetConfigurationStore, _ draft: ServerDefinition, _ basis: FleetCredentialEditor,
                      override: String? = nil) throws -> (target: AirTTYConnectionTarget, credentialSource: any AirTTYCredentialSource) {
        try store.editorTarget(for: draft, basis: basis, enteredPassword: nil, privateKeyPEM: "", passphrase: "",
                               overridePassword: override)
    }

    private func scenario(_ name: String, _ perform: (FleetConfigurationStore, R2Env) async throws -> Void) async {
        let env = R2Env(run: run, name: name)
        env.cleanup()
        defer { env.cleanup() }
        do {
            let store = FleetConfigurationStore(directory: env.directory, keychain: env.keychain)
            try store.loadLocalConfigurations()
            try await perform(store, env)
            print("AIRTTY-R2 PASS \(name)")
        } catch {
            print("AIRTTY-R2 FAIL \(name): \(error)")
        }
    }
}
