package netd

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"sync"
	"time"
)

const (
	defaultPortMapLeaseSeconds      = 1800 // 30 minutes (finite lease; permanent lease=0 is forbidden)
	portMapRenewInterval            = 14 * time.Minute
	defaultPortMapProbeTimeout      = 1800 * time.Millisecond
	defaultCreateConvergenceTimeout = 600 * time.Millisecond
	defaultPortMapDeleteTimeout     = 1200 * time.Millisecond
	defaultPortMapCleanupBudget     = 2000 * time.Millisecond
	maxStoredCleanupResults         = 64
	natPMPPort                      = 5351
	ssdpMulticastAddr               = "239.255.255.250:1900"
)

var (
	ErrPortMapperClosed       = errors.New("port mapper closed")
	ErrPortMappingDisabled    = errors.New("port mapping disabled")
	ErrPermanentLeaseRejected = errors.New("router requires permanent port mapping lease (finite lease rejected)")
)

type mapAttemptOutcome int

const (
	mapOutcomeRejected mapAttemptOutcome = iota
	mapOutcomeConfirmed
	mapOutcomeUncertain
)

type cleanupCandidate struct {
	mapping         PortMapping
	confirmedCreate bool // true ONLY when create returned confirmed success
	unconverged     bool // true when an earlier or current in-flight attempt did not settle cleanly
}

// PortMapping describes an active finite-lease router port forwarding mapping
// created via PCP, NAT-PMP, or UPnP IGD.
type PortMapping struct {
	Protocol     string         // "pcp", "natpmp", "upnp"
	ExternalAddr netip.AddrPort // Public/WAN IP:Port reported by router
	InternalPort uint16
	LeaseSeconds uint32
	ObtainedAt   time.Time
	IsGlobalIP   bool // true if ExternalAddr.Addr() is a globally routable IP (not RFC1918 / CGNAT)

	// Protocol-specific teardown and origin-binding metadata
	gatewayIP     netip.Addr
	pcpNonce      [12]byte
	upnpControl   string
	upnpDescURL   string
	upnpDeviceUDN string
	upnpService   string
	upnpSourceIP  netip.Addr
	localIP       netip.Addr
}

// PortMapper manages automatic client-side router UDP port forwarding via PCP, NAT-PMP, and UPnP IGD
// using pure Go standard library (zero external dependencies).
//
// A single serialized owner (ownerSem) coordinates create, renew, network-change, disable/re-enable,
// and Close(). Lock ordering: never acquire ownerSem while holding mu, and never invoke statusChanged
// while holding mu or ownerSem.
type PortMapper struct {
	localPort  uint16
	httpClient *http.Client

	ownerSem chan struct{}

	mu                    sync.RWMutex
	enabled               bool
	closed                bool
	closedCh              chan struct{}
	epoch                 uint64
	activeProbe           *probeControl
	mapping               *PortMapping
	mappingUncertain      bool // true if an earlier unconverged attempt on pm.mapping's slot was never settled
	pendingTeardown       []cleanupCandidate
	closeBudgetDeadline   time.Time
	activeCleanupDeadline time.Time
	activeCleanupCancel   context.CancelFunc
	lastErr               string
	lastDelete            PortMapDeleteResult
	lastCleanup           PortMapCleanupSummary
	lastProbeRejections   []PortMapProtocolRejection
	lastPublishedStatus   string
	statusChanged         func()

	// Injectable transport / timing hooks for deterministic testing without production exemptions.
	gatewayOverride      netip.Addr
	gatewayPort          int // defaults to 5351
	localIPOverride      netip.Addr
	upnpDialFunc         func(ctx context.Context, network, addr string) (net.Conn, error)
	dialUDPFunc          func(localIP, gatewayIP netip.Addr, gatewayPort int) (net.Conn, error)
	ssdpScanFunc         func(ctx context.Context) ([]ssdpDiscovery, error)
	probeTimeout         time.Duration
	convergenceTimeout   time.Duration
	cleanupBudget        time.Duration
	beforeAcquireOwnerFn func(op string)
}

func NewPortMapper(localPort int, enabled bool) *PortMapper {
	pm := &PortMapper{
		localPort:          uint16(localPort),
		enabled:            enabled,
		gatewayPort:        natPMPPort,
		upnpDialFunc:       safeUPnPDialContext,
		httpClient:         newPortMapperHTTPClient(safeUPnPDialContext),
		ownerSem:           make(chan struct{}, 1),
		closedCh:           make(chan struct{}),
		probeTimeout:       defaultPortMapProbeTimeout,
		convergenceTimeout: defaultCreateConvergenceTimeout,
		cleanupBudget:      defaultPortMapCleanupBudget,
	}
	pm.lastPublishedStatus = pm.statusStringLocked()
	return pm
}

func (pm *PortMapper) acquireOwner(ctx context.Context) error {
	pm.mu.RLock()
	hook := pm.beforeAcquireOwnerFn
	pm.mu.RUnlock()
	if hook != nil {
		hook("probe")
	}
	select {
	case <-pm.closedCh:
		return ErrPortMapperClosed
	default:
	}
	select {
	case pm.ownerSem <- struct{}{}:
		return nil
	case <-pm.closedCh:
		return ErrPortMapperClosed
	case <-ctx.Done():
		return ctx.Err()
	}
}

// ProbeAndMap attempts PCP -> NAT-PMP -> UPnP IGD to establish or renew a finite-lease
// UDP port forwarding mapping for localPort on the LAN gateway router.
func (pm *PortMapper) ProbeAndMap(ctx context.Context) (PortMapping, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	pm.mu.RLock()
	closed := pm.closed
	enabled := pm.enabled
	entryEpoch := pm.epoch
	pm.mu.RUnlock()
	if closed {
		return PortMapping{}, ErrPortMapperClosed
	}
	if !enabled {
		return PortMapping{}, ErrPortMappingDisabled
	}
	if pm.localPort == 0 {
		return PortMapping{}, errors.New("local udp port is 0")
	}
	if err := ctx.Err(); err != nil {
		return PortMapping{}, err
	}
	if err := pm.acquireOwner(ctx); err != nil {
		return PortMapping{}, err
	}

	defer pm.notifyStatusIfChanged()
	result, err := pm.probeAndMapOwned(ctx, entryEpoch)
	<-pm.ownerSem
	return result, err
}

func (pm *PortMapper) probeAndMapOwned(ctx context.Context, entryEpoch uint64) (PortMapping, error) {
	pm.drainPendingTeardownOwned(nil)

	pm.mu.Lock()
	if pm.closed {
		pm.mu.Unlock()
		return PortMapping{}, ErrPortMapperClosed
	}
	if !pm.enabled || pm.epoch != entryEpoch {
		pm.mu.Unlock()
		return PortMapping{}, ErrPortMappingDisabled
	}
	if err := ctx.Err(); err != nil {
		pm.mu.Unlock()
		return PortMapping{}, err
	}
	var prevMapping *PortMapping
	if pm.mapping != nil {
		cp := *pm.mapping
		prevMapping = &cp
	}
	pTimeout := pm.probeTimeout
	if pTimeout <= 0 {
		pTimeout = defaultPortMapProbeTimeout
	}
	convWait := pm.convergenceTimeout
	if convWait <= 0 {
		convWait = defaultCreateConvergenceTimeout
	}
	pc := newProbeControl(ctx, pTimeout, convWait)
	pm.activeProbe = pc
	pm.mu.Unlock()

	defer func() {
		pm.mu.Lock()
		if pm.activeProbe == pc {
			pm.activeProbe = nil
		}
		pm.mu.Unlock()
		pc.cleanup()
	}()

	created, uncertain, rejections, probeErr := pm.runProtocolProbe(pc, prevMapping)

	var (
		closed       bool
		mapperSealed bool
		aborted      bool
		toClean      []cleanupCandidate
		keepSlot     *PortMapping
	)
	pm.mu.Lock()
	closed = pm.closed
	mapperSealed = closed || !pm.enabled || pm.epoch != entryEpoch
	aborted = ctx.Err() != nil || pc.discoveryCtx.Err() != nil
	pm.lastProbeRejections = rejections

	if mapperSealed {
		// Chronological teardown order: detached old mappings first, then active,
		// then uncertain attempts, then any late-converged mapping (dedup keeps newest metadata!).
		toClean = append(toClean, pm.pendingTeardown...)
		pm.pendingTeardown = nil
		if pm.mapping != nil {
			toClean = append(toClean, cleanupCandidate{
				mapping:         *pm.mapping,
				confirmedCreate: true,
				unconverged:     pm.mappingUncertain,
			})
			pm.mapping = nil
			pm.mappingUncertain = false
		}
		toClean = append(toClean, uncertain...)
		if probeErr == nil {
			toClean = append(toClean, cleanupCandidate{mapping: created, confirmedCreate: true})
		}
		pm.mu.Unlock()

		pm.runCleanupRoundOwned(toClean, nil)
		if closed {
			return PortMapping{}, ErrPortMapperClosed
		}
		return PortMapping{}, ErrPortMappingDisabled
	}

	if aborted {
		// Parent cancellation or probe timeout: convergence wait may only settle side effects
		// for cleanup and MUST NEVER authorize publishing a new mapping or clearing uncertainty.
		if pm.mapping != nil {
			cp := *pm.mapping
			keepSlot = &cp
		}
		if probeErr == nil {
			if keepSlot != nil && sameDeleteSlot(&created, keepSlot) {
				// Preserve newest reachable dial/teardown metadata (e.g. new localIP after DHCP change)
				// without publishing the cancelled renewal or clearing mappingUncertain.
				pm.mapping.localIP = created.localIP
				pm.mapping.gatewayIP = created.gatewayIP
				pm.mapping.pcpNonce = created.pcpNonce
				pm.mapping.upnpControl = created.upnpControl
				pm.mapping.upnpDescURL = created.upnpDescURL
				pm.mapping.upnpDeviceUDN = created.upnpDeviceUDN
				pm.mapping.upnpService = created.upnpService
				pm.mapping.upnpSourceIP = created.upnpSourceIP
			} else {
				toClean = append(toClean, cleanupCandidate{mapping: created, confirmedCreate: true})
			}
		}
		for _, cand := range uncertain {
			if keepSlot != nil && sameDeleteSlot(&cand.mapping, keepSlot) {
				if cand.unconverged {
					pm.mappingUncertain = true
				}
				continue
			}
			toClean = append(toClean, cand)
		}
		retErr := ctx.Err()
		if retErr == nil {
			if probeErr != nil {
				retErr = probeErr
			} else {
				retErr = pc.discoveryCtx.Err()
			}
		}
		if keepSlot == nil && ctx.Err() == nil && retErr != nil {
			pm.lastErr = retErr.Error()
		}
		pm.mu.Unlock()

		if len(toClean) > 0 {
			pm.runCleanupRoundOwned(toClean, keepSlot)
		}
		return PortMapping{}, retErr
	}

	if probeErr != nil {
		if pm.mapping != nil {
			toClean = append(toClean, cleanupCandidate{
				mapping:         *pm.mapping,
				confirmedCreate: true,
				unconverged:     pm.mappingUncertain,
			})
		}
		toClean = append(toClean, uncertain...)
		pm.mapping = nil
		pm.mappingUncertain = false
		pm.lastErr = probeErr.Error()
		pm.mu.Unlock()

		if len(toClean) > 0 {
			pm.runCleanupRoundOwned(toClean, nil)
		}
		return PortMapping{}, probeErr
	}

	mCopy := created
	keepSlot = &mCopy
	sameAsPrev := pm.mapping != nil && sameDeleteSlot(pm.mapping, keepSlot)
	// Preserve any prior unsettled uncertainty on this slot (a later success does not prove
	// an earlier unconverged attempt on the same slot settled cleanly).
	nextUncertain := false
	if sameAsPrev {
		nextUncertain = pm.mappingUncertain
	} else if pm.mapping != nil {
		toClean = append(toClean, cleanupCandidate{
			mapping:         *pm.mapping,
			confirmedCreate: true,
			unconverged:     pm.mappingUncertain,
		})
	}
	for _, cand := range uncertain {
		if sameDeleteSlot(&cand.mapping, keepSlot) {
			if cand.unconverged {
				nextUncertain = true
			}
			continue
		}
		toClean = append(toClean, cand)
	}
	pm.mapping = &mCopy
	pm.mappingUncertain = nextUncertain
	pm.lastErr = ""
	pm.mu.Unlock()

	if len(toClean) > 0 {
		pm.runCleanupRoundOwned(toClean, keepSlot)
	}
	return created, nil
}

func (pm *PortMapper) runProtocolProbe(pc *probeControl, prevMapping *PortMapping) (PortMapping, []cleanupCandidate, []PortMapProtocolRejection, error) {
	gw, localIP := pm.resolveGatewayAndLocalIP()
	var (
		uncertain         []cleanupCandidate
		rejections        []PortMapProtocolRejection
		firstPermanentErr error
	)
	recordRejection := func(proto, target string, err error) {
		if err == nil {
			return
		}
		isPerm := errors.Is(err, ErrPermanentLeaseRejected)
		if isPerm && firstPermanentErr == nil {
			firstPermanentErr = err
		}
		rejections = append(rejections, PortMapProtocolRejection{
			Protocol:          proto,
			Target:            target,
			PermanentLeaseErr: isPerm,
			Err:               err.Error(),
			At:                time.Now(),
		})
	}

	// 1. Fast binary protocols (PCP -> NAT-PMP) against default gateway UDP 5351.
	if gw.IsValid() {
		if pc.discoveryCtx.Err() != nil {
			return PortMapping{}, uncertain, rejections, pc.discoveryCtx.Err()
		}
		m, outcome, unconverged, err := pm.mapPCP(pc, gw, localIP, prevMapping)
		if outcome == mapOutcomeConfirmed {
			return m, uncertain, rejections, nil
		}
		recordRejection("pcp", gw.String(), err)
		if outcome == mapOutcomeUncertain {
			uncertain = append(uncertain, cleanupCandidate{mapping: m, confirmedCreate: false, unconverged: unconverged})
		}
		if pc.discoveryCtx.Err() != nil {
			return PortMapping{}, uncertain, rejections, err
		}

		m, outcome, unconverged, err = pm.mapNATPMP(pc, gw, localIP)
		if outcome == mapOutcomeConfirmed {
			return m, uncertain, rejections, nil
		}
		recordRejection("natpmp", gw.String(), err)
		if outcome == mapOutcomeUncertain {
			uncertain = append(uncertain, cleanupCandidate{mapping: m, confirmedCreate: false, unconverged: unconverged})
		}
		if pc.discoveryCtx.Err() != nil {
			return PortMapping{}, uncertain, rejections, err
		}
	}

	// 2. UPnP IGD (SSDP M-SEARCH + SOAP WANIPConnection / WANPPPConnection).
	m, upnpUncertain, upnpRejs, upnpPermErr, err := pm.mapUPnP(pc, localIP)
	uncertain = append(uncertain, upnpUncertain...)
	rejections = append(rejections, upnpRejs...)
	if firstPermanentErr == nil && upnpPermErr != nil {
		firstPermanentErr = upnpPermErr
	}
	if err == nil {
		return m, uncertain, rejections, nil
	}
	if pc.parentCtx.Err() != nil {
		return PortMapping{}, uncertain, rejections, err
	}
	if firstPermanentErr != nil && !errors.Is(err, ErrPermanentLeaseRejected) {
		return PortMapping{}, uncertain, rejections, firstPermanentErr
	}
	return PortMapping{}, uncertain, rejections, err
}
