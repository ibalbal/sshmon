# SHARED-host-attach-go Delivery Result

- **Base commit**: `0f8f3bb7`
- **Branch**: `swarm-shared-host-attach-go-0116e083`
- **Scope**: Go backend half of shared guest PTY watch, direct takeover (`claim_control`), detach, and terminate for verified host owners while preserving strict cross-guest and cross-account isolation.

## What Was Changed

1. **Host owner attachment authorization & fail-closed isolation** ([`mesh/ptyhost/caller.go`](mesh/ptyhost/caller.go))
   - Removed the `s.grantID != "" && !c.IsGuest` rejection (`"only the opening guest can attach"`) in `(*Session).AuthorizeCaller`, delegating attachment rights to `(*Session).authorizeView`.
   - Strengthened `Caller.validateIdentity` to reject contradictory `Local && IsGuest` identities.
   - Tightened `(*Session).authorizeView` and `(*Session).callerAccessScopeLocked` so cross-account shared sessions (`s.grantID != ""`) allow:
     - `c.Local` (`PTYAccessScopeOwner`),
     - verified same-account remote owner (`!c.IsGuest && s.hostUserID != "" && strings.TrimSpace(c.UserID) == s.hostUserID`, `PTYAccessScopeOwner`),
     - the exact opening guest (`c.IsGuest`, matching `GrantID`, `ShareID`, `UserID`, and unexpired deadline, `PTYAccessScopeGuest`),
     - while failing closed for remote non-local callers when `s.hostUserID == ""` and denying all other guests, expired grants, and unrelated accounts.
2. **Structural exclusive write-mode invariant on guest-shared sessions** ([`mesh/ptyhost/arbitration.go`](mesh/ptyhost/arbitration.go), [`mesh/ptyhost/create.go`](mesh/ptyhost/create.go))
   - Enforced in `(*Session).effectiveWriteModeLocked()` that guest-shared sessions (`s.grantID != ""`) always operate in `PTYWriteModeExclusive`, unifying input (`inputData`), resize (`inputResize`, `commitAttachmentSize`), handshake, presence, and snapshot views so read-only watch observers cannot write/resize and host `claim_control` takeover immediately blocks demoted guest input/resize with `control_denied`.
   - Rejected `PTYControlSetWriteMode("shared")` on guest-shared sessions with `control_denied`, and rejected guest `GetOrCreate` / `PTYCtrlCreateSession` requests specifying `WriteMode: "shared"` with `ErrCallerDenied`.
3. **Host-owner attribution fallback for inbound guest tickets** ([`mesh/netd/pty_inbound.go`](mesh/netd/pty_inbound.go))
   - Updated `(*Daemon).resolvePTYCallerIdentity` to populate `OwnerUserID` via `cmp.Or(strings.TrimSpace(ticketPayload.OwnerUserID), localID.UserID)` so `s.hostUserID` is reliably recorded even if a grant ticket omits `OwnerUserID`.
4. **Hosted resume verification** ([`mesh/connsvc/stream_pty_hosted.go`](mesh/connsvc/stream_pty_hosted.go))
   - Verified end-to-end that guest-opened local PTYs have `AttachmentMetadata() == nil`, resolve to `localHostedPTY` in `hostedPTYMetadata(pty)`, match `target: {local: true}` (`RouteLocal`), attach as `observer` (`AccessScope: "owner"`) on `attachIntent: "observe"` and `attachIntent: "auto"` without a matching host lease, survive observer watch close (`POST /v1/conn/sessions/{id}/close` and `PTYFrameDetach`), support direct takeover via `claim_control`, and terminate cleanly via `DELETE /v1/conn/pty-sessions/{id}` and controller `PTYFrameClose`. No patch to `stream_pty_hosted.go` was needed.

## What Was Deleted

- Removed the legacy owner-attach denial branch (`if s.grantID != "" && !c.IsGuest { return callerDeniedError("only the opening guest can attach") }`) in `(*Session).AuthorizeCaller` (`mesh/ptyhost/caller.go`).

## Tests Added / Updated

- [`mesh/ptyhost/info_test.go`](mesh/ptyhost/info_test.go): updated `TestPTYAccessByOpenerAndCaller` (`share/local` and `share/own` attach expectations updated to `true`; added `wrongAccountOwner` denial cases across all opener kinds).
- [`mesh/ptyhost/shared_host_attach_test.go`](mesh/ptyhost/shared_host_attach_test.go): added `TestSharedSessionHostOwnerWatchTakeoverDetachTerminate` and `TestSharedSessionHostTerminateWhileObservingAndIsolation` covering local & remote same-account owner watch (`observe` and `auto` with guest lease), exclusive writeMode enforcement (`set_write_mode("shared")` & guest `CreateSession(WriteMode: "shared")` denied), unchanged PTY dimensions while watching/observing resize, live fanout, host watch detach keeping guest alive, `claim_control` takeover + guest demotion + `control_denied` + invalidated guest lease + resize blocking, controller `PTYFrameClose` with `PTYFrameExit`, observer `PTYCtrlTerminateSession`, and strict cross-guest / wrong-share / wrong-account / expired / unattributed-session / owner-private isolation.
- [`mesh/connsvc/stream_pty_shared_host_test.go`](mesh/connsvc/stream_pty_shared_host_test.go): added `TestHostedSharedGuestPTYLocalOwnerWatchTakeoverDetachAndDelete` and `TestHostedSharedGuestPTYHostCloseAfterTakeoverDeliversExit` covering end-to-end HTTP `GET /v1/conn/pty-sessions`, `POST /v1/conn/ticket` (`target: {local: true}` + `resume`), `GET /v1/conn/stream/pty`, observer watch & resize isolation, `POST /v1/conn/sessions/{id}/close` on observer stream keeping guest alive, `claim_control` takeover + guest demotion + invalidated guest lease, `DELETE /v1/conn/pty-sessions/{id}`, and controller `PTYFrameClose` delivering `PTYFrameExit` to both host and guest.
- [`mesh/netd/pty_control_routes_test.go`](mesh/netd/pty_control_routes_test.go): added `TestInboundSharedPTYAllowsSameAccountOwnerAndDeniesOtherGuests` covering `resolvePTYCallerIdentity` owner fallback and `openInboundPTY` authorization for same-account remote owner vs other guest / wrong account.

## Verification & Command Summary

- `cd mesh && go vet ./...` — **PASS** (0 issues)
- `cd mesh && go test -race ./ptyhost/...` — **PASS** (74 tests PASS, 0 FAIL)
- `cd mesh && go test -race -count=1 ./connsvc/... ./conn/...` — **PASS** (320 tests PASS across `connsvc`, `connsvc/openssh`, `conn`, `conn/bypass`, `conn/sockopt`, 0 FAIL)
- `cd mesh && go test -race -count=1 -run "TestPTYControl|TestPeerPTY|TestInboundSharedPTY|TestAgentBroker" ./netd/...` — **PASS** (12 tests PASS, 0 FAIL)
- `bash scripts/check-apple-standards.sh` — **PASS** (0 failures; all touched/added Go files `<= 402` lines, strictly `<= 500`)
- `git diff --check 0f8f3bb7` — **PASS** (clean)

## Codex 6.3 Adversarial Review

- **Evidence**: [`docs/refactor/dispatch/SHARED-host-attach-go-review-codex.last.md`](../dispatch/SHARED-host-attach-go-review-codex.last.md)
- **Round 1**: `VERDICT: REJECT` (`P0: 1 | P1: 0 | P2: 1`) — identified that guest-enabled `writeMode=shared` bypassed read-only watch and post-takeover guest write/resize blocking; also noted missing direct assertions for watch size invariance and invalidated guest lease.
- **Round 2**: **`VERDICT: APPROVE`** (**`P0: 0 | P1: 0 | P2: 1`**) — confirmed structural fix closes the P0 completely with no regressions. Remaining P2 (testing invalidated guest lease reuse with the original `ClientInstanceID` in addition to a fresh `ClientInstanceID`) is a minor test-coverage suggestion and non-blocking.

## Unfinished Items

- None (Go backend half complete; Swift/App UI half is owned separately).
