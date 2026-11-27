package server

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"hash/fnv"
	"math"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

const (
	numSnapshotShards       = 32
	snapshotRingCapacity    = 30
	maxCatalogHosts         = 128
	activeViewerWindow      = 30 * time.Second
	fastSyncIntervalSeconds = 3
	idleSyncIntervalSeconds = 15
	watchTokenPrefix        = "smw_"
	watchTokenHexLen        = 48
)

// NodeHostUUID returns nodeID directly (canonicalized lowercase) if it is already a valid UUID,
// otherwise derives a deterministic UUIDv5 in NameSpaceOID with prefix "sshmon-node:".
func NodeHostUUID(nodeID string) string {
	trimmed := strings.TrimSpace(nodeID)
	if u, err := uuid.Parse(trimmed); err == nil {
		return u.String()
	}
	return uuid.NewSHA1(uuid.NameSpaceOID, []byte("sshmon-node:"+trimmed)).String()
}

type pointRing30 struct {
	buf           [snapshotRingCapacity]proto.SnapshotPoint
	start         int
	count         int
	lastSampledAt int64
}

func (r *pointRing30) Append(sampledAt int64, val *float64) {
	if sampledAt <= 0 || val == nil {
		return
	}
	v := *val
	if math.IsNaN(v) || math.IsInf(v, 0) || v < 0 || v > 100 {
		return
	}
	if r.lastSampledAt > 0 && sampledAt <= r.lastSampledAt {
		return
	}
	r.lastSampledAt = sampledAt
	valCopy := v
	pt := proto.SnapshotPoint{
		SampledAt: sampledAt,
		Value:     &valCopy,
	}
	if r.count < snapshotRingCapacity {
		idx := (r.start + r.count) % snapshotRingCapacity
		r.buf[idx] = pt
		r.count++
		return
	}
	r.buf[r.start] = pt
	r.start = (r.start + 1) % snapshotRingCapacity
}

func (r *pointRing30) Slice() []proto.SnapshotPoint {
	if r.count == 0 {
		return []proto.SnapshotPoint{}
	}
	out := make([]proto.SnapshotPoint, r.count)
	for i := 0; i < r.count; i++ {
		src := r.buf[(r.start+i)%snapshotRingCapacity]
		var valPtr *float64
		if src.Value != nil {
			vc := *src.Value
			valPtr = &vc
		}
		out[i] = proto.SnapshotPoint{
			SampledAt: src.SampledAt,
			Value:     valPtr,
		}
	}
	return out
}

type hostSnapshotEntry struct {
	hostID                string
	name                  string
	status                string
	source                string // "report" | "netd"
	sourceNodeID          string
	sampledAt             *int64
	cpuPercent            *float64
	memoryPercent         *float64
	temperatureCelsius    *float64
	receiveBytesPerSecond *float64
	sendBytesPerSecond    *float64
	diskPercent           *float64
	cpuRing               pointRing30
	memRing               pointRing30
	updatedAt             time.Time
}

func (e *hostSnapshotEntry) toProto() proto.HostSnapshot {
	var sampledCopy *int64
	if e.sampledAt != nil {
		ts := *e.sampledAt
		sampledCopy = &ts
	}
	return proto.HostSnapshot{
		SchemaVersion:         1,
		HostID:                e.hostID,
		Name:                  e.name,
		Status:                e.status,
		SampledAt:             sampledCopy,
		CPUPercent:            cloneFloatPtr(e.cpuPercent),
		MemoryPercent:         cloneFloatPtr(e.memoryPercent),
		TemperatureCelsius:    cloneFloatPtr(e.temperatureCelsius),
		ReceiveBytesPerSecond: cloneFloatPtr(e.receiveBytesPerSecond),
		SendBytesPerSecond:    cloneFloatPtr(e.sendBytesPerSecond),
		DiskPercent:           cloneFloatPtr(e.diskPercent),
		CPUHistory:            e.cpuRing.Slice(),
		MemoryHistory:         e.memRing.Slice(),
	}
}

type userSnapshotState struct {
	lastViewerPollAt time.Time
	hosts            map[string]*hostSnapshotEntry
}

type snapshotShard struct {
	mu    sync.RWMutex
	users map[string]*userSnapshotState
}

// SnapshotPool stores multi-host live scalar metrics and 30-point curves strictly in memory,
// sharded by userID with zero database disk writes.
type SnapshotPool struct {
	shards [numSnapshotShards]snapshotShard
}

func NewSnapshotPool() *SnapshotPool {
	p := &SnapshotPool{}
	for i := range p.shards {
		p.shards[i].users = make(map[string]*userSnapshotState)
	}
	return p
}

func (p *SnapshotPool) shardFor(userID string) *snapshotShard {
	h := fnv.New32a()
	_, _ = h.Write([]byte(userID))
	return &p.shards[h.Sum32()%numSnapshotShards]
}

func (p *SnapshotPool) getOrCreateUserLocked(sh *snapshotShard, userID string) *userSnapshotState {
	u, ok := sh.users[userID]
	if !ok {
		u = &userSnapshotState{
			hosts: make(map[string]*hostSnapshotEntry),
		}
		sh.users[userID] = u
	}
	return u
}

// RecordViewerPoll records that a mobile/watch viewer polled snapshots for userID at now.
func (p *SnapshotPool) RecordViewerPoll(userID string, now time.Time) {
	if userID == "" {
		return
	}
	sh := p.shardFor(userID)
	sh.mu.Lock()
	u := p.getOrCreateUserLocked(sh, userID)
	if now.After(u.lastViewerPollAt) {
		u.lastViewerPollAt = now
	}
	sh.mu.Unlock()
}

// RecommendedIntervalSeconds returns 3s if a viewer polled within the last 30s, otherwise 15s.
func (p *SnapshotPool) RecommendedIntervalSeconds(userID string, now time.Time) int {
	if userID == "" {
		return idleSyncIntervalSeconds
	}
	sh := p.shardFor(userID)
	sh.mu.RLock()
	u := sh.users[userID]
	var last time.Time
	if u != nil {
		last = u.lastViewerPollAt
	}
	sh.mu.RUnlock()

	if !last.IsZero() {
		age := now.Sub(last)
		if age >= -5*time.Second && age <= activeViewerWindow {
			return fastSyncIntervalSeconds
		}
	}
	return idleSyncIntervalSeconds
}

// UpsertReportedHost updates a user's in-memory snapshot entry from POST /api/v1/snapshots/report.
func (p *SnapshotPool) UpsertReportedHost(userID, sourceNodeID string, h proto.ScalarHostSnapshot, hostUUID string, now time.Time) proto.HostSnapshot {
	sh := p.shardFor(userID)
	sh.mu.Lock()
	defer sh.mu.Unlock()

	u := p.getOrCreateUserLocked(sh, userID)
	entry, exists := u.hosts[hostUUID]
	if !exists {
		entry = &hostSnapshotEntry{
			hostID: hostUUID,
		}
		u.hosts[hostUUID] = entry
	}

	name := sanitizeSnapshotName(h.Name)
	if name != "" {
		entry.name = name
	} else if entry.name == "" {
		entry.name = "Host"
	}
	entry.status = normalizeSnapshotStatus(h.Status)
	entry.source = "report"
	entry.sourceNodeID = strings.TrimSpace(sourceNodeID)
	entry.updatedAt = now

	var sampledMS int64
	if h.SampledAt != nil && h.SampledAt.Int64() > 0 {
		sampledMS = h.SampledAt.Int64()
		ts := sampledMS
		entry.sampledAt = &ts
	}

	cpu := sanitizePercentPtr(h.CPUPercent)
	mem := sanitizePercentPtr(h.MemoryPercent)
	temp := sanitizeTemperaturePtr(h.TemperatureCelsius)
	rx := sanitizeRatePtr(h.ReceiveBytesPerSecond)
	tx := sanitizeRatePtr(h.SendBytesPerSecond)
	disk := sanitizePercentPtr(h.DiskPercent)

	entry.cpuPercent = cpu
	entry.memoryPercent = mem
	entry.temperatureCelsius = temp
	entry.receiveBytesPerSecond = rx
	entry.sendBytesPerSecond = tx
	entry.diskPercent = disk

	if sampledMS > 0 {
		entry.cpuRing.Append(sampledMS, cpu)
		entry.memRing.Append(sampledMS, mem)
	}

	return entry.toProto()
}

// UpsertNodeMetrics updates a netd node's in-memory snapshot entry from /ws/signal "metrics" piggyback.
func (p *SnapshotPool) UpsertNodeMetrics(ownerUserID, nodeID, nodeName string, m proto.NodeMetricsPayload, now time.Time) proto.HostSnapshot {
	hostUUID := NodeHostUUID(nodeID)
	sampledMS := m.SampledAt
	if sampledMS <= 0 {
		sampledMS = now.UnixMilli()
	}
	// Guard against extreme clock skew from remote node
	nowMS := now.UnixMilli()
	if sampledMS > nowMS+5000 || sampledMS < nowMS-60000 {
		sampledMS = nowMS
	}

	cpu := sanitizePercentPtr(m.CPUPercent)
	mem := sanitizePercentPtr(m.MemoryPercent)
	disk := sanitizePercentPtr(m.DiskPercent)
	rx := sanitizeRatePtr(m.ReceiveBytesPerSecond)
	tx := sanitizeRatePtr(m.SendBytesPerSecond)
	temp := sanitizeTemperaturePtr(m.TemperatureCelsius)

	sh := p.shardFor(ownerUserID)
	sh.mu.Lock()
	defer sh.mu.Unlock()

	u := p.getOrCreateUserLocked(sh, ownerUserID)
	entry, exists := u.hosts[hostUUID]
	if !exists {
		entry = &hostSnapshotEntry{
			hostID: hostUUID,
		}
		u.hosts[hostUUID] = entry
	}

	cleanName := sanitizeSnapshotName(nodeName)
	if cleanName != "" {
		entry.name = cleanName
	} else if entry.name == "" {
		entry.name = "Mesh Node"
	}
	entry.status = proto.SnapshotStatusConnected
	entry.source = "netd"
	entry.sourceNodeID = nodeID
	ts := sampledMS
	entry.sampledAt = &ts
	entry.cpuPercent = cpu
	entry.memoryPercent = mem
	entry.diskPercent = disk
	entry.receiveBytesPerSecond = rx
	entry.sendBytesPerSecond = tx
	entry.temperatureCelsius = temp
	entry.updatedAt = now

	entry.cpuRing.Append(sampledMS, cpu)
	entry.memRing.Append(sampledMS, mem)

	return entry.toProto()
}

// MarkNodeDisconnected marks a netd node's snapshot entry disconnected in memory when /ws/signal drops.
func (p *SnapshotPool) MarkNodeDisconnected(ownerUserID, nodeID string, now time.Time) {
	if ownerUserID == "" || nodeID == "" {
		return
	}
	hostUUID := NodeHostUUID(nodeID)
	sh := p.shardFor(ownerUserID)
	sh.mu.Lock()
	if u := sh.users[ownerUserID]; u != nil {
		if entry, ok := u.hosts[hostUUID]; ok && entry.source == "netd" {
			entry.status = proto.SnapshotStatusDisconnected
			entry.updatedAt = now
		}
	}
	sh.mu.Unlock()
}

// RemoveNodeHost deletes a node's in-memory entry when the node is deleted.
func (p *SnapshotPool) RemoveNodeHost(ownerUserID, nodeID string) {
	if ownerUserID == "" || nodeID == "" {
		return
	}
	hostUUID := NodeHostUUID(nodeID)
	sh := p.shardFor(ownerUserID)
	sh.mu.Lock()
	if u := sh.users[ownerUserID]; u != nil {
		delete(u.hosts, hostUUID)
	}
	sh.mu.Unlock()
}

// RemoveUser clears all in-memory snapshot state for a deleted user.
func (p *SnapshotPool) RemoveUser(userID string) {
	if userID == "" {
		return
	}
	sh := p.shardFor(userID)
	sh.mu.Lock()
	delete(sh.users, userID)
	sh.mu.Unlock()
}

type hostSnapshotWithMeta struct {
	snap   proto.HostSnapshot
	source string
}

func (p *SnapshotPool) listUserHosts(userID string) map[string]hostSnapshotWithMeta {
	sh := p.shardFor(userID)
	sh.mu.RLock()
	defer sh.mu.RUnlock()

	u := sh.users[userID]
	if u == nil || len(u.hosts) == 0 {
		return make(map[string]hostSnapshotWithMeta)
	}
	out := make(map[string]hostSnapshotWithMeta, len(u.hosts))
	for k, e := range u.hosts {
		out[k] = hostSnapshotWithMeta{
			snap:   e.toProto(),
			source: e.source,
		}
	}
	return out
}

func (p *SnapshotPool) getHostWithSource(userID, hostUUID string) (proto.HostSnapshot, string, bool) {
	sh := p.shardFor(userID)
	sh.mu.RLock()
	defer sh.mu.RUnlock()

	u := sh.users[userID]
	if u == nil {
		return proto.HostSnapshot{}, "", false
	}
	e, ok := u.hosts[hostUUID]
	if !ok {
		return proto.HostSnapshot{}, "", false
	}
	return e.toProto(), e.source, true
}

func cloneFloatPtr(p *float64) *float64 {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

func sanitizePercentPtr(p *float64) *float64 {
	if p == nil {
		return nil
	}
	v := *p
	if math.IsNaN(v) || math.IsInf(v, 0) || v < 0 || v > 100 {
		return nil
	}
	return &v
}

func sanitizeRatePtr(p *float64) *float64 {
	if p == nil {
		return nil
	}
	v := *p
	if math.IsNaN(v) || math.IsInf(v, 0) || v < 0 {
		return nil
	}
	return &v
}

func sanitizeTemperaturePtr(p *float64) *float64 {
	if p == nil {
		return nil
	}
	v := *p
	if math.IsNaN(v) || math.IsInf(v, 0) || v < -100 || v > 250 {
		return nil
	}
	return &v
}

func isForbiddenSnapshotNameRune(r rune) bool {
	if unicode.IsControl(r) {
		return true
	}
	if r == 0x2028 || r == 0x2029 || (r >= 0x202A && r <= 0x202E) || (r >= 0x2066 && r <= 0x2069) || r == 0xFEFF {
		return true
	}
	return false
}

func sanitizeSnapshotName(raw string) string {
	var b strings.Builder
	count := 0
	for _, r := range raw {
		if isForbiddenSnapshotNameRune(r) {
			continue
		}
		b.WriteRune(r)
		count++
		if count >= 128 {
			break
		}
	}
	return strings.TrimSpace(b.String())
}

func normalizeSnapshotStatus(status string) string {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case proto.SnapshotStatusConnected:
		return proto.SnapshotStatusConnected
	case proto.SnapshotStatusConnecting:
		return proto.SnapshotStatusConnecting
	case proto.SnapshotStatusError:
		return proto.SnapshotStatusError
	case proto.SnapshotStatusDisconnected:
		return proto.SnapshotStatusDisconnected
	default:
		return proto.SnapshotStatusDisconnected
	}
}

// ============================================================================
// Watch Token Generation, Hashing & Verification
// ============================================================================

func generateWatchToken() (rawToken string, tokenHash string, err error) {
	var buf [24]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", "", err
	}
	rawToken = watchTokenPrefix + hex.EncodeToString(buf[:])
	return rawToken, hashWatchToken(rawToken), nil
}

func hashWatchToken(rawToken string) string {
	sum := sha256.Sum256([]byte(rawToken))
	return hex.EncodeToString(sum[:])
}

func isWatchTokenFormat(tok string) bool {
	if !strings.HasPrefix(tok, watchTokenPrefix) {
		return false
	}
	hexPart := tok[len(watchTokenPrefix):]
	if len(hexPart) != watchTokenHexLen {
		return false
	}
	for i := 0; i < len(hexPart); i++ {
		c := hexPart[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

func extractBearerToken(r *http.Request) string {
	authHdr := strings.TrimSpace(r.Header.Get("Authorization"))
	if len(authHdr) > 7 && strings.EqualFold(authHdr[:7], "Bearer ") {
		return strings.TrimSpace(authHdr[7:])
	}
	return strings.TrimSpace(r.URL.Query().Get("token"))
}

// authenticateSnapshotViewer accepts EITHER a standard Bearer <JWT> OR a read-only Bearer smw_<48hex> Watch token.
func (s *Server) authenticateSnapshotViewer(r *http.Request) (*UserModel, error) {
	tokenStr := extractBearerToken(r)
	if tokenStr == "" {
		return nil, errors.New("missing authorization token")
	}

	if strings.HasPrefix(tokenStr, watchTokenPrefix) {
		if !isWatchTokenFormat(tokenStr) {
			return nil, errors.New("invalid watch token format")
		}
		h := hashWatchToken(strings.ToLower(watchTokenPrefix) + strings.ToLower(tokenStr[len(watchTokenPrefix):]))
		var wt WatchTokenModel
		if err := s.db.Where("token_hash = ? AND revoked = ?", h, false).First(&wt).Error; err != nil {
			// Also check exact case hash in case hex had uppercase letters
			hExact := hashWatchToken(tokenStr)
			if hExact == h || s.db.Where("token_hash = ? AND revoked = ?", hExact, false).First(&wt).Error != nil {
				return nil, errors.New("invalid or revoked watch token")
			}
		}
		var user UserModel
		if err := s.db.First(&user, "id = ?", wt.UserID).Error; err != nil {
			return nil, errors.New("account no longer exists")
		}
		if user.Disabled {
			return nil, errors.New("account is disabled")
		}
		return &user, nil
	}

	return s.authenticateRequest(r)
}

// ============================================================================
// HTTP Handlers: Snapshots Report, Watch Token, and WatchCatalog GET
// ============================================================================

func (s *Server) handleReportSnapshots(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req proto.SnapshotReportRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	if len(req.Hosts) > 256 {
		writeError(w, http.StatusBadRequest, "too many hosts in single report (max 256)")
		return
	}

	now := time.Now().UTC()
	type validatedHost struct {
		raw  proto.ScalarHostSnapshot
		uuid string
	}
	validated := make([]validatedHost, 0, len(req.Hosts))
	for i := range req.Hosts {
		parsed, err := uuid.Parse(strings.TrimSpace(req.Hosts[i].HostID))
		if err != nil {
			writeError(w, http.StatusBadRequest, "each hostID must be a valid UUID")
			return
		}
		validated = append(validated, validatedHost{
			raw:  req.Hosts[i],
			uuid: parsed.String(),
		})
	}

	for _, item := range validated {
		snap := s.snapshots.UpsertReportedHost(user.ID, req.SourceNodeID, item.raw, item.uuid, now)
		if s.alerts != nil {
			s.alerts.IngestSnapshot(user.ID, snap, now)
		}
	}

	nextInterval := s.snapshots.RecommendedIntervalSeconds(user.ID, now)
	writeJSON(w, http.StatusOK, proto.SnapshotReportResponse{
		OK:                  true,
		NextIntervalSeconds: nextInterval,
	})
}

func (s *Server) handleCreateWatchToken(w http.ResponseWriter, r *http.Request, user *UserModel) {
	if r.Body != nil {
		_ = r.Body.Close()
	}
	rawToken, tokenHash, err := generateWatchToken()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to generate watch token")
		return
	}

	now := time.Now().UTC()
	rec := WatchTokenModel{
		ID:        uuid.NewString(),
		UserID:    user.ID,
		TokenHash: tokenHash,
		Revoked:   false,
		CreatedAt: now,
	}

	err = s.db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Model(&WatchTokenModel{}).Where("user_id = ? AND revoked = ?", user.ID, false).Update("revoked", true).Error; err != nil {
			return err
		}
		return tx.Create(&rec).Error
	})
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to persist watch token")
		return
	}

	writeJSON(w, http.StatusOK, proto.WatchTokenResponse{
		Token:     rawToken,
		CreatedAt: now,
	})
}

func (s *Server) handleDeleteWatchToken(w http.ResponseWriter, r *http.Request, user *UserModel) {
	if r.Body != nil {
		_ = r.Body.Close()
	}
	if err := s.db.Model(&WatchTokenModel{}).Where("user_id = ? AND revoked = ?", user.ID, false).Update("revoked", true).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to revoke watch token")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) handleGetSnapshots(w http.ResponseWriter, r *http.Request) {
	user, err := s.authenticateSnapshotViewer(r)
	if err != nil {
		writeError(w, http.StatusUnauthorized, err.Error())
		return
	}

	now := time.Now().UTC()
	s.snapshots.RecordViewerPoll(user.ID, now)
	s.signal.NotifyUserMetricsRate(user.ID, fastSyncIntervalSeconds)

	excludeNodeID := strings.TrimSpace(r.URL.Query().Get("excludeNodeId"))
	if excludeNodeID == "" {
		excludeNodeID = strings.TrimSpace(r.Header.Get("X-SSHMon-Node-ID"))
	}

	merged := s.snapshots.listUserHosts(user.ID)
	if excludeNodeID != "" {
		excludedHostUUID := NodeHostUUID(excludeNodeID)
		if existing, ok := merged[excludedHostUUID]; ok && existing.source == "netd" {
			delete(merged, excludedHostUUID)
		}
	}
	authorizedNodes := s.buildAuthorizedNodesForUser(user.ID, excludeNodeID, false)

	for i := range authorizedNodes {
		n := &authorizedNodes[i]
		hid := NodeHostUUID(n.ID)
		cleanNodeName := sanitizeSnapshotName(n.Name)
		if cleanNodeName == "" {
			cleanNodeName = "Mesh Node"
		}

		if existing, ok := merged[hid]; ok {
			if existing.source == "netd" && !n.AllowHostMetrics {
				delete(merged, hid)
				continue
			}
			snap := existing.snap
			if existing.source == "netd" && !n.Online {
				snap.Status = proto.SnapshotStatusDisconnected
			}
			if snap.Name == "" {
				snap.Name = cleanNodeName
			}
			merged[hid] = hostSnapshotWithMeta{snap: snap, source: existing.source}
			continue
		}

		if !n.AllowHostMetrics {
			continue
		}

		if n.IsSharedWithMe {
			s.snapshots.RecordViewerPoll(n.OwnerUserID, now)
			s.signal.NotifyNodeMetricsRate(n.ID, fastSyncIntervalSeconds)
		}

		if n.OwnerUserID != "" {
			if ownerSnap, src, ok := s.snapshots.getHostWithSource(n.OwnerUserID, hid); ok {
				if src == "netd" && !n.Online {
					ownerSnap.Status = proto.SnapshotStatusDisconnected
				}
				if ownerSnap.Name == "" {
					ownerSnap.Name = cleanNodeName
				}
				merged[hid] = hostSnapshotWithMeta{snap: ownerSnap, source: src}
				continue
			}
		}

		status := proto.SnapshotStatusDisconnected
		if n.Online {
			status = proto.SnapshotStatusConnected
		}
		merged[hid] = hostSnapshotWithMeta{
			snap: proto.HostSnapshot{
				SchemaVersion: 1,
				HostID:        hid,
				Name:          cleanNodeName,
				Status:        status,
				CPUHistory:    []proto.SnapshotPoint{},
				MemoryHistory: []proto.SnapshotPoint{},
			},
			source: "netd",
		}
	}

	hosts := make([]proto.HostSnapshot, 0, len(merged))
	for _, item := range merged {
		snap := item.snap
		if snap.SchemaVersion == 0 {
			snap.SchemaVersion = 1
		}
		if snap.Name == "" {
			snap.Name = "Host"
		}
		if snap.CPUHistory == nil {
			snap.CPUHistory = []proto.SnapshotPoint{}
		}
		if snap.MemoryHistory == nil {
			snap.MemoryHistory = []proto.SnapshotPoint{}
		}
		hosts = append(hosts, snap)
	}

	sort.Slice(hosts, func(i, j int) bool {
		ni := strings.ToLower(hosts[i].Name)
		nj := strings.ToLower(hosts[j].Name)
		if ni != nj {
			return ni < nj
		}
		return hosts[i].HostID < hosts[j].HostID
	})

	if len(hosts) > maxCatalogHosts {
		hosts = hosts[:maxCatalogHosts]
	}

	catalog := proto.WatchCatalog{
		SchemaVersion: 1,
		GeneratedAt:   now.UnixMilli(),
		Hosts:         hosts,
	}
	writeJSON(w, http.StatusOK, catalog)
}
