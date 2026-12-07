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

// replyContext stores Claude-Code-only state between TranslateInbound and
// TranslateDecision so zero vendor fields ever leak into proto.AgentEvent
// or proto.ApprovalEnvelope (Master Plan N7).
type replyContext struct {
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
	key       string
	value     replyContext
	expiresAt time.Time
}

// replyCache is a bounded, thread-safe LRU cache with TTL eviction keyed by
// canonical ApprovalID. Entries are consumed once on take() so memory is
// reclaimed immediately after each approval decision.
type replyCache struct {
	mu         sync.Mutex
	maxEntries int
	ttl        time.Duration
	now        func() time.Time
	entries    map[string]*list.Element
	order      *list.List // front = most recently inserted/updated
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
		entries:    make(map[string]*list.Element, min(maxEntries, 64)),
		order:      list.New(),
	}
}

func (c *replyCache) put(key string, val replyContext) {
	if key == "" {
		return
	}
	now := c.now()
	exp := now.Add(c.ttl)
	stored := val.clone()

	c.mu.Lock()
	defer c.mu.Unlock()

	c.evictExpiredLocked(now)

	if el, ok := c.entries[key]; ok {
		item := el.Value.(*cacheItem)
		item.value = stored
		item.expiresAt = exp
		c.order.MoveToFront(el)
		return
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
		expiresAt: exp,
	}
	el := c.order.PushFront(item)
	c.entries[key] = el
}

func (c *replyCache) take(key string) (replyContext, bool) {
	if key == "" {
		return replyContext{}, false
	}
	now := c.now()

	c.mu.Lock()
	defer c.mu.Unlock()

	c.evictExpiredLocked(now)

	el, ok := c.entries[key]
	if !ok {
		return replyContext{}, false
	}
	item := el.Value.(*cacheItem)
	expired := !now.Before(item.expiresAt)
	var out replyContext
	if !expired {
		out = item.value.clone()
	}
	c.removeElementLocked(el)
	if expired {
		return replyContext{}, false
	}
	return out, true
}

func (c *replyCache) len() int {
	now := c.now()
	c.mu.Lock()
	defer c.mu.Unlock()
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
		// Items are moved to the front whenever inserted or updated, so if
		// the clock is monotonic the back is always the earliest expiry.
		break
	}
}

func (c *replyCache) removeElementLocked(el *list.Element) {
	item := el.Value.(*cacheItem)
	delete(c.entries, item.key)
	c.order.Remove(el)
	item.value.updatedInput = nil
}
