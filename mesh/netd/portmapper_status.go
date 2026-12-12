package netd

import (
	"context"
	"fmt"
	"time"
)

func (pm *PortMapper) SetEnabled(enabled bool) {
	var wasEnabled bool
	var prev *PortMapping
	pm.updateStatus(func() {
		wasEnabled = pm.enabled
		pm.enabled = enabled
		if !enabled && pm.mapping != nil {
			prev = pm.mapping
			pm.mapping = nil
			pm.lastErr = ""
		}
	})
	if wasEnabled && !enabled && prev != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		pm.deleteMapping(ctx, prev)
		cancel()
	}
}

func (pm *PortMapper) IsEnabled() bool {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return pm.enabled
}

func (pm *PortMapper) CurrentMapping() (PortMapping, bool) {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	if pm.mapping == nil {
		return PortMapping{}, false
	}
	return *pm.mapping, true
}

func (pm *PortMapper) StatusString() string {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return pm.statusStringLocked()
}

func (pm *PortMapper) statusStringLocked() string {
	if !pm.enabled {
		return "disabled"
	}
	if pm.mapping != nil {
		if pm.mapping.IsGlobalIP {
			return fmt.Sprintf("%s: %s", pm.mapping.Protocol, pm.mapping.ExternalAddr.String())
		}
		return fmt.Sprintf("%s: %s (double-nat)", pm.mapping.Protocol, pm.mapping.ExternalAddr.String())
	}
	if pm.lastErr != "" {
		return "unavailable"
	}
	return "probing"
}

func (pm *PortMapper) Close() {
	var prev *PortMapping
	pm.updateStatus(func() {
		prev = pm.mapping
		pm.mapping = nil
	})
	if prev != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		pm.deleteMapping(ctx, prev)
		cancel()
	}
}

func (pm *PortMapper) storeMapping(m *PortMapping, errStr string) {
	pm.updateStatus(func() {
		pm.mapping = m
		pm.lastErr = errStr
	})
}

func (pm *PortMapper) updateStatus(update func()) {
	pm.mu.Lock()
	previous := pm.statusStringLocked()
	update()
	changed := previous != pm.statusStringLocked()
	pm.mu.Unlock()
	if changed && pm.statusChanged != nil {
		pm.statusChanged()
	}
}
