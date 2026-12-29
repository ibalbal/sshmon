package netd

import (
	"context"
	"fmt"
	"log"
	"net/netip"
	"time"
)

// PortMapDeleteResult records the observable outcome of a single bounded
// router port-mapping deletion or ownership-verification cleanup attempt.
type PortMapDeleteResult struct {
	Attempted    bool
	Succeeded    bool
	Uncertain    bool // true when create/delete did not confirm router state or budget expired
	Protocol     string
	ExternalAddr netip.AddrPort
	InternalPort uint16
	Err          string
	At           time.Time
}

// PortMapCleanupSummary accumulates cleanup outcomes across rounds so a later clean
// round never masks an earlier round's failure or uncertain router state.
type PortMapCleanupSummary struct {
	Attempted      bool
	AllSucceeded   bool
	FailedCount    int
	UncertainCount int
	Results        []PortMapDeleteResult
	LastFailure    *PortMapDeleteResult
}

// PortMapProtocolRejection preserves per-protocol rejection diagnostics (such as
// UPnP 725 OnlyPermanentLeasesSupported or zero-lease responses) independently from
// the final active mapping or fallback outcome.
type PortMapProtocolRejection struct {
	Protocol          string
	Target            string
	PermanentLeaseErr bool
	Err               string
	At                time.Time
}

// PortMapperStatus is a consistent snapshot of PortMapper state and diagnostics.
type PortMapperStatus struct {
	Enabled             bool
	Closed              bool
	State               string
	Mapping             *PortMapping
	LastError           string
	LastDelete          PortMapDeleteResult
	LastCleanup         PortMapCleanupSummary
	LastProbeRejections []PortMapProtocolRejection
}

func (pm *PortMapper) SetEnabled(enabled bool) {
	if !enabled {
		pm.disable()
		return
	}
	pm.enable()
}

func (pm *PortMapper) disable() {
	var (
		active    *probeControl
		needDrain bool
	)
	pm.mu.Lock()
	if !pm.closed {
		if pm.enabled {
			pm.enabled = false
			pm.epoch++
			pm.lastErr = ""
			if pm.mapping != nil {
				pm.pendingTeardown = append(pm.pendingTeardown, cleanupCandidate{
					mapping:         *pm.mapping,
					confirmedCreate: true,
					unconverged:     pm.mappingUncertain,
				})
				pm.mapping = nil
				pm.mappingUncertain = false
			}
			active = pm.activeProbe
			needDrain = true
		} else if len(pm.pendingTeardown) > 0 || pm.activeProbe != nil {
			active = pm.activeProbe
			needDrain = true
		}
	}
	pm.mu.Unlock()

	if active != nil {
		active.seal()
	}
	if !needDrain {
		pm.notifyStatusIfChanged()
		return
	}

	pm.ownerSem <- struct{}{}
	pm.drainPendingTeardownOwned(nil)
	<-pm.ownerSem
	pm.notifyStatusIfChanged()
}

func (pm *PortMapper) enable() {
	pm.mu.RLock()
	closed := pm.closed
	hook := pm.beforeAcquireOwnerFn
	pm.mu.RUnlock()
	if closed {
		return
	}
	if hook != nil {
		hook("enable")
	}

	// Serialize re-enable behind any in-flight prior-epoch probe or teardown.
	pm.ownerSem <- struct{}{}
	pm.drainPendingTeardownOwned(nil)
	pm.mu.Lock()
	if !pm.closed && !pm.enabled {
		pm.enabled = true
		pm.epoch++
	}
	pm.mu.Unlock()
	<-pm.ownerSem
	pm.notifyStatusIfChanged()
}

func (pm *PortMapper) IsEnabled() bool {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return pm.enabled && !pm.closed
}

func (pm *PortMapper) CurrentMapping() (PortMapping, bool) {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	if pm.closed || !pm.enabled || pm.mapping == nil {
		return PortMapping{}, false
	}
	return *pm.mapping, true
}

func (pm *PortMapper) StatusString() string {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return pm.statusStringLocked()
}

func (pm *PortMapper) LastError() string {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return pm.lastErr
}

func (pm *PortMapper) LastDeleteResult() PortMapDeleteResult {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return pm.lastDelete
}

func (pm *PortMapper) LastCleanupSummary() PortMapCleanupSummary {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	return cloneCleanupSummary(pm.lastCleanup)
}

func (pm *PortMapper) LastProbeRejections() []PortMapProtocolRejection {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	if len(pm.lastProbeRejections) == 0 {
		return nil
	}
	return append([]PortMapProtocolRejection(nil), pm.lastProbeRejections...)
}

func (pm *PortMapper) Status() PortMapperStatus {
	pm.mu.RLock()
	defer pm.mu.RUnlock()
	st := PortMapperStatus{
		Enabled:     pm.enabled && !pm.closed,
		Closed:      pm.closed,
		State:       pm.statusStringLocked(),
		LastError:   pm.lastErr,
		LastDelete:  pm.lastDelete,
		LastCleanup: cloneCleanupSummary(pm.lastCleanup),
	}
	if len(pm.lastProbeRejections) > 0 {
		st.LastProbeRejections = append([]PortMapProtocolRejection(nil), pm.lastProbeRejections...)
	}
	if !pm.closed && pm.enabled && pm.mapping != nil {
		cp := *pm.mapping
		st.Mapping = &cp
	}
	return st
}

func cloneCleanupSummary(src PortMapCleanupSummary) PortMapCleanupSummary {
	out := src
	if len(src.Results) > 0 {
		out.Results = append([]PortMapDeleteResult(nil), src.Results...)
	}
	if src.LastFailure != nil {
		cp := *src.LastFailure
		out.LastFailure = &cp
	}
	return out
}

func (pm *PortMapper) statusStringLocked() string {
	if pm.closed || !pm.enabled {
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

// Close atomically seals the PortMapper against new probes, renewals, or re-enabling,
// stops discovery/pre-send connects, gives any already-sent create request a bounded
// convergence wait, and drains all existing and late-created mappings under ONE shared budget.
func (pm *PortMapper) Close() {
	var (
		active        *probeControl
		shortenCancel context.CancelFunc
		shortenWait   time.Duration
	)
	budget := pm.effectiveCleanupBudget()

	pm.mu.Lock()
	if !pm.closed {
		pm.closed = true
		close(pm.closedCh)
	}
	pm.enabled = false
	pm.epoch++
	pm.lastErr = ""
	if pm.mapping != nil {
		pm.pendingTeardown = append(pm.pendingTeardown, cleanupCandidate{
			mapping:         *pm.mapping,
			confirmedCreate: true,
			unconverged:     pm.mappingUncertain,
		})
		pm.mapping = nil
		pm.mappingUncertain = false
	}
	// If a cleanup round is ALREADY running, share ONE single overall Close() budget
	// across the in-flight round and Close()'s follow-up teardown.
	if pm.closeBudgetDeadline.IsZero() && !pm.activeCleanupDeadline.IsZero() {
		dl := time.Now().Add(budget)
		if pm.activeCleanupDeadline.Before(dl) {
			dl = pm.activeCleanupDeadline
		} else if pm.activeCleanupCancel != nil {
			shortenCancel = pm.activeCleanupCancel
			shortenWait = time.Until(dl)
		}
		pm.closeBudgetDeadline = dl
	}
	active = pm.activeProbe
	pm.mu.Unlock()

	if shortenCancel != nil {
		if shortenWait <= 0 {
			shortenCancel()
		} else {
			time.AfterFunc(shortenWait, shortenCancel)
		}
	}
	if active != nil {
		active.seal()
	}

	pm.ownerSem <- struct{}{}
	pm.drainPendingTeardownOwned(nil)
	if pm.httpClient != nil {
		pm.httpClient.CloseIdleConnections()
	}
	<-pm.ownerSem

	pm.notifyStatusIfChanged()
}

// notifyStatusIfChanged fires statusChanged strictly after releasing both mu and ownerSem,
// preventing re-entrant deadlocks if the observer synchronously calls Close/SetEnabled/ProbeAndMap.
func (pm *PortMapper) notifyStatusIfChanged() {
	pm.mu.Lock()
	current := pm.statusStringLocked()
	if current == pm.lastPublishedStatus {
		pm.mu.Unlock()
		return
	}
	pm.lastPublishedStatus = current
	cb := pm.statusChanged
	pm.mu.Unlock()
	if cb != nil {
		cb()
	}
}

func (pm *PortMapper) drainPendingTeardownOwned(keepSlot *PortMapping) {
	pm.mu.Lock()
	pending := pm.pendingTeardown
	pm.pendingTeardown = nil
	pm.mu.Unlock()
	if len(pending) > 0 {
		pm.runCleanupRoundOwned(pending, keepSlot)
	}
}

func (pm *PortMapper) runCleanupRoundOwned(candidates []cleanupCandidate, keepSlot *PortMapping) {
	var deduped []cleanupCandidate
	for _, cand := range candidates {
		if keepSlot != nil && sameDeleteSlot(&cand.mapping, keepSlot) {
			continue
		}
		merged := false
		for i := range deduped {
			if sameDeleteSlot(&deduped[i].mapping, &cand.mapping) {
				// Keep newest candidate's reachable dial/network metadata while preserving
				// confirmedCreate and unconverged uncertainty across both entries.
				confirmed := deduped[i].confirmedCreate || cand.confirmedCreate
				unconv := deduped[i].unconverged || cand.unconverged
				deduped[i] = cand
				deduped[i].confirmedCreate = confirmed
				deduped[i].unconverged = unconv
				merged = true
				break
			}
		}
		if !merged {
			deduped = append(deduped, cand)
		}
	}
	if len(deduped) == 0 {
		return
	}

	budget := pm.effectiveCleanupBudget()
	pm.mu.Lock()
	var deadline time.Time
	if !pm.closeBudgetDeadline.IsZero() {
		deadline = pm.closeBudgetDeadline
	} else {
		deadline = time.Now().Add(budget)
		if pm.closed {
			pm.closeBudgetDeadline = deadline
		}
	}
	roundCtx, cancelRound := context.WithDeadline(context.Background(), deadline)
	pm.activeCleanupDeadline = deadline
	pm.activeCleanupCancel = cancelRound
	pm.mu.Unlock()

	defer func() {
		cancelRound()
		pm.mu.Lock()
		pm.activeCleanupDeadline = time.Time{}
		pm.activeCleanupCancel = nil
		pm.mu.Unlock()
	}()

	roundResults := make([]PortMapDeleteResult, 0, len(deduped))
	for i := range deduped {
		var res PortMapDeleteResult
		if roundCtx.Err() != nil {
			res = PortMapDeleteResult{
				Attempted:    false,
				Succeeded:    false,
				Uncertain:    true,
				Protocol:     deduped[i].mapping.Protocol,
				ExternalAddr: deduped[i].mapping.ExternalAddr,
				InternalPort: deduped[i].mapping.InternalPort,
				Err:          "cleanup budget exhausted before teardown",
				At:           time.Now(),
			}
		} else {
			res = pm.deleteSingleCandidate(roundCtx, &deduped[i])
		}
		roundResults = append(roundResults, res)
	}

	// Accumulate into pm.lastCleanup so a later clean round never masks an earlier failure.
	pm.mu.Lock()
	if !pm.lastCleanup.Attempted {
		pm.lastCleanup.Attempted = true
		pm.lastCleanup.AllSucceeded = true
	}
	for _, res := range roundResults {
		pm.lastCleanup.Results = append(pm.lastCleanup.Results, res)
		if res.Uncertain {
			pm.lastCleanup.UncertainCount++
		}
		if !res.Succeeded {
			pm.lastCleanup.AllSucceeded = false
			pm.lastCleanup.FailedCount++
			cp := res
			pm.lastCleanup.LastFailure = &cp
		}
	}
	if len(pm.lastCleanup.Results) > maxStoredCleanupResults {
		pm.lastCleanup.Results = append([]PortMapDeleteResult(nil), pm.lastCleanup.Results[len(pm.lastCleanup.Results)-maxStoredCleanupResults:]...)
	}
	if pm.lastCleanup.LastFailure != nil {
		pm.lastDelete = *pm.lastCleanup.LastFailure
	} else if len(roundResults) > 0 {
		pm.lastDelete = roundResults[len(roundResults)-1]
	}
	pm.mu.Unlock()
}

func (pm *PortMapper) deleteSingleCandidate(roundCtx context.Context, cand *cleanupCandidate) PortMapDeleteResult {
	m := &cand.mapping
	ctx, cancel := context.WithTimeout(roundCtx, defaultPortMapDeleteTimeout)
	defer cancel()

	var (
		err       error
		uncertain bool
	)
	switch m.Protocol {
	case "upnp":
		err, uncertain = pm.upnpCleanupCandidate(ctx, cand)
	case "natpmp":
		err = pm.deleteNATPMP(ctx, m)
		uncertain = cand.unconverged || err != nil
	case "pcp":
		err = pm.deletePCP(ctx, m)
		uncertain = cand.unconverged || err != nil
	default:
		err = fmt.Errorf("unsupported port mapping protocol %q", m.Protocol)
		uncertain = true
	}

	res := PortMapDeleteResult{
		Attempted:    true,
		Succeeded:    err == nil && !uncertain,
		Uncertain:    uncertain,
		Protocol:     m.Protocol,
		ExternalAddr: m.ExternalAddr,
		InternalPort: m.InternalPort,
		At:           time.Now(),
	}
	if err != nil {
		res.Err = err.Error()
		if cand.unconverged {
			res.Err = "in-flight create did not converge before teardown; delete also failed: " + res.Err
		}
	} else if uncertain {
		res.Err = "in-flight create did not converge before teardown; router state uncertain"
	}
	if !res.Succeeded {
		extStr := "unknown"
		if m.ExternalAddr.IsValid() {
			extStr = m.ExternalAddr.String()
		}
		log.Printf("[netd] portmapper: cleanup %s mapping (internal=%d external=%s uncertain=%t): %s",
			m.Protocol, m.InternalPort, extStr, res.Uncertain, res.Err)
	}
	return res
}
