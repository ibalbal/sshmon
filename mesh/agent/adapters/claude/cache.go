package claude

import (
	"container/list"
	"sync"
	"time"
)

const (
	defaultMaxCacheEntries = 512
	defaultCacheTTL        = 15 * time.Minute
	defaultMaxInputBytes   = 256 * 1024
)

// replyKey scopes cached Claude-only approval context strictly to both the
// session and approval identifiers so distinct sessions reusing a raw
// tool_use_id can never read or overwrite each other's pending state.
type replyKey struct {
	sessionID  string
	approvalID string
}

// replyContext stores Claude-Code-only state between TranslateInbound and
// TranslateDecision so zero vendor fields ever leak into proto.AgentEvent
// or proto.ApprovalEnvelope (Master Plan N7).
type replyContext struct {
	sessionID       string
	hookEventName   string
	toolName        string
	updatedInput    []byte
	hasUpdatedInput bool
}

func (c replyContext) clone() replyContext {
	cp := c
	if len(c.updatedInput) > 0 {
		cp.updatedInput = append([]byte(nil), c.updatedInput...)
	}
	return cp
}

type cacheItem struct {
	key       replyKey
	value     replyContext
	expiresAt time.Time
}

// replyCache is a bounded, thread-safe LRU cache with TTL eviction keyed by
// (sessionID, approvalID). Active unexpired entries cannot be overwritten, and
// matching entries are consumed once on takeIfMatch() so memory is reclaimed
// immediately after each approval decision.
type replyCache struct {
	mu         sync.Mutex
	maxEntries int
	ttl        time.Duration
	now        func() time.Time
	entries    map[replyKey]*list.Element
	order      *list.List // front = most recently inserted
}

func newReplyCache(maxEntries int, ttl time.Duration, now func() time.Time) *replyCache {
	if maxEntries <= 0 {
		maxEntries = defaultMaxCacheEntries
	}
	if ttl <= 0 {
		ttl = defaultCacheTTL
	}
	if now == nil {
		now = time.Now
	}
	return &replyCache{
		maxEntries: maxEntries,
		ttl:        ttl,
		now:        now,
		entries:    make(map[replyKey]*list.Element, min(maxEntries, 64)),
		order:      list.New(),
	}
}

// putIfAbsent stores val under key only if no unexpired entry already exists
// for key. Returns false without modifying the cache on active collision.
func (c *replyCache) putIfAbsent(key replyKey, val replyContext) bool {
	if key.sessionID == "" || key.approvalID == "" {
		return false
	}
	stored := val.clone()
	stored.sessionID = key.sessionID

	c.mu.Lock()
	defer c.mu.Unlock()

	now := c.now()
	c.evictExpiredLocked(now)

	if el, ok := c.entries[key]; ok {
		item := el.Value.(*cacheItem)
		if now.Before(item.expiresAt) {
			return false
		}
		c.removeElementLocked(el)
	}

	for len(c.entries) >= c.maxEntries {
		oldest := c.order.Back()
		if oldest == nil {
			break
		}
		c.removeElementLocked(oldest)
	}

	item := &cacheItem{
		key:       key,
		value:     stored,
		expiresAt: now.Add(c.ttl),
	}
	el := c.order.PushFront(item)
	c.entries[key] = el
	return true
}

// peek returns a defensive copy of an active unexpired entry without consuming it.
func (c *replyCache) peek(key replyKey) (replyContext, bool) {
	if key.sessionID == "" || key.approvalID == "" {
		return replyContext{}, false
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	now := c.now()
	c.evictExpiredLocked(now)

	el, ok := c.entries[key]
	if !ok {
		return replyContext{}, false
	}
	item := el.Value.(*cacheItem)
	if !now.Before(item.expiresAt) {
		c.removeElementLocked(el)
		return replyContext{}, false
	}
	return item.value.clone(), true
}

// takeIfMatch consumes and returns the entry for key if it exists, is unexpired,
// and match(entry) returns true. On match failure the entry is left intact and
// (entryCopy, true, true) is returned so callers can emit hook-accurate fail-closed
// responses without letting mismatched calls wipe legitimate pending state.
func (c *replyCache) takeIfMatch(key replyKey, match func(replyContext) bool) (ctx replyContext, found bool, mismatch bool) {
	if key.sessionID == "" || key.approvalID == "" {
		return replyContext{}, false, false
	}

	c.mu.Lock()
	defer c.mu.Unlock()

	now := c.now()
	c.evictExpiredLocked(now)

	el, ok := c.entries[key]
	if !ok {
		return replyContext{}, false, false
	}
	item := el.Value.(*cacheItem)
	if !now.Before(item.expiresAt) {
		c.removeElementLocked(el)
		return replyContext{}, false, false
	}
	out := item.value.clone()
	if match != nil && !match(out) {
		return out, true, true
	}
	c.removeElementLocked(el)
	return out, true, false
}

func (c *replyCache) len() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.now()
	c.evictExpiredLocked(now)
	return len(c.entries)
}

func (c *replyCache) evictExpiredLocked(now time.Time) {
	for el := c.order.Back(); el != nil; {
		prev := el.Prev()
		item := el.Value.(*cacheItem)
		if !now.Before(item.expiresAt) {
			c.removeElementLocked(el)
			el = prev
			continue
		}
		// Timestamps are captured under c.mu, so monotonic clocks maintain
		// non-decreasing expiry order from back (oldest) to front (newest).
		break
	}
}

func (c *replyCache) removeElementLocked(el *list.Element) {
	item := el.Value.(*cacheItem)
	delete(c.entries, item.key)
	c.order.Remove(el)
	item.value.updatedInput = nil
}
