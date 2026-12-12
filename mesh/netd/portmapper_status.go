package netd

import (
	"context"
	"fmt"
	"time"
)

func (pm *PortMapper) SetEnabled(enabled bool) {
	pm.mu.Lock()
	previous := pm.statusStringLocked()
	wasEnabled := pm.enabled
	pm.enabled = enabled
	var prev *PortMapping
	if !enabled && pm.mapping != nil {
		prev = pm.mapping
		pm.mapping = nil
		pm.lastErr = ""
	}
	changed := previous != pm.statusStringLocked()
	pm.mu.Unlock()
	pm.notifyStatusChange(changed)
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
	pm.mu.Lock()
	previous := pm.statusStringLocked()
	prev := pm.mapping
	pm.mapping = nil
	changed := previous != pm.statusStringLocked()
	pm.mu.Unlock()
	pm.notifyStatusChange(changed)
	if prev != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
		pm.deleteMapping(ctx, prev)
		cancel()
	}
}

func (pm *PortMapper) storeMapping(m *PortMapping, errStr string) {
	pm.mu.Lock()
	previous := pm.statusStringLocked()
	pm.mapping = m
	pm.lastErr = errStr
	changed := previous != pm.statusStringLocked()
	pm.mu.Unlock()
	pm.notifyStatusChange(changed)
}

func (pm *PortMapper) notifyStatusChange(changed bool) {
	if changed && pm.statusChanged != nil {
		pm.statusChanged()
	}
}
