# AirTTY MySQL 8.4 High-Availability & Multi-Region Relay Operations Guide

This runbook covers migrating AirTTY's self-hosted control plane from single-node SQLite (WAL) to **MySQL 8.4 InnoDB Cluster / Group Replication**, tuning GORM connection pools, executing Point-in-Time Recovery (PITR) backups, archiving and verifying tamper-evident SHA-256 audit chains, and performing zero-downtime rolling upgrades across `SMUR` UDP fallback relays.

Related manifests:
- [docker-compose.ha.yml](../deploy/cluster/docker-compose.ha.yml)
- [relay-regions.example.yaml](../deploy/cluster/relay-regions.example.yaml)
- [k8s-relay-daemonset.yaml](../deploy/cluster/k8s-relay-daemonset.yaml)

---

## 1. Architecture & Shared Invariants

| Component | Statefulness | Notes |
| --- | --- | --- |
| `airtty-server` (control plane) | Stateless (DB-backed) | Terminates REST API, `/ws/signal`, `/relay` WSS fallback, dual-port STUN (`3478/3479`), APNs outbox |
| `server_keys` table | Shared singleton row (`ed25519_primary`) | Holds persistent Ed25519 key pair used for JWTs, `GrantTicket`s, AES-256-GCM connector secret sealing, and `SMUR` UDP relay HMAC tokens |
| `airtty-relay` (`SMUR` UDP) | Soft-state peer map (`65s` TTL) | Validates 2-hour HMAC-SHA256 tokens using `server_keys` private key seed; zero cross-region gossip required |
| MySQL 8.4 InnoDB Cluster | Durable primary + 2+ replicas | `utf8mb4` / `utf8mb4_0900_ai_ci`, GTID enabled, `READ-COMMITTED`; serializes team RBAC, sole-owner guards, and `team_audit_logs` `seq` appends via `SELECT ... FOR UPDATE` on `teams.id` |

> **Licensing note (N5):** Single-seat teams and a single relay region work without a paid license. Adding a 2nd+ member to a team (`POST /api/v1/teams/{id}/members`) or registering a 2nd+ relay region (`POST /api/v1/admin/relays`) requires an active offline Ed25519 `team` or `enterprise` license (`AIRTTY_LICENSE_KEY`).

---

## 2. Single-Node SQLite → MySQL 8.4 Migration

Perform the cutover inside a brief maintenance window (typically 2–5 minutes for fleets under 5,000 nodes).

### Step 2.1 — Provision MySQL 8.4 Database & Least-Privilege User

```sql
CREATE DATABASE airtty
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_0900_ai_ci;

CREATE USER 'airtty_app'@'10.%'
  IDENTIFIED BY '<STRONG_RANDOM_PASSWORD>'
  REQUIRE SSL;

GRANT SELECT, INSERT, UPDATE, DELETE, CREATE, ALTER, INDEX, REFERENCES
  ON airtty.* TO 'airtty_app'@'10.%';
FLUSH PRIVILEGES;
```

*(After `AutoMigrate` finishes in tightly locked-down clusters, `CREATE`/`ALTER`/`INDEX` can be revoked during steady-state operation and temporarily re-granted during version upgrades.)*

### Step 2.2 — Pre-Initialize the Target Schema with `airtty-server`

Boot one staging `airtty-server` pointing at the **empty** MySQL database so GORM creates every table, index, and `varchar(64)`/`varchar(191)` column using exact production definitions:

```bash
SSHMON_DB_DRIVER=mysql \
SSHMON_DB_DSN="airtty_app:${MYSQL_PASSWORD}@tcp(mysql-router.internal:6446)/airtty?parseTime=true&loc=UTC&charset=utf8mb4&collation=utf8mb4_0900_ai_ci&tls=true" \
SSHMON_STUN_PORT_1=-1 SSHMON_STUN_PORT_2=-1 SSHMON_UDP_RELAY_PORT=-1 \
airtty-server -listen 127.0.0.1:18090
```

Stop it immediately after startup completes, then remove the auto-generated bootstrap `server_keys` and `server_settings` rows so your real SQLite `ed25519_primary` key (which preserves all active JWTs, encrypted `team_connector_secrets`, and `GrantTicket`s!) can be imported cleanly:

```sql
TRUNCATE TABLE server_keys;
TRUNCATE TABLE server_settings;
```

### Step 2.3 — Freeze SQLite & Take an Atomic Snapshot

```bash
# Stop the single-node service to prevent split-brain writes.
systemctl stop airtty-server

# Checkpoint WAL cleanly into a single self-contained snapshot file.
sqlite3 /data/airtty.db "PRAGMA wal_checkpoint(TRUNCATE);"
sqlite3 /data/airtty.db ".backup '/backups/airtty-pre-mysql-$(date -u +%Y%m%dT%H%M%SZ).db'"
chmod 0600 /backups/airtty-pre-mysql-*.db
```

### Step 2.4 — Copy Data Table-by-Table (Preserve `server_keys` & Exact `created_at_ms`)

Export CSV/SQL per table (or use `sqlite3` with strict UTF-8 & integer preservation) for all schema tables:

1. Core identity & keys: `server_keys`, `server_settings`, `users`, `passkey_credentials`, `refresh_tokens`, `watch_tokens`
2. Fleet & shares: `nodes`, `share_codes`, `share_grants`, `share_session_collabs`
3. Telemetry & push: `push_device_tokens`, `alert_rule_configs`, `alert_events`, `notification_outbox`
4. Inbox, snippets & M4 orchestration: `workspaces`, `session_events`, `approvals`, `node_inbox_commands`, `user_snippets`, `decision_gates`, `webhook_secrets`, `webhook_events`
5. M5 governance & relays: `teams`, `team_members`, `team_audit_logs`, `team_connector_secrets`, `relay_regions`

> **Critical integrity rule:** Never rewrite `team_audit_logs.summary_redacted`, `team_audit_logs.created_at_ms`, `team_audit_logs.prev_hash`, or `team_audit_logs.entry_hash` during migration. Modifying even one byte (e.g., whitespace trimming or charset mojibake) will invalidate the SHA-256 chain.

### Step 2.5 — Verify Counts & Audit Chains Before Opening Traffic

1. Compare `COUNT(*)` for every table between SQLite and MySQL.
2. Start `airtty-server-primary` against MySQL (`SSHMON_DB_DRIVER=mysql`).
3. Confirm `GET /healthz` returns `{"ok":true}`.
4. For every migrated team, call:
   ```bash
   curl -fsS -H "Authorization: Bearer ${TOKEN}" \
     "https://api.example.com/api/v1/teams/${TEAM_ID}/audit/verify"
   ```
   Verify `"valid": true` and `"checkedCount"` equals the SQLite row count.
5. Verify one existing user can authenticate and existing encrypted connector secrets (`team_connector_secrets`) verify incoming Slack/Linear test signatures (proving `server_keys` migrated intact).
6. Bring up `airtty-server-secondary` and regional `airtty-relay` instances.

**Rollback:** Keep the SQLite snapshot untouched for at least 7 days. If cutover fails before external writes resume, stop MySQL-backed replicas and restart the SQLite instance on the preserved `/data/airtty.db`.

---

## 3. MySQL 8.4 Group Replication / InnoDB Cluster Baseline

Recommended 3-node (single-primary) InnoDB Cluster configuration (`my.cnf`):

```ini
[mysqld]
character-set-server            = utf8mb4
collation-server                = utf8mb4_0900_ai_ci
default-storage-engine          = InnoDB
transaction-isolation           = READ-COMMITTED

# Durability & Group Replication prerequisites
gtid-mode                       = ON
enforce-gtid-consistency        = ON
binlog-format                   = ROW
binlog-row-image                = FULL
binlog-checksum                 = NONE
log-replica-updates             = ON
binlog-expire-logs-seconds      = 604800   # 7 days on disk; ship off-box for longer PITR
innodb-flush-log-at-trx-commit  = 1
sync-binlog                     = 1

# Group Replication flow control & split-brain safety
group_replication_consistency               = BEFORE_ON_PRIMARY_FAILOVER
group_replication_unreachable_majority_timeout = 30
group_replication_autorejoin_tries          = 3
require-secure-transport                    = ON

# Concurrency sizing (adjust innodb_buffer_pool_size to 60-70% of dedicated DB RAM)
max-connections                 = 500
innodb-buffer-pool-size         = 4G
innodb-lock-wait-timeout        = 10
```

Place **MySQL Router** (read-write port `6446`) in front of the cluster so primary failover redirects `airtty-server` connections cleanly without DNS cache lag.

---

## 4. GORM Connection Pool & DSN Tuning

In `mesh/server/models.go` (`OpenDB`), MySQL pools are configured per `airtty-server` / `airtty-relay` instance as:

- `SetMaxOpenConns(50)`
- `SetMaxIdleConns(10)`
- `SetConnMaxLifetime(5 * time.Minute)`

**Capacity formula:**

```text
required max_connections >= (total control-plane + relay replicas) * 50 + 50 (admin/backup/router headroom)
```

For example, 2 control-plane replicas + 6 regional relay replicas = `8 * 50 + 50 = 450` (set `max_connections = 500`).

**Recommended production DSN parameters:**

```text
user:password@tcp(mysql-router.internal:6446)/airtty?parseTime=true&loc=UTC&charset=utf8mb4&collation=utf8mb4_0900_ai_ci&tls=true&timeout=5s&readTimeout=10s&writeTimeout=10s&interpolateParams=false
```

- Keep `parseTime=true&loc=UTC` so `time.Time` comparisons (`expires_at`, `revoked_at`, `next_attempt_at`) remain strictly UTC.
- Keep `timeout=5s&readTimeout=10s&writeTimeout=10s` so dead sockets are recycled swiftly on primary failover.
- Use `tls=true` (or `tls=custom` with your internal CA) in all non-loopback environments.

---

## 5. Point-in-Time Recovery (PITR) Backups

Combine **daily consistent full dumps** with **continuous encrypted binary log shipping**:

### Daily Logical Snapshot (Online, Non-Blocking)

```bash
mysqldump \
  --host=mysql-backup-replica.internal \
  --single-transaction \
  --routines=false \
  --triggers=false \
  --source-data=2 \
  --set-gtid-purged=ON \
  --default-character-set=utf8mb4 \
  --ssl-mode=REQUIRED \
  airtty | zstd -T0 -3 > "/backups/airtty-full-$(date -u +%Y%m%dT%H%M%SZ).sql.zst"
```

*(For databases > 20 GiB, prefer MySQL Shell `util.dumpInstance()` or Percona XtraBackup 8.4 for parallel physical backup/restore.)*

### Encrypt & Ship Binary Logs

1. Archive rotated `binlog.000*` files every 5 minutes to versioned, server-side-encrypted object storage (with Object Lock / immutability where required).
2. Store encryption keys (`KMS` / `age` private key) separately from the backup bucket.
3. Run a **monthly automated restore drill** into an isolated MySQL 8.4 container:
   - Restore the latest full dump.
   - Replay binlogs up to a target timestamp (`mysqlbinlog --stop-datetime="YYYY-MM-DD HH:MM:SS" --skip-gtids ...`).
   - Run `GET /api/v1/teams/{id}/audit/verify` on every team to validate zero hash-chain corruption.

---

## 6. SHA-256 Hash-Chained Audit Log Archival & Verification

Every row in `team_audit_logs` links to the prior sequence number for its `team_id`:

- Genesis (`seq = 1`): `prevHash` = 64 ASCII `'0'` characters.
- Canonical digest (`entryHash`):
  ```text
  sha256_hex("airtty-audit-v1:" + json.Marshal([
    teamId,
    seq,
    actorUserId,
    action,
    targetType,
    targetId,
    summaryRedacted,
    createdAtUnixMs,
    prevHash
  ]))
  ```
- JSON array framing prevents newline/delimiter injection. Go's standard `encoding/json.Marshal` escaping applies (`<`, `>`, `&` escaped as `\u003c`, `\u003e`, `\u0026`).
- All `summaryRedacted` values pass through `proto.RedactPreview` and are clamped to `<= 1024` UTF-8 bytes prior to hashing.

### Live Verification & NDJSON Export

```bash
# Verify entire hash chain inside server (any team member)
curl -fsS -H "Authorization: Bearer ${MEMBER_TOKEN}" \
  "https://api.example.com/api/v1/teams/${TEAM_ID}/audit/verify"

# Export up to 1000 ordered entries as NDJSON (team owner/admin only)
curl -fsS -H "Authorization: Bearer ${ADMIN_TOKEN}" \
  "https://api.example.com/api/v1/teams/${TEAM_ID}/audit/export?limit=1000" \
  -o "airtty-audit-${TEAM_ID}-$(date -u +%Y%m%d).ndjson"
```

### Offline WORM Archival Checklist

1. Export `airtty-audit.ndjson` on a scheduled timer and compute a detached SHA-256 checksum / timestamped anchor of `(teamId, headSeq, headHash)`.
2. Upload to WORM / S3 Object Lock (Compliance Mode) storage.
3. **Never delete or prune `team_audit_logs` rows starting from the middle** — doing so creates a sequence gap (`firstBrokenSeq`) detected by `/audit/verify`. If cold-archiving an old team's logs after retention expiry, archive the entire verified segment first and record the anchor checkpoint offline.

---

## 7. Zero-Downtime Rolling Upgrades for `SMUR` UDP Relays

Because AirTTY's `SMUR` relay tokens are stateless HMAC-SHA256 tokens (`2h` TTL) derived from the shared `server_keys` Ed25519 seed, and peer registration mappings expire in `65s`, regional relays upgrade without terminating sessions globally:

1. **Pre-flight:** Ensure at least 2 healthy relay replicas exist in the target region (or a healthy backup region in `GET /api/v1/relays/recommended`) and that `PodDisruptionBudget` (`minAvailable: 1`) is active.
2. **Database migrations first (additive only):** Always deploy a new backward-compatible `airtty-server` image to `primary` first when schema additions exist; GORM `AutoMigrate` adds new tables/columns without dropping live columns.
3. **Drain regional relay (for standalone regional PoP maintenance):**
   - Lower traffic preference or remove the maintenance PoP from `/api/v1/admin/relays` before stopping its process so newly scheduled clients pick alternate healthy regions.
   - Allow `terminationGracePeriodSeconds: 75` (`> 65s` `SMUR` peer TTL) so active P2P/QUIC streams migrate seamlessly to the replacement replica or direct hole-punched path.
4. **Roll pods one at a time:**
   ```bash
   kubectl -n airtty-system set image deployment/airtty-relay-us-west \
     airtty-relay=ghcr.io/your-org/airtty-server@sha256:<NEW_DIGEST>
   kubectl -n airtty-system rollout status deployment/airtty-relay-us-west --timeout=5m
   ```
5. **Post-upgrade checks:**
   - Verify `GET /healthz` returns `200 {"ok":true}` on every pod.
   - Confirm UDP ports `3478`, `3479`, `3480` are reachable with `externalTrafficPolicy: Local` (preserving real client source IPs for NAT detection).
   - Verify `GET /api/v1/relays/recommended` lists the upgraded region with `healthy: true` in the expected sort order (`healthy DESC, weight DESC, rttMsHint ASC, regionCode ASC`).
   - Run `GET /api/v1/teams/{id}/audit/verify` on a canary team.
