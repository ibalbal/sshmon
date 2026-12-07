package server

import (
	"crypto/ed25519"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

func (s *Server) handleListNodes(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodes := s.buildAuthorizedNodesForUser(user.ID, "", true)
	writeJSON(w, http.StatusOK, map[string]any{"nodes": nodes})
}

func subnetPolicyEscalates(oldPol, nextPol proto.SubnetPolicy) bool {
	oldMode := oldPol.Mode
	if oldMode == "" {
		oldMode = proto.SubnetNone
	}
	nextMode := nextPol.Mode
	if nextMode == "" {
		nextMode = proto.SubnetNone
	}
	if nextMode == proto.SubnetNone {
		return false
	}
	if oldMode == proto.SubnetNone {
		return true
	}
	if oldMode != nextMode {
		return true
	}
	if nextMode == proto.SubnetCustomList {
		oldSet := make(map[string]bool, len(oldPol.AllowedRules))
		for _, r := range oldPol.AllowedRules {
			t := strings.TrimSpace(r)
			if t != "" {
				oldSet[t] = true
			}
		}
		for _, r := range nextPol.AllowedRules {
			t := strings.TrimSpace(r)
			if t != "" && !oldSet[t] {
				return true
			}
		}
	}
	return false
}

func normalizeHostnameForDedup(h string) string {
	s := strings.ToLower(strings.TrimSpace(h))
	s = strings.TrimSuffix(s, ".")
	for {
		switch {
		case strings.HasSuffix(s, ".local"):
			s = strings.TrimSuffix(s, ".local")
		case strings.HasSuffix(s, ".lan"):
			s = strings.TrimSuffix(s, ".lan")
		default:
			return strings.TrimSpace(s)
		}
	}
}

func isGenericDedupHostname(normHost string) bool {
	switch normHost {
	case "", "localhost", "localhost.localdomain", proto.BrandSlug + "-node", "iphone", "ipad", "ipod", "mac":
		return true
	default:
		return false
	}
}

func (s *Server) deduplicateOwnerNodes(ownerUserID, keepNodeID, machineID, osType, hostname string) (int, bool) {
	if ownerUserID == "" || machineID == "" {
		return 0, false
	}

	retiredIDs := make(map[string]struct{})
	retiredCount := 0
	replacedApprovedMachine := false

	// 1. Exact same-owner, same-machineId duplicates (strictly scoped to owner_user_id == ownerUserID).
	var exactDups []NodeModel
	if err := s.db.Where("owner_user_id = ? AND machine_id = ? AND id <> ?", ownerUserID, machineID, keepNodeID).Find(&exactDups).Error; err == nil {
		for i := range exactDups {
			dup := &exactDups[i]
			if !dup.PendingApproval {
				replacedApprovedMachine = true
			}
			if err := s.deleteNodeAndCascade(dup); err == nil {
				retiredIDs[dup.ID] = struct{}{}
				retiredCount++
			}
		}
	}

	// 2. Legacy offline ghost cleanup: same-owner, empty machine_id, offline, same os_type,
	// same normalized hostname (excluding generic/default hostnames).
	normOS := strings.ToLower(strings.TrimSpace(osType))
	normHost := normalizeHostnameForDedup(hostname)
	if normOS != "" && !isGenericDedupHostname(normHost) {
		var legacyCandidates []NodeModel
		if err := s.db.Where("owner_user_id = ? AND (machine_id = '' OR machine_id IS NULL) AND online = ? AND id <> ?", ownerUserID, false, keepNodeID).Find(&legacyCandidates).Error; err == nil {
			for i := range legacyCandidates {
				cand := &legacyCandidates[i]
				if _, already := retiredIDs[cand.ID]; already {
					continue
				}
				if cand.Online || s.signal.IsOnline(cand.ID) {
					continue
				}
				if strings.ToLower(strings.TrimSpace(cand.OSType)) != normOS {
					continue
				}
				if normalizeHostnameForDedup(cand.Hostname) != normHost {
					continue
				}
				if err := s.deleteNodeAndCascade(cand); err == nil {
					retiredIDs[cand.ID] = struct{}{}
					retiredCount++
				}
			}
		}
	}

	return retiredCount, replacedApprovedMachine
}

func (s *Server) handleRegisterNode(w http.ResponseWriter, r *http.Request, user *UserModel) {
	var req proto.RegisterNodeRequest
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	nodeID := strings.TrimSpace(req.NodeID)
	if len(nodeID) > relayNodeIDHeaderLen {
		writeError(w, http.StatusBadRequest, "nodeId cannot exceed 36 characters")
		return
	}
	reqMachineID, mErr := proto.NormalizeMachineIDHash(req.MachineID)
	if mErr != nil {
		writeError(w, http.StatusBadRequest, mErr.Error())
		return
	}

	now := time.Now().UTC()
	var parsedPub ed25519.PublicKey
	canonicalPub := ""
	keyVerified := false

	if strings.TrimSpace(req.PublicKey) != "" {
		pk, canon, err := DecodeNodeEd25519PublicKey(req.PublicKey)
		if err != nil {
			writeError(w, http.StatusBadRequest, "invalid node Ed25519 publicKey")
			return
		}
		parsedPub = pk
		canonicalPub = canon
		if strings.TrimSpace(req.Signature) != "" {
			if err := proto.VerifyRegisterNodeRequest(req, parsedPub, now); err != nil {
				writeError(w, http.StatusUnauthorized, "节点密钥持有签名校验失败: "+err.Error())
				return
			}
			keyVerified = true
		}
	}

	name := strings.TrimSpace(req.Name)
	if name == "" {
		name = strings.TrimSpace(req.Hostname)
	}
	if name == "" {
		name = "Unnamed Node"
	}
	nat := string(req.NATType)
	if nat == "" {
		nat = string(proto.NATUnknown)
	}
	normHostSSHPort, portErr := proto.ValidateHostSSHPort(req.Policy.HostSSHPort)
	if portErr != nil {
		writeError(w, http.StatusBadRequest, portErr.Error())
		return
	}
	normLocalFwdPorts, fwdErr := proto.NormalizeLocalForwardPorts(req.Policy.LocalForwardPorts)
	if fwdErr != nil {
		writeError(w, http.StatusBadRequest, fwdErr.Error())
		return
	}
	sanitizedHostSSHUser := ""
	if req.Policy.AllowHostSSH {
		sanitizedHostSSHUser = proto.SanitizeHostSSHUser(req.Policy.HostSSHUser)
	}
	homeRelayID := strings.TrimSpace(req.HomeRelayID)
	if len(homeRelayID) > 64 {
		homeRelayID = ""
	}
	requireApproval := s.effectiveRequireNodeApproval(user)

	if nodeID != "" {
		var existing NodeModel
		err := s.db.First(&existing, "id = ?", nodeID).Error
		if err == nil {
			if existing.OwnerUserID != user.ID {
				writeError(w, http.StatusForbidden, "node belongs to another user")
				return
			}

			keyRotating := existing.PublicKey != "" && canonicalPub != "" && existing.PublicKey != canonicalPub
			if keyRotating {
				// Allow clean-wipe key rotation ONLY for the authenticated owner presenting a valid
				// Ed25519 PoP signature AND matching hardware machineId; never permit arbitrary key swaps.
				canRotate := keyVerified && existing.MachineID != "" && reqMachineID != "" && existing.MachineID == reqMachineID
				if !canRotate {
					writeError(w, http.StatusForbidden, "安全拦截：禁止覆盖篡改已注册节点的 Ed25519 公钥")
					return
				}
				// Zero-Trust lock on clean-wipe key rotation: reject any privileged host capabilities
				// during key rotation (must be re-authorized locally via signed policy update afterward).
				reqSubnetMode := req.Policy.SubnetPolicy.Mode
				if reqSubnetMode == "" {
					reqSubnetMode = proto.SubnetNone
				}
				if req.Policy.AllowHostPTY || req.Policy.AllowHostSSH || req.Policy.AllowLocalForwards || len(normLocalFwdPorts) > 0 || req.Policy.ActAsConnector || reqSubnetMode != proto.SubnetNone {
					writeError(w, http.StatusForbidden, "安全拦截：节点密钥轮换时禁止开启终端、本机 SSH、端口暴露或内网转发权限，请完成注册后在本机重新授权")
					return
				}
			} else if existing.KeyVerified && !keyVerified {
				// If the node previously proved key ownership, any re-registration updating policy must also prove key ownership!
				escalatesPTY := req.Policy.AllowHostPTY && !existing.AllowHostPTY
				escalatesHostSSH := proto.HostSSHPolicyEscalates(existing.AllowHostSSH, existing.HostSSHPort, req.Policy.AllowHostSSH, req.Policy.HostSSHPort)
				escalatesLocalFwd := proto.LocalForwardPolicyEscalates(existing.AllowLocalForwards, existing.LocalForwardPorts(), req.Policy.AllowLocalForwards, normLocalFwdPorts)
				escalatesConn := (req.Policy.ActAsConnector && !existing.ActAsConnector) ||
					(req.Policy.ActAsConnector && subnetPolicyEscalates(existing.SubnetPolicy(), req.Policy.SubnetPolicy))
				if escalatesPTY || escalatesHostSSH || escalatesLocalFwd || escalatesConn {
					writeError(w, http.StatusForbidden, "安全拦截：未携带本机私钥签名的请求禁止开启终端、本机 SSH、端口暴露或内网转发权限")
					return
				}
			}

			// Backfill empty MachineID ONLY on verified PoP; never overwrite an established non-empty MachineID.
			if existing.MachineID == "" && reqMachineID != "" && keyVerified {
				existing.MachineID = reqMachineID
			}

			autoApproved := false
			if existing.PendingApproval && keyVerified && !requireApproval {
				existing.PendingApproval = false
				autoApproved = true
			}

			existing.Name = name
			existing.Hostname = strings.TrimSpace(req.Hostname)
			existing.OSType = strings.TrimSpace(req.OSType)
			existing.Version = strings.TrimSpace(req.Version)
			if canonicalPub != "" {
				existing.PublicKey = canonicalPub
			}
			if keyVerified {
				existing.KeyVerified = true
			}
			if req.NATType != "" {
				existing.NATType = string(req.NATType)
			}
			if homeRelayID != "" {
				existing.HomeRelayID = homeRelayID
			}
			if req.Endpoints != nil {
				existing.SetEndpoints(req.Endpoints)
			}
			if req.LANSubnets != nil {
				existing.SetLANSubnets(req.LANSubnets)
			}
			existing.AllowHostMetrics = req.Policy.AllowHostMetrics
			if keyRotating {
				existing.AllowHostPTY = false
				existing.AllowHostSSH = false
				existing.HostSSHPort = proto.DefaultHostSSHPort
				existing.HostSSHUser = ""
				existing.AllowLocalForwards = false
				existing.SetLocalForwardPorts(nil)
				existing.ActAsConnector = false
				existing.SetSubnetPolicy(proto.SubnetPolicy{Mode: proto.SubnetNone})
			} else {
				existing.AllowHostPTY = req.Policy.AllowHostPTY
				existing.AllowHostSSH = req.Policy.AllowHostSSH
				if req.Policy.HostSSHPort > 0 || keyVerified {
					existing.HostSSHPort = normHostSSHPort
				} else if existing.HostSSHPort <= 0 {
					existing.HostSSHPort = proto.DefaultHostSSHPort
				}
				if req.Policy.AllowHostSSH {
					if sanitizedHostSSHUser != "" {
						existing.HostSSHUser = sanitizedHostSSHUser
					}
				} else {
					existing.HostSSHUser = ""
				}
				existing.AllowLocalForwards = req.Policy.AllowLocalForwards
				if keyVerified || req.Policy.AllowLocalForwards || len(normLocalFwdPorts) > 0 || !existing.KeyVerified {
					existing.SetLocalForwardPorts(normLocalFwdPorts)
				}
				existing.ActAsConnector = req.Policy.ActAsConnector
				existing.SetSubnetPolicy(req.Policy.SubnetPolicy)
			}
			existing.LastSeenAt = now
			existing.UpdatedAt = now

			if err := s.db.Save(&existing).Error; err != nil {
				writeError(w, http.StatusInternalServerError, "failed to update node")
				return
			}

			if keyRotating {
				s.relay.InvalidateAuthCache()
				s.signal.DisconnectNode(existing.ID)
				s.relay.DisconnectNode(existing.ID)
				s.signal.invalidatePunchCache(existing.ID)
			} else if autoApproved {
				s.relay.InvalidateAuthCache()
				s.signal.invalidatePunchCache(existing.ID)
				s.signal.SetNodePendingApproval(existing.ID, false)
				if s.udpRelay != nil {
					s.udpRelay.InvalidateNodeMeta(existing.ID)
				}
			}

			retiredCount := 0
			if keyVerified && reqMachineID != "" && existing.MachineID == reqMachineID {
				retiredCount, _ = s.deduplicateOwnerNodes(user.ID, existing.ID, reqMachineID, existing.OSType, existing.Hostname)
			}

			s.signal.UpdateNodeMeta(existing.ID, existing.Name, existing.AllowHostMetrics)
			if retiredCount > 0 || autoApproved {
				s.broadcastOwnerPeersSnapshot(user.ID)
			}
			s.broadcastPeerUpdate(existing.ID)
			writeJSON(w, http.StatusOK, existing.ToProto(user.Username, s.signal.IsOnline(existing.ID)))
			return
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusInternalServerError, "database error")
			return
		}
	}

	if nodeID == "" {
		nodeID = uuid.NewString()
	}

	retiredCount := 0
	replacedApprovedMachine := false
	if keyVerified && reqMachineID != "" {
		retiredCount, replacedApprovedMachine = s.deduplicateOwnerNodes(user.ID, nodeID, reqMachineID, strings.TrimSpace(req.OSType), strings.TrimSpace(req.Hostname))
	}

	var ownedCount int64
	if err := s.db.Model(&NodeModel{}).Where("owner_user_id = ?", user.ID).Count(&ownedCount).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}
	if user.MaxNodes > 0 && int(ownedCount) >= user.MaxNodes {
		writeError(w, http.StatusForbidden, "maximum node quota reached")
		return
	}

	var totalActiveNodes int64
	if err := s.db.Model(&NodeModel{}).Count(&totalActiveNodes).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "database error")
		return
	}
	if err := s.CheckLicenseNodeQuota(int(totalActiveNodes)); err != nil {
		writeError(w, http.StatusForbidden, err.Error())
		return
	}

	// Default PendingApproval = false; quarantine subsequent new devices ONLY when opt-in
	// server flag/env (SSHMON_REQUIRE_NODE_APPROVAL=1) or per-user RequireNodeApproval is enabled,
	// and never re-quarantine a PoP-verified replacement of an already-approved same-machineId node.
	pendingApproval := ownedCount > 0 && requireApproval && !(keyVerified && replacedApprovedMachine)

	storedMachineID := ""
	if keyVerified && reqMachineID != "" {
		storedMachineID = reqMachineID
	}

	node := NodeModel{
		ID:                 nodeID,
		OwnerUserID:        user.ID,
		MachineID:          storedMachineID,
		Name:               name,
		Hostname:           strings.TrimSpace(req.Hostname),
		OSType:             strings.TrimSpace(req.OSType),
		Version:            strings.TrimSpace(req.Version),
		PublicKey:          canonicalPub,
		KeyVerified:        keyVerified,
		PendingApproval:    pendingApproval,
		NATType:            nat,
		HomeRelayID:        homeRelayID,
		Online:             false,
		AllowHostMetrics:   req.Policy.AllowHostMetrics,
		AllowHostPTY:       req.Policy.AllowHostPTY,
		AllowHostSSH:       req.Policy.AllowHostSSH,
		HostSSHPort:        normHostSSHPort,
		HostSSHUser:        sanitizedHostSSHUser,
		AllowLocalForwards: req.Policy.AllowLocalForwards,
		ActAsConnector:     req.Policy.ActAsConnector,
		LastSeenAt:         now,
		CreatedAt:          now,
		UpdatedAt:          now,
	}
	node.SetEndpoints(req.Endpoints)
	node.SetLANSubnets(req.LANSubnets)
	node.SetLocalForwardPorts(normLocalFwdPorts)
	node.SetSubnetPolicy(req.Policy.SubnetPolicy)

	if err := s.db.Create(&node).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to register node")
		return
	}

	if ownedCount > 0 && !replacedApprovedMachine && s.alerts != nil {
		if pendingApproval {
			s.alerts.EmitSecurityEvent(
				user.ID,
				NodeHostUUID(node.ID),
				node.Name,
				fmt.Sprintf("%s · 新设备待审批隔离", node.Name),
				fmt.Sprintf("检测到新设备「%s」登录账号 @%s，已自动隔离阻断组网互通，请确认是否本人操作并审批放行。", node.Name, user.Username),
				now,
			)
		} else {
			s.alerts.EmitSecurityEvent(
				user.ID,
				NodeHostUUID(node.ID),
				node.Name,
				fmt.Sprintf("%s · 新设备接入提醒", node.Name),
				fmt.Sprintf("新设备「%s」已注册接入账号 @%s 组网列表。如非本人设备请立即修改密码并移除该节点。", node.Name, user.Username),
				now,
			)
		}
	}

	if retiredCount > 0 {
		s.broadcastOwnerPeersSnapshot(user.ID)
	}
	if !node.PendingApproval {
		s.broadcastPeerUpdate(node.ID)
	}
	writeJSON(w, http.StatusOK, node.ToProto(user.Username, s.signal.IsOnline(node.ID)))
}

func (s *Server) handleApproveNode(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodeID := strings.TrimSpace(r.PathValue("id"))
	var node NodeModel
	if err := s.db.First(&node, "id = ?", nodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if node.OwnerUserID != user.ID && user.Role != proto.RoleAdmin {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}

	var req struct {
		Approved bool `json:"approved"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}

	now := time.Now().UTC()
	node.PendingApproval = !req.Approved
	node.UpdatedAt = now
	if err := s.db.Model(&NodeModel{}).Where("id = ?", node.ID).Updates(map[string]any{
		"pending_approval": node.PendingApproval,
		"updated_at":       now,
	}).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to update node approval")
		return
	}

	s.relay.InvalidateAuthCache()
	s.signal.invalidatePunchCache(node.ID)
	s.signal.SetNodePendingApproval(node.ID, node.PendingApproval)
	if s.udpRelay != nil {
		s.udpRelay.InvalidateNodeMeta(node.ID)
	}
	if node.PendingApproval {
		s.relay.DisconnectNode(node.ID)
		if s.signal.IsOnline(node.ID) {
			s.signal.SendToNode(node.ID, s.buildPeersSnapshotEnvelope(node.ID, node.OwnerUserID, true, now))
		}
	}
	s.broadcastOwnerPeersSnapshot(node.OwnerUserID)
	s.broadcastPeerUpdate(node.ID)

	ownerName := user.Username
	if node.OwnerUserID != user.ID {
		var owner UserModel
		if err := s.db.First(&owner, "id = ?", node.OwnerUserID).Error; err == nil {
			ownerName = owner.Username
		}
	}
	writeJSON(w, http.StatusOK, node.ToProto(ownerName, s.signal.IsOnline(node.ID)))
}

func (s *Server) handleUpdateNodePolicy(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodeID := strings.TrimSpace(r.PathValue("id"))
	var node NodeModel
	if err := s.db.First(&node, "id = ?", nodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if node.OwnerUserID != user.ID && user.Role != proto.RoleAdmin {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}

	var req proto.NodeSelfPolicy
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	normHostSSHPort, portErr := proto.ValidateHostSSHPort(req.HostSSHPort)
	if portErr != nil {
		writeError(w, http.StatusBadRequest, portErr.Error())
		return
	}
	normLocalFwdPorts, fwdErr := proto.NormalizeLocalForwardPorts(req.LocalForwardPorts)
	if fwdErr != nil {
		writeError(w, http.StatusBadRequest, fwdErr.Error())
		return
	}

	now := time.Now().UTC()
	escalatesPTY := req.AllowHostPTY && !node.AllowHostPTY
	escalatesHostSSH := proto.HostSSHPolicyEscalates(node.AllowHostSSH, node.HostSSHPort, req.AllowHostSSH, req.HostSSHPort)
	escalatesLocalFwd := proto.LocalForwardPolicyEscalates(node.AllowLocalForwards, node.LocalForwardPorts(), req.AllowLocalForwards, normLocalFwdPorts)
	escalatesConnector := (req.ActAsConnector && !node.ActAsConnector) ||
		(req.ActAsConnector && subnetPolicyEscalates(node.SubnetPolicy(), req.SubnetPolicy))
	escalates := escalatesPTY || escalatesHostSSH || escalatesLocalFwd || escalatesConnector

	var verifiedSig string
	var verifiedSignedAt int64
	if node.PublicKey != "" && strings.TrimSpace(req.Signature) != "" {
		if pub, _, perr := DecodeNodeEd25519PublicKey(node.PublicKey); perr == nil {
			if verr := proto.VerifyNodeSelfPolicy(node.ID, req, pub, now); verr == nil {
				verifiedSig = req.Signature
				verifiedSignedAt = req.SignedAt
			} else if escalates {
				writeError(w, http.StatusForbidden, "安全拦截：本机策略签名校验未通过，拒绝开启终端、本机 SSH 或内网转发权限")
				return
			}
		}
	}

	// Zero-Trust Anti-Escalation: if the node proved Ed25519 key ownership, nobody can remotely
	// enable AllowHostPTY / AllowHostSSH, change HostSSHPort, or ActAsConnector/expand SubnetPolicy
	// without a valid signature from the node's own private key!
	if node.KeyVerified && escalates && verifiedSig == "" {
		if s.alerts != nil {
			s.alerts.EmitSecurityEvent(
				node.OwnerUserID,
				NodeHostUUID(node.ID),
				node.Name,
				fmt.Sprintf("%s · 拦截远端高危提权请求", node.Name),
				fmt.Sprintf("已拦截通过云端接口远程开启节点「%s」本机直连终端、本机 SSH 隧道或扩大内网转发范围的操作（该权限仅限在设备本机开启）。", node.Name),
				now,
			)
		}
		writeError(w, http.StatusForbidden, "安全拦截：开启本机直连终端、本机 SSH 隧道或扩大内网转发范围必须在目标设备本机授权，远端仅允许关闭权限")
		return
	}

	node.AllowHostMetrics = req.AllowHostMetrics
	node.AllowHostPTY = req.AllowHostPTY
	node.AllowHostSSH = req.AllowHostSSH
	// Preserve existing HostSSHPort on unsigned remote emergency kill-switch when hostSSHPort is omitted (0).
	if verifiedSig != "" || req.HostSSHPort > 0 || !node.KeyVerified {
		if req.HostSSHPort > 0 || verifiedSig != "" {
			node.HostSSHPort = normHostSSHPort
		} else if node.HostSSHPort <= 0 {
			node.HostSSHPort = proto.DefaultHostSSHPort
		}
	}
	if req.AllowHostSSH {
		if u := proto.SanitizeHostSSHUser(req.HostSSHUser); u != "" {
			node.HostSSHUser = u
		}
	} else {
		node.HostSSHUser = ""
	}
	node.AllowLocalForwards = req.AllowLocalForwards
	// Preserve existing LocalForwardPorts on unsigned remote emergency kill-switch when localForwardPorts is omitted.
	if verifiedSig != "" || req.AllowLocalForwards || len(normLocalFwdPorts) > 0 || !node.KeyVerified {
		node.SetLocalForwardPorts(normLocalFwdPorts)
	}
	node.ActAsConnector = req.ActAsConnector
	node.SetSubnetPolicy(req.SubnetPolicy)
	node.UpdatedAt = now

	if err := s.db.Save(&node).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to update node policy")
		return
	}
	s.signal.UpdateNodeMeta(node.ID, node.Name, node.AllowHostMetrics)

	ownerName := user.Username
	if node.OwnerUserID != user.ID {
		var owner UserModel
		if err := s.db.First(&owner, "id = ?", node.OwnerUserID).Error; err == nil {
			ownerName = owner.Username
		}
	}

	info := node.ToProto(ownerName, s.signal.IsOnline(node.ID))
	info.PolicySignedAt = verifiedSignedAt
	info.PolicySignature = verifiedSig
	infoCopy := info
	s.signal.SendToNode(node.ID, proto.SignalEnvelope{
		Type:      "policy_updated",
		ToNodeID:  node.ID,
		Node:      &infoCopy,
		Timestamp: now.Unix(),
	})
	s.broadcastPeerUpdate(node.ID)

	writeJSON(w, http.StatusOK, info)
}

func (s *Server) handleUpdateNode(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodeID := strings.TrimSpace(r.PathValue("id"))
	var node NodeModel
	if err := s.db.First(&node, "id = ?", nodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if node.OwnerUserID != user.ID && user.Role != proto.RoleAdmin {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}

	var req struct {
		Name string `json:"name"`
	}
	if err := decodeJSONBody(r, &req); err != nil {
		writeError(w, http.StatusBadRequest, err.Error())
		return
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		writeError(w, http.StatusBadRequest, "name is required")
		return
	}

	node.Name = name
	node.UpdatedAt = time.Now().UTC()
	if err := s.db.Save(&node).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to update node")
		return
	}
	s.signal.UpdateNodeMeta(node.ID, node.Name, node.AllowHostMetrics)

	ownerName := user.Username
	if node.OwnerUserID != user.ID {
		var owner UserModel
		if err := s.db.First(&owner, "id = ?", node.OwnerUserID).Error; err == nil {
			ownerName = owner.Username
		}
	}

	s.broadcastPeerUpdate(node.ID)
	writeJSON(w, http.StatusOK, node.ToProto(ownerName, s.signal.IsOnline(node.ID)))
}

func (s *Server) handleDeleteNode(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodeID := strings.TrimSpace(r.PathValue("id"))
	var node NodeModel
	if err := s.db.First(&node, "id = ?", nodeID).Error; err != nil {
		writeError(w, http.StatusNotFound, "node not found")
		return
	}
	if node.OwnerUserID != user.ID && user.Role != proto.RoleAdmin {
		writeError(w, http.StatusForbidden, "forbidden")
		return
	}

	if err := s.deleteNodeAndCascade(&node); err != nil {
		writeError(w, http.StatusInternalServerError, "failed to delete node")
		return
	}
	s.broadcastOwnerPeersSnapshot(node.OwnerUserID)
	writeJSON(w, http.StatusOK, map[string]bool{"ok": true})
}

func (s *Server) deleteNodeAndCascade(node *NodeModel) error {
	now := time.Now().UTC()

	// Find active grants to notify grantees before deletion.
	var activeGrants []ShareGrantModel
	_ = s.db.Where("node_id = ? AND revoked_at IS NULL", node.ID).Find(&activeGrants).Error

	err := s.db.Transaction(func(tx *gorm.DB) error {
		if err := tx.Where("node_id = ?", node.ID).Delete(&ShareGrantModel{}).Error; err != nil {
			return err
		}
		if err := tx.Where("node_id = ?", node.ID).Delete(&ShareCodeModel{}).Error; err != nil {
			return err
		}
		if err := tx.Where("target_node_id = ?", node.ID).Delete(&NodeInboxCommandModel{}).Error; err != nil {
			return err
		}
		return tx.Delete(&NodeModel{}, "id = ?", node.ID).Error
	})
	if err != nil {
		return err
	}

	s.relay.InvalidateAuthCache()
	s.signal.invalidatePunchCache(node.ID)
	s.signal.DisconnectNode(node.ID)
	s.relay.DisconnectNode(node.ID)
	if s.snapshots != nil {
		s.snapshots.RemoveNodeHost(node.OwnerUserID, node.ID)
	}
	if s.alerts != nil {
		s.alerts.RemoveNode(node.OwnerUserID, node.ID)
	}

	for i := range activeGrants {
		g := &activeGrants[i]
		s.notifyGrantRevoked(g.NodeID, g.GranteeUserID, g.ID, g.ShareCodeID, now)
	}
	return nil
}
