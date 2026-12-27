# HARD-P0-1a Delivery Result

- **Card**: `HARD-P0-1a` — PortMapper single owner, finite leases, permanent UPnP fallback removal, sealed `Close()` late-mapping cleanup, and Go/Swift `EnablePortMap=false` & `EnablePublicSTUN=false` defaults + legacy migration
- **Base Commit**: `c6db4e22deb0ba92e93fcc60cdfb56aa78bd8ad3`
- **Status**: Round 9 submitted to `@verifier` under Coordinator architectural reset & frozen finish line (board post `#34`, 1-line `net.Pipe` write-deadline test polish after 0 P0 / 0 P1 in `#59`)
- **Authoritative Spec**:
  - `docs/refactor/cards/ACC-00-interface.md` (§4.3, §6.1, §6.2 #3)
  - `docs/refactor/design/isolation-privacy-audit-20261225.md` (缺口 1, §5 P0-1)
  - `docs/refactor/dispatch/ACC-v3-design-codex.last.md` (P0-12)
  - Coordinator architectural reset & frozen finish line: swarm board `#34`

---

## 1. What Was Done

### A. Single-Owner Lifecycle, Canonical Slot Identity, & Cumulative Single-Budget Teardown (`mesh/netd/portmapper.go` 443L, `mesh/netd/portmapper_gateway.go` 333L, `mesh/netd/portmapper_status.go` 472L)
- **Single production mapping write path (`ownerSem`, cap 1)**: Coordinates `ProbeAndMap` (create, renew, network-change), `SetEnabled(false)` / `SetEnabled(true)`, and `Close()` without spawning idle background goroutines. Strict lock ordering: never acquire `ownerSem` while holding `mu`, and never invoke `statusChanged` while holding `mu` or `ownerSem`. Production `storeMapping` was removed; the test-only helper lives solely in `mesh/netd/portmapper_test_helpers_test.go` so untouched out-of-scope `mesh/netd/daemon_status_sources_test.go:80-89` compiles and passes.
- **Two-phase `probeControl` sealing & strict publish gate**: `discoveryCtx` cancels immediately on `Close()`, `SetEnabled(false)`, parent context cancellation, or `probeTimeout`; `createCtx` provides a bounded `defaultCreateConvergenceTimeout = 600ms` convergence wait on requests that have already begun writing to the router, unregistering its `context.AfterFunc` hook in `cleanup()`. Publication into `pm.mapping` requires `!pm.closed && pm.enabled && pm.epoch == entryEpoch && ctx.Err() == nil && pc.discoveryCtx.Err() == nil`.
- **Canonical `mappingSlotKey`, newest-metadata preservation, & uncertainty tracking**:
  - PCP: `(localIP, gatewayIP, internalPort, pcpNonce)`; NAT-PMP: `(localIP, gatewayIP, internalPort)`; UPnP: `(canonicalUPnPURL(upnpControl), upnpService, upnpDeviceUDN, upnpSourceIP, externalPort)`.
  - `canonicalUPnPURL` normalizes scheme case, parses ports numerically (`strconv.Atoi` -> decimal, omitting default `80`/`443` so `:049152 == :49152` and `:080 == ""`), preserves path/query, and strips `#fragment`.
  - Same-slot deduplication retains the **newest** candidate's dial/network metadata (`localIP`, gateway, URLs) while merging `confirmedCreate` (`||=`) and `unconverged` (`||=`).
  - When a parent-cancelled or probe-timed-out renewal converges on the **same slot** as `pm.mapping`, `probeAndMapOwned` does NOT publish the aborted renewal result or clear `pm.mappingUncertain`, and refreshes `pm.mapping`'s teardown/dial metadata to the newly confirmed endpoint/`localIP` so a subsequent `Close()` dials the newest reachable address.
  - `pm.mappingUncertain` is preserved across subsequent same-slot confirmed renewals so an earlier unsettled attempt on the slot is not masked on later `Close()`.
- **Epoch-bound `ProbeAndMap` & serialized disable/re-enable**: `ProbeAndMap` captures `entryEpoch` before `acquireOwner`; `SetEnabled(false)` atomically detaches `pm.mapping` (preserving `mappingUncertain`) into `pendingTeardown`, bumps `epoch`, seals any active probe, and drains via `ownerSem`; `SetEnabled(true)` serializes behind `ownerSem` and drains `pendingTeardown` before re-enabling.
- **Single overall `Close()` cleanup budget, cumulative summary, & delete uncertainty**:
  - `Close()` shares ONE `closeBudgetDeadline` (`defaultPortMapCleanupBudget = 2000ms`) across any already-running cleanup round (clamping it if longer) and `Close()`'s follow-up teardown. Budget-exhausted targets record `Attempted: false, Succeeded: false, Uncertain: true`.
  - `pm.lastCleanup` accumulates across rounds (keeping the most recent 64 results while maintaining exact `FailedCount`, `UncertainCount`, `AllSucceeded`, and `LastFailure`) so a later clean round never masks an earlier round's failure in `LastCleanupSummary()` or `LastDeleteResult()`.
  - Any delete timeout, unreachable network, UDN/endpoint/ownership verification failure, SOAP error, or budget exhaustion sets `Succeeded: false, Uncertain: true`.
- **Post-release notification & per-protocol rejection history**: `notifyStatusIfChanged()` fires `statusChanged` strictly after releasing both `mu` and `ownerSem`. `LastProbeRejections()` retains per-protocol rejections (including `ErrPermanentLeaseRejected`) independently of fallback success or later endpoint errors.

### B. UPnP Structural Ownership Rule, Strict Streaming SOAP, Pre-Send Dial/TLS/Write Gate, & UDP Convergence (`mesh/netd/portmapper_upnp.go` 482L, `mesh/netd/portmapper_upnp_http.go` 328L, `mesh/netd/portmapper_upnp_soap.go` 356L, `mesh/netd/portmapper_udp_protocols.go` 468L)
- **Zero permanent UPnP fallback**: Deleted `upnpAddPortMapping(..., 0)` fallback; `upnpAddPortMappingWithClient` rejects `leaseSec == 0`; correlated PCP/NAT-PMP zero-lease success replies return `ErrPermanentLeaseRejected` while queueing bounded cleanup.
- **UPnP ownership-verified cleanup (`#34` §1 — no blind deletes on unconfirmed creates)**:
  - `upnpCleanupCandidate` creates a per-call scoped keep-alive HTTP client (`newScopedUPnPHTTPClient`, `Proxy: nil`, `CheckRedirect -> errUPnPRedirectForbidden`, `MaxIdleConnsPerHost: 1`, `defer CloseIdleConnections()`) bound to `m.localIP` so `GET rootDesc.xml`, optional `GetSpecificPortMappingEntry`, and `DeletePortMapping` reuse ONE TCP connection when `host:port` matches.
  - Before any SOAP action, re-fetches `upnpDescURL` and verifies `deviceUDN`, canonical `controlURL`, AND `serviceType` all match.
  - Confirmed UPnP creates (`confirmedCreate == true`) proceed to `DeletePortMapping`.
  - Unconfirmed UPnP creates (`confirmedCreate == false` — post-send timeout, EOF, any HTTP `3xx` classified BEFORE SOAP Fault parsing, non-2xx without valid SOAP Fault, malformed 2xx, empty/malformed `<s:Fault/>`) NEVER blindly call `DeletePortMapping`; they query `GetSpecificPortMappingEntry` first:
    - SOAP Fault `714` (`NoSuchEntry`) -> no delete, cleanly settled (`Uncertain=false, Succeeded=true`).
    - Valid response with `NewInternalClient == localIP && NewInternalPort == localPort` -> ownership verified -> `DeletePortMapping`.
    - Valid response with a different `NewInternalClient` or `NewInternalPort` -> belongs to another LAN host -> no delete, cleanly settled (`Uncertain=false, Succeeded=true`).
    - Unsupported action (e.g. `401`), transport error, timeout, malformed SOAP, or UDN/endpoint mismatch -> no blind delete; returns `Uncertain=true, Succeeded=false` (relying on the 30m finite lease).
- **Pre-send UPnP cancellation (TCP dial, TLS handshake, & pre-write gate) + strict SSRF guard**:
  - Production `isSafeLocalUPnPAddr` strictly allows RFC1918 private or IPv4 link-local addresses only (zero loopback exemption); SSDP discovery candidates are capped at `maxUPnPDiscoveryCandidates = 4`; `LOCATION`, `URLBase`, `controlURL`, and teardown URLs must match SSDP `SourceIP`.
  - `upnpAddPortMappingWithClient` attaches `pc.discoveryCtx` via `withUPnPDialContext`; `wrapPreSendPlainDial`, `wrapPreSendTLSDial` (`wrapPreSendTLSDialWithTimeout` enforcing an independent `1200ms` TLS handshake timeout while propagating `dialCtx` cancellation), and `preSendGateConn.Write` check `dialCtx` through TCP connect, TLS handshake, and right before the first HTTP request write, wrapping pre-send failures in `preSendDialError`. `safeUPnPDialContext` binds `net.Dialer.LocalAddr` to `localIP`.
- **Strict token-by-token SOAP 1.1 parser (`parseUPnPSOAPEnvelope`)**: Enforces exact `http://schemas.xmlsoap.org/soap/envelope/` Envelope NS, at most one optional `Header` strictly BEFORE single `Body`, rejects non-whitespace `CharData` outside captured leaf fields / child extension elements inside `Header` (`len(stack) >= 3`, rejecting direct stray text inside `<s:Header>`) / `faultstring` / `faultactor` (including trailing text after `</Envelope>` or stray text inside structural elements), and requires a single direct child of `Body`:
  - `soap:Fault`: only `faultcode`/`faultstring`/`faultactor`/`detail` children (unique, no nested `Fault`), mandatory non-empty `<faultcode>`, `<detail>` containing ONLY `<UPnPError xmlns="urn:schemas-upnp-org:control-1-0">` with ONLY `errorCode` (unique positive integer) and optional `errorDescription`.
  - `<ExpectedActionResponse>` in exact `expectedServiceType` NS: zero child elements for `AddPortMapping`/`DeletePortMapping`, text-only leaf fields for `GetExternalIPAddress`/`GetSpecificPortMappingEntry` (no `DecodeElement`).
- **Correlation-first UDP convergence (`portmapper_udp_protocols.go`)**: `readUDPCreateWithConvergence` extends socket read deadlines through `pc.convergenceDeadline()` when `seal()` fires, ignores uncorrelated packets (up to 32), validates full correlation (`ver`/`op`/`nonce`/`proto=17`/`internalPort` for PCP; `ver`/`op`/`internalPort` for NAT-PMP) BEFORE non-zero error codes, binds single-socket `net.DialUDP("udp4", laddr, raddr)` to `localIP`, and preserves `Uncertain=true` on timeouts/malformed/anomalous replies.

### C. Go & Swift Default `false` + One-Time Legacy `net_prefs.json` Migration (`mesh/netd/net_prefs.go` 102L, `mesh/netd/state.go` 515L, `Packages/SSHMonKit/Sources/SSHMonCore/Mesh/MeshDaemonModels.swift` 297L)
- Extracted `mesh/netd/net_prefs.go` (102L) from `mesh/netd/state.go` (ratcheted `547 -> 515` lines, zero unrelated edits in `state.go`).
- Changed `defaultNetPreferences()` to `EnablePortMap: false`, `EnablePublicSTUN: false`, `DirectOnly: false`; disk-only `schemaVersion = 2` migrates unversioned legacy files once (`DirectOnly`/`PublicSTUNServers` preserved; write failure fails closed and preserves file for retry), fails closed on `schemaVersion > 2` while preserving the file, and preserves explicit opt-in under `schemaVersion == 2`.
- Updated `Packages/SSHMonKit/Sources/SSHMonCore/Mesh/MeshDaemonModels.swift` default init and missing-field `Decodable` init to `enablePortMap = false`, `enablePublicStun = false`.
- Updated `scripts/go-file-size-allowlist.txt`: removed `mesh/netd/portmapper.go 763` and ratcheted `mesh/netd/state.go 547 -> 515`.

### D. Deterministic Unit, Adversarial, & Concurrency Tests (All Files <= 499L)
- `mesh/netd/portmapper_test_helpers_test.go` (328L): Virtual RFC1918 UPnP/UDP harnesses keeping production SSRF, `localIP` binding, `upnpDialContext`, `preSendDialError`, `preSendGateConn`, `DialTLSContext`, no-proxy, no-redirect, and scoped keep-alive transport active; test-only `storeMapping`; deterministic `waitActiveProbeSealed`.
- `mesh/netd/portmapper_test.go` (499L): NAT-PMP/PCP/UPnP finite-lease round-trips & delete ACKs; PCP renewal nonce reuse; UPnP `725` (HTTP 500 & 200), `501`, empty 200, wrong action/service/Envelope NS, duplicate `<Body>`, mixed `<Body>` children, empty `<s:Fault/>`, nested child in `AddPortMappingResponse`, `<Header>` after `<Body>` proving zero `lease=0` requests; multi-endpoint UPnP 725 preservation + SSDP source capture.
- `mesh/netd/portmapper_close_test.go` (492L): Unlocked out-of-order UPnP & concurrent UDP PCP convergence tests (`closedCh` + `sealedCh`); unconverged stalled UPnP create with `401` ownership check proving zero blind `DeletePortMapping` + `Uncertain=true`; rapid `SetEnabled(false)` -> `SetEnabled(true)` owner-wait barrier + public `ProbeAndMap` stale-epoch rejection after full disable->re-enable cycle while `IsEnabled() == true`.
- `mesh/netd/portmapper_convergence_test.go` (389L): PCP (`450ms > 350ms`) & NAT-PMP (`480ms > 400ms`) late commits inside the `600ms` convergence window after `Close()`; uncorrelated wrong-port PCP/NAT-PMP error packets ignored until correlated commit or uncertain cleanup; parent `ctx` cancel & `probeTimeout` refusing to publish late commits and deleting them.
- `mesh/netd/portmapper_delete_test.go` (499L): PCP reply dropped past `350ms` step timeout -> NAT-PMP fallback cleaning the created PCP entry (`Uncertain=true`); PCP/NAT-PMP zero-lease cleanup + `LastProbeRejections()`; malformed PCP preserving `Uncertain=true`; UPnP post-commit hijack EOF, HTTP `302` redirect (evil target untouched), and HTTP `500` empty body verified via `GetSpecificPortMappingEntry` and deleted; UPnP delete Fault/empty/wrong-action/wrong-NS/nested-child failures (`Uncertain=true`); dual cleanup asserting exact order `["pcp", "upnp"]`.
- `mesh/netd/portmapper_ownership_test.go` (469L): UPnP `GetSpecificPortMappingEntry` ownership checks (other LAN client preserved with 0 deletes, `714` settled with 0 deletes, `401` unsupported refuses blind delete and reports `Uncertain=true`); single TCP connection keep-alive reuse (`distinctConns == 1`) across `GET rootDesc.xml` + `POST DeletePortMapping` and `controlURL` mismatch abort; restored same-router `localIP` update + new-`localIP` `Close()`, same-router DHCP change during renewal `Close()` keeping newest reachable `localIP`, and restored different-gateway PCP switch.
- `mesh/netd/portmapper_budget_test.go` (494L): Pre-send UPnP TCP dial & HTTPS TLS handshake aborting immediately on seal/`Close()` (asserting `errors.Is(rerr, io.EOF) || errors.Is(rerr, syscall.ECONNRESET)` + prompt timing), independent TLS handshake timeout on non-`Add` HTTPS probes (`context.Background`, asserting `io.EOF`/`syscall.ECONNRESET`), post-connect pre-`Write` `preSendGateConn` abort via `countingWriteConn` asserting `dialSucceeded == 1`, `underlyingWrites == 0`, `postHits == 0`, `preSendDialError(context.Canceled)`, plus direct `preSendGateConn.Write([]byte("POST /"))` assertion on sealed `dialCtx` (with bounded 200ms `net.Pipe` write deadline); aborted parent-cancel renewal on same UPnP slot preserving newest reachable `localIP` for later `Close()`; single overall `Close()` budget shared across in-flight Round 1 + Round 2; cumulative failure preservation across rounds when a later `Close()` round succeeds.
- `mesh/netd/portmapper_edge_cases_test.go` (348L): `714` after hijack EOF and other-client after convergence timeout both settling `Uncertain=false, Succeeded=true` with 0 deletes; same `localIP` + different `NewInternalPort` (`Uncertain=false`, 0 deletes); malformed `GetSpecificPortMappingEntry` (`Uncertain=true`, 0 blind deletes); `serviceType`-only mismatch aborting delete; 3-request single TCP connection reuse (`GET rootDesc` -> `GetSpecific` -> `DeletePortMapping`, `totalReqs == 3 && distinctConns == 1`); trailing non-whitespace garbage after `</Envelope>` rejected as unconfirmed; HTTP `300` with valid SOAP Fault classified as unconfirmed before SOAP Fault parsing.
- `mesh/netd/portmapper_ssrf_test.go` (486L): Production SSRF & no-proxy/no-redirect checks; UPnP network switch with identical LAN IP `192.168.1.1` + `localIP` and different router `UDN` (Router B gets 0 deletes); vanished `localIP` pre-send failure; UPnP URL alias (`HTTP://192.168.1.1:049152/ctl/IPConn#v2`) no self-delete; NAT-PMP same-gateway different-`localIP` & vanished-interface teardown; deterministic 3-barrier + `closedCh`/`sealedCh` concurrent `-race` stress test.
- `mesh/netd/portmapper_reentrant_test.go` (396L): Synchronous re-entrant `statusChanged` calling `Close()`/`Status()`/`ProbeAndMap()`; NAT-PMP error-2 & PCP timeout delete failures; PCP/NAT-PMP correlation unit tests + strict SOAP tests (`<s:Fault/>`, missing `faultcode`, wrong `UPnPError` NS, duplicate `errorCode`/`Header`, `Header` after `Body`, direct stray text inside `<s:Header>` vs valid child extension element, trailing text, stray structural text, nested `<s:Fault/>` inside `detail`/`UPnPError`/`NewExternalIPAddress`); cancelled same-slot renewal uncertainty retained even after a subsequent confirmed same-slot renewal; SSDP 8->4 cap & single overall `cleanupBudget` exhaustion.
- `mesh/netd/net_prefs_test.go` (273L) & `Packages/SSHMonKit/Tests/SSHMonCoreTests/MeshNetPreferencesDefaultsTests.swift` (61L).

---

## 2. What Was Deleted

- Deleted permanent UPnP fallback (`upnpAddPortMapping(..., 0)` retry path).
- Deleted fire-and-forget UDP delete writes without bounded response checks and discarded UPnP delete errors.
- Deleted blind `DeletePortMapping` on unconfirmed UPnP creates without `GetSpecificPortMappingEntry` ownership verification.
- Deleted production loopback SSRF exemption, default `http.Client` (env proxy + redirects), and production `PortMapper.storeMapping` write path (moved to `_test.go`).
- Deleted implicit-true defaults (`EnablePortMap: true`, `EnablePublicSTUN: true`) in Go `defaultNetPreferences()` and Swift `MeshNetPreferences`.
- Deleted `mesh/netd/portmapper.go 763` legacy allowlist entry from `scripts/go-file-size-allowlist.txt`.

---

## 3. Verification Commands & Results

Executed on the final Round 9 source tree (zero production Go or Swift changes since Round 6 `1b98f6c4`):

1. **Go Race Tests on Round 9 (`netd` + `conn/bypass` incl. `TestNoOSNetworkMutation`)**:
   - Command: `cd mesh && go test -race -count=1 -v ./netd/... ./conn/bypass/...`
   - Outcome: **PASS (exit 0)**
     - `ok sshmon/mesh/netd 55.817s` (all 32 PortMapper / NetPreferences / DaemonStatusPortMapper tests + existing netd tests PASS)
     - `ok sshmon/mesh/netd/cmd/sshmon-netd 26.300s`
     - `ok sshmon/mesh/conn/bypass 12.993s` (`TestNoOSNetworkMutation` scanned 401 production Go files under `mesh` and 10 E2E scripts — PASS)
2. **Standards & `go vet` on Round 9 (`go-file-size` & `go vet` verified on Round 9; zero non-test changes since Round 6)**:
   - `bash scripts/check-go-file-size.sh` -> PASS (`401 non-test files scanned, 68 legacy exceptions`); `cd mesh && go vet ./...` -> PASS
   - `bash scripts/test-all.sh --only standards,go-vet` (Round 7 `17cbe3d4`) -> **`verdict PARTIAL, exit 0`** (`源码一致性: 一致`)
3. **`SSHMonKit` Swift tests (executed on Round 6 `06675c0f`, zero production Go or Swift changes in Rounds 7–9)**:
   - Command: `bash scripts/test-all.sh --only standards,go-vet,swift-sshmonkit`
   - Outcome: **`verdict PARTIAL, exit 0`** (`源码一致性: 一致`)
     - `swift-sshmonkit`: `PASS (0)` (1m56s — **1259 passed, 0 failed, 2 skipped**: 1 env skip Askpass helper, 1 opt-in benchmark)
       - `MeshNetPreferencesDefaultsTests`: **3/3 passed**
     - `required-tests`: `PASS (0)` (`SSHMonCoreTests.ConnectionNetdIntegrationTests/testPlanPTYRoundTripAndExecAgainstRealNetd` PASS)

---

## 4. Evidence Paths

- Round 9 Go `-race -count=1 -v ./netd/... ./conn/bypass/...` full log: `.build/hard-p0-1a-r9-go-race.log`
- Round 7 `test-all` non-stale summary (standards + `go-vet`): `.build/test-all/20261226-214554-75535/summary.txt`
- Round 6 `test-all` non-stale summary (standards + `go-vet` + `swift-sshmonkit` + `required-tests`, production Go & Swift unchanged in R7–R9): `.build/test-all/20261226-213614-46651/summary.txt`
- `MeshNetPreferencesDefaultsTests` log lines (1529–1536): `.build/test-all/20261226-213614-46651/logs/swift-sshmonkit.log`

---

## 5. Frozen Threat-Model Boundaries & Scope Limits (Per Board `#34` §3)

- **UDP post-step-timeout late commit (logged to `BACKLOG.md` on landing)**: Once a PCP step times out (`350ms`) and falls back to NAT-PMP/UPnP, a stateless router committing that timed-out PCP packet after fallback is bounded by the finite 30m lease + best-effort delete + `Uncertain=true, Succeeded=false` reporting (no background long-lived sockets kept open after fallback).
- **Sub-second identical-IP/identical-localIP router swap after router closes TCP (logged to `BACKLOG.md` on landing)**: `upnpCleanupCandidate` reuses a single localIP-bound keep-alive TCP connection across `GET rootDesc.xml`, optional `GetSpecificPortMappingEntry`, and `POST DeletePortMapping`. If a router explicitly closes the TCP connection between requests (preventing keep-alive reuse), a simultaneous physical swap to a second router with identical gateway IP AND identical client `localIP` is outside `HARD-P0-1a`'s threat model.
- **Physical-router limits**: Automated tests use local loopback/virtual-RFC1918 fake UPnP, PCP, and NAT-PMP responders. On physical networks, when an unconfirmed UPnP create times out past `defaultCreateConvergenceTimeout` (`600ms`), follow-up `GetSpecificPortMappingEntry` settles cleanly (`Uncertain=false, Succeeded=true`, zero deletes) if the router returns `714 NoSuchEntry` or proves another LAN client owns the port; otherwise (unsupported/rejected/malformed/timed-out ownership check, unconverged UDP create, or teardown replies dropped past `defaultPortMapCleanupBudget` `2000ms`), `PortMapper` guarantees bounded return time, zero post-seal publication, zero blind UPnP deletion, and explicit `Succeeded=false, Uncertain=true` status.
- **Gate scope**: This card ran `standards`, `go-vet`, `swift-sshmonkit` (`verdict PARTIAL`), and `go test -race -count=1 ./netd/... ./conn/bypass/...`. Full dual-track (`--track direct` + `--track mas`) `./scripts/test-all.sh` (including `macos-app`, `ios-build`, `ios-tests`, `swift-swiftterm`) remains for the joint milestone/release gate.
- **Explicitly deferred to `P0-1b` (`ACC M2`)**: Offline zero-socket `MeshRuntime` lifecycle (`lanDiscoverer`, `PortMapper`, STUN creation moved under `MeshRuntime`) per `ACC-00-interface.md` §6.1; `daemon.go`, `magicsock.go`, `conn_preferences.go`, `mesh/conn/wire.go`, `mesh/proto/**`, and `App/**` were not modified.
