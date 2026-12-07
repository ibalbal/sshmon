package server

import (
	"errors"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"
	"gorm.io/gorm"
	"gorm.io/gorm/clause"
)

var (
	relayRegionCodeRegex = regexp.MustCompile(`^[a-z]{2,8}(-[a-z0-9]{1,12}){0,3}$`)
	// Require at least two DNS labels so single-label internal cluster names (e.g. mysql, redis, kubernetes) are rejected.
	relayHostnameRegex = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$`)

	nonPublicRelayPrefixes = []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"),
		netip.MustParsePrefix("10.0.0.0/8"),
		netip.MustParsePrefix("100.64.0.0/10"), // RFC 6598 CGNAT
		netip.MustParsePrefix("127.0.0.0/8"),
		netip.MustParsePrefix("169.254.0.0/16"), // link-local / cloud metadata
		netip.MustParsePrefix("172.16.0.0/12"),
		netip.MustParsePrefix("192.0.0.0/24"),
		netip.MustParsePrefix("192.0.2.0/24"), // RFC 5737 TEST-NET-1
		netip.MustParsePrefix("192.168.0.0/16"),
		netip.MustParsePrefix("198.18.0.0/15"),   // RFC 2544 benchmarking
		netip.MustParsePrefix("198.51.100.0/24"), // RFC 5737 TEST-NET-2
		netip.MustParsePrefix("203.0.113.0/24"),  // RFC 5737 TEST-NET-3
		netip.MustParsePrefix("224.0.0.0/4"),     // multicast
		netip.MustParsePrefix("240.0.0.0/4"),     // reserved / broadcast
		netip.MustParsePrefix("::/96"),           // deprecated IPv4-compatible IPv6 (e.g. ::127.0.0.1)
		netip.MustParsePrefix("::/128"),
		netip.MustParsePrefix("::1/128"),
		netip.MustParsePrefix("::ffff:0:0/96"),   // IPv4-mapped IPv6
		netip.MustParsePrefix("::ffff:0:0:0/96"), // RFC 2765 IPv4-translated IPv6
		netip.MustParsePrefix("64:ff9b::/96"),    // RFC 6052 NAT64 well-known prefix
		netip.MustParsePrefix("64:ff9b:1::/48"),  // RFC 8215 NAT64 local-use prefix
		netip.MustParsePrefix("100::/64"),        // RFC 6666 discard-only
		netip.MustParsePrefix("2001::/32"),       // RFC 4380 Teredo
		netip.MustParsePrefix("2001:db8::/32"),   // RFC 3849 documentation
		netip.MustParsePrefix("2002::/16"),       // RFC 3056 6to4
		netip.MustParsePrefix("fc00::/7"),        // IPv6 ULA
		netip.MustParsePrefix("fe80::/10"),       // IPv6 link-local
		netip.MustParsePrefix("fec0::/10"),       // deprecated site-local IPv6
		netip.MustParsePrefix("ff00::/8"),        // IPv6 multicast
	}

	blockedRelayHostSuffixes = []string{
		".localhost",
		".local",
		".internal",
		".home.arpa",
		".metadata.goog",
		".svc",
		".cluster.local",
		".lan",
		".corp",
		".intranet",
	}
)

func isPublicRelayIP(addr netip.Addr) bool {
	if !addr.IsValid() || addr.Zone() != "" {
		return false
	}
	u := addr.Unmap()
	if u.IsLoopback() || u.IsPrivate() || u.IsLinkLocalUnicast() ||
		u.IsLinkLocalMulticast() || u.IsInterfaceLocalMulticast() ||
		u.IsMulticast() || u.IsUnspecified() {
		return false
	}
	for _, p := range nonPublicRelayPrefixes {
		if p.Contains(u) {
			return false
		}
	}
	return true
}

func isAllASCIIDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func isASCIIHexPrefixed(s string) bool {
	if len(s) < 3 || !strings.HasPrefix(s, "0x") {
		return false
	}
	for i := 2; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return false
		}
	}
	return true
}

func isSuspiciousNumericHost(host string) bool {
	if host == "" {
		return true
	}
	if isASCIIHexPrefixed(host) || isAllASCIIDigits(host) {
		return true
	}
	labels := strings.Split(host, ".")
	allNumeric := true
	for _, lbl := range labels {
		if lbl == "" {
			return true
		}
		if !isAllASCIIDigits(lbl) && !isASCIIHexPrefixed(lbl) {
			allNumeric = false
		}
	}
	if allNumeric {
		return true
	}
	last := labels[len(labels)-1]
	return isAllASCIIDigits(last) || isASCIIHexPrefixed(last)
}

func isBlockedRelayHostname(host string) bool {
	if host == "localhost" || host == "metadata" || host == "metadata.goog" {
		return true
	}
	for _, suffix := range blockedRelayHostSuffixes {
		if strings.HasSuffix(host, suffix) {
			return true
		}
	}
	return false
}

func validateRelayHost(rawHost string) (string, error) {
	trimmed := strings.TrimSpace(rawHost)
	if trimmed == "" || len(trimmed) > 191 || hasControlChars(trimmed) || !utf8.ValidString(trimmed) {
		return "", errors.New("invalid relay host")
	}
	bracketed := false
	if strings.HasPrefix(trimmed, "[") || strings.HasSuffix(trimmed, "]") {
		if !(strings.HasPrefix(trimmed, "[") && strings.HasSuffix(trimmed, "]")) {
			return "", errors.New("invalid bracketed relay host")
		}
		trimmed = trimmed[1 : len(trimmed)-1]
		if trimmed == "" || strings.ContainsAny(trimmed, "[]") {
			return "", errors.New("invalid bracketed relay host")
		}
		bracketed = true
	} else if strings.ContainsAny(trimmed, "[]") {
		return "", errors.New("invalid relay host brackets")
	}

	if bracketed {
		addr, err := netip.ParseAddr(trimmed)
		if err != nil || !addr.Is6() {
			return "", errors.New("bracketed relay host must be a valid IPv6 literal")
		}
		if !isPublicRelayIP(addr) {
			return "", errors.New("relay host must not target loopback, private, link-local, or reserved IP ranges")
		}
		return addr.Unmap().String(), nil
	}

	if strings.ContainsRune(trimmed, ':') {
		addr, err := netip.ParseAddr(trimmed)
		if err != nil {
			return "", errors.New("invalid relay host")
		}
		if !isPublicRelayIP(addr) {
			return "", errors.New("relay host must not target loopback, private, link-local, or reserved IP ranges")
		}
		return addr.Unmap().String(), nil
	}

	host := strings.ToLower(strings.TrimSuffix(trimmed, "."))
	if host == "" || strings.ContainsAny(host, " \t/@?#") {
		return "", errors.New("invalid relay host")
	}
	if isBlockedRelayHostname(host) {
		return "", errors.New("relay host must be a publicly routable hostname or IP")
	}
	if addr, err := netip.ParseAddr(host); err == nil {
		if !isPublicRelayIP(addr) {
			return "", errors.New("relay host must not target loopback, private, link-local, or reserved IP ranges")
		}
		return addr.Unmap().String(), nil
	}
	if isSuspiciousNumericHost(host) {
		return "", errors.New("non-canonical numeric IP hosts are not allowed")
	}
	if !relayHostnameRegex.MatchString(host) {
		return "", errors.New("relay hostname must be a valid multi-label DNS name")
	}
	return host, nil
}

// ValidateRelayEndpointURL enforces strict https:// or wss:// scheme, rejects embedded userinfo,
// queries, fragments, control characters, and SSRF targets (loopback/private/link-local/CGNAT/reserved IPs).
func ValidateRelayEndpointURL(raw string) (string, error) {
	cleaned := strings.TrimSpace(raw)
	if cleaned == "" || len(cleaned) > 512 || !utf8.ValidString(cleaned) || hasUnicodeControlOrLineSep(cleaned) {
		return "", errors.New("endpointUrl must be a valid https:// or wss:// URL (max 512 bytes)")
	}
	if strings.ContainsAny(cleaned, "?#") {
		return "", errors.New("endpointUrl must not include a query string or fragment")
	}
	u, err := url.Parse(cleaned)
	if err != nil {
		return "", errors.New("invalid endpointUrl")
	}
	scheme := strings.ToLower(u.Scheme)
	if scheme != "https" && scheme != "wss" {
		return "", errors.New("endpointUrl scheme must be https:// or wss://")
	}
	if u.User != nil {
		return "", errors.New("endpointUrl must not contain embedded credentials")
	}
	if u.Host == "" {
		return "", errors.New("endpointUrl host is required")
	}
	if u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return "", errors.New("endpointUrl must not include a query string or fragment")
	}
	if portStr := u.Port(); portStr != "" {
		p, perr := strconv.Atoi(portStr)
		if perr != nil || p < 1 || p > 65535 {
			return "", errors.New("endpointUrl port must be between 1 and 65535")
		}
	}
	if _, herr := validateRelayHost(u.Hostname()); herr != nil {
		return "", herr
	}
	u.Scheme = scheme
	return u.String(), nil
}

// sortRelayRegionsRecommended enforces deterministic routing preference:
// healthy DESC, weight DESC, rttMsHint ASC, regionCode ASC.
func sortRelayRegionsRecommended(items []RelayRegionInfo) {
	sort.Slice(items, func(i, j int) bool {
		if items[i].Healthy != items[j].Healthy {
			return items[i].Healthy
		}
		if items[i].Weight != items[j].Weight {
			return items[i].Weight > items[j].Weight
		}
		if items[i].RTTMsHint != items[j].RTTMsHint {
			return items[i].RTTMsHint < items[j].RTTMsHint
		}
		return items[i].RegionCode < items[j].RegionCode
	})
}

func (s *Server) listRelayRegionInfos() ([]RelayRegionInfo, error) {
	var rows []RelayRegionModel
	if err := s.readerDB().
		Order("healthy DESC, weight DESC, rtt_ms_hint ASC, region_code ASC").
		Find(&rows).Error; err != nil {
		return nil, err
	}
	out := make([]RelayRegionInfo, 0, len(rows))
	for i := range rows {
		out = append(out, rows[i].ToInfo())
	}
	sortRelayRegionsRecommended(out)
	return out, nil
}

func (s *Server) handleListRecommendedRelays(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	relays, err := s.listRelayRegionInfos()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load relay regions")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"relays": relays})
}

func (s *Server) handleAdminListRelays(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	relays, err := s.listRelayRegionInfos()
	if err != nil {
		writeError(w, http.StatusInternalServerError, "failed to load relay regions")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"relays": relays})
}

func (s *Server) handleAdminCreateRelay(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	var req struct {
		RegionCode     string `json:"regionCode"`
		DisplayName    string `json:"displayName"`
		EndpointURL    string `json:"endpointUrl"`
		UDPRelayHost   string `json:"udpRelayHost"`
		UDPRelayPort   int    `json:"udpRelayPort"`
		Weight         *int   `json:"weight"`
		Healthy        *bool  `json:"healthy"`
		ActiveSessions int    `json:"activeSessions"`
		RTTMsHint      int    `json:"rttMsHint"`
	}
	if serr := decodeStrictJSONBody(w, r, &req, maxTeamJSONBodyBytes); serr != nil {
		writeError(w, serr.code, serr.message)
		return
	}

	regionCode := strings.TrimSpace(req.RegionCode)
	if !relayRegionCodeRegex.MatchString(regionCode) {
		writeError(w, http.StatusBadRequest, "regionCode must match ^[a-z]{2,8}(-[a-z0-9]{1,12}){0,3}$")
		return
	}
	displayName := strings.TrimSpace(req.DisplayName)
	if displayName == "" {
		displayName = regionCode
	}
	if !utf8.ValidString(displayName) || utf8.RuneCountInString(displayName) > 100 || hasUnicodeControlOrLineSep(displayName) {
		writeError(w, http.StatusBadRequest, "displayName must be 1 to 100 printable UTF-8 characters")
		return
	}
	endpointURL, uerr := ValidateRelayEndpointURL(req.EndpointURL)
	if uerr != nil {
		writeError(w, http.StatusBadRequest, uerr.Error())
		return
	}
	udpHost := strings.TrimSpace(req.UDPRelayHost)
	if udpHost != "" {
		normHost, herr := validateRelayHost(udpHost)
		if herr != nil {
			writeError(w, http.StatusBadRequest, "udpRelayHost: "+herr.Error())
			return
		}
		udpHost = normHost
	}
	if req.UDPRelayPort < 0 || req.UDPRelayPort > 65535 {
		writeError(w, http.StatusBadRequest, "udpRelayPort must be between 0 and 65535")
		return
	}
	weight := 100
	if req.Weight != nil {
		weight = *req.Weight
	}
	if weight < 1 || weight > 1000 {
		writeError(w, http.StatusBadRequest, "weight must be between 1 and 1000")
		return
	}
	healthy := true
	if req.Healthy != nil {
		healthy = *req.Healthy
	}
	if req.ActiveSessions < 0 || req.RTTMsHint < 0 {
		writeError(w, http.StatusBadRequest, "activeSessions and rttMsHint cannot be negative")
		return
	}

	now := s.nowUTC()
	nowMs := now.UnixMilli()
	rec := RelayRegionModel{
		ID:             uuid.NewString(),
		RegionCode:     regionCode,
		DisplayName:    displayName,
		EndpointURL:    endpointURL,
		UDPRelayHost:   udpHost,
		UDPRelayPort:   req.UDPRelayPort,
		Weight:         weight,
		Healthy:        healthy,
		ActiveSessions: req.ActiveSessions,
		RTTMsHint:      req.RTTMsHint,
		UpdatedAtMs:    nowMs,
		CreatedAt:      now,
		UpdatedAt:      now,
	}

	txErr := runSerializedTeamTx(s.db, func(tx *gorm.DB) error {
		// Serialize concurrent multi-region creation on MySQL/InnoDB using the singleton settings row.
		// Fail closed on lock-wait timeout, deadlock, or missing singleton row.
		if tx.Dialector.Name() != "sqlite" {
			var st ServerSettingModel
			if lerr := tx.Clauses(clause.Locking{Strength: "UPDATE"}).Select("id").First(&st, "id = ?", 1).Error; lerr != nil {
				return lerr
			}
		}
		var dup RelayRegionModel
		if err := tx.Select("id, region_code").Where("region_code = ?", regionCode).First(&dup).Error; err == nil {
			if dup.RegionCode == regionCode {
				return &httpStatusError{code: http.StatusConflict, message: "relay regionCode already exists"}
			}
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			return err
		}

		var count int64
		if err := tx.Model(&RelayRegionModel{}).Count(&count).Error; err != nil {
			return err
		}
		if count >= 1 && !s.AllowsTeamFeatures() {
			return &httpStatusError{
				code:    http.StatusPaymentRequired,
				message: "registering multiple relay regions requires an active team or enterprise license",
			}
		}

		if err := tx.Select("*").Create(&rec).Error; err != nil {
			if isUniqueConstraintError(err) {
				return &httpStatusError{code: http.StatusConflict, message: "relay regionCode already exists"}
			}
			return err
		}
		return nil
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to register relay region")
		return
	}

	writeJSON(w, http.StatusCreated, map[string]any{"relay": rec.ToInfo()})
}

func (s *Server) handleAdminDeleteRelay(w http.ResponseWriter, r *http.Request, _ *UserModel) {
	relayID := strings.TrimSpace(r.PathValue("id"))
	if !isValidTeamResourceID(relayID) {
		writeError(w, http.StatusBadRequest, "invalid relay id")
		return
	}
	txErr := s.db.Transaction(func(tx *gorm.DB) error {
		var existing RelayRegionModel
		q := tx.Select("id")
		if tx.Dialector.Name() != "sqlite" {
			q = q.Clauses(clause.Locking{Strength: "UPDATE"})
		}
		if err := q.First(&existing, "id = ?", relayID).Error; err != nil {
			if errors.Is(err, gorm.ErrRecordNotFound) {
				return &httpStatusError{code: http.StatusNotFound, message: "relay region not found"}
			}
			return err
		}
		// Enforce exact case-sensitive match under case-insensitive MySQL collations (utf8mb4_0900_ai_ci).
		if existing.ID != relayID {
			return &httpStatusError{code: http.StatusNotFound, message: "relay region not found"}
		}
		res := tx.Delete(&RelayRegionModel{}, "id = ?", existing.ID)
		if res.Error != nil {
			return res.Error
		}
		if res.RowsAffected == 0 {
			return &httpStatusError{code: http.StatusNotFound, message: "relay region not found"}
		}
		return nil
	})
	if txErr != nil {
		writeStatusError(w, txErr, "failed to delete relay region")
		return
	}
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}
