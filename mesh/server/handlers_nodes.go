package server

import (
	"errors"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"gorm.io/gorm"

	"sshmon/mesh/proto"
)

func (s *Server) handleListNodes(w http.ResponseWriter, r *http.Request, user *UserModel) {
	nodes := s.buildAuthorizedNodesForUser(user.ID, "")
	writeJSON(w, http.StatusOK, map[string]any{"nodes": nodes})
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
	now := time.Now().UTC()

	if nodeID != "" {
		var existing NodeModel
		err := s.db.First(&existing, "id = ?", nodeID).Error
		if err == nil {
			if existing.OwnerUserID != user.ID {
				writeError(w, http.StatusForbidden, "node belongs to another user")
				return
			}
			existing.Name = name
			existing.Hostname = strings.TrimSpace(req.Hostname)
			existing.OSType = strings.TrimSpace(req.OSType)
			existing.Version = strings.TrimSpace(req.Version)
			if strings.TrimSpace(req.PublicKey) != "" {
				existing.PublicKey = strings.TrimSpace(req.PublicKey)
			}
			if req.NATType != "" {
				existing.NATType = string(req.NATType)
			}
			if req.Endpoints != nil {
				existing.SetEndpoints(req.Endpoints)
			}
			if req.LANSubnets != nil {
				existing.SetLANSubnets(req.LANSubnets)
			}
			existing.AllowHostMetrics = req.Policy.AllowHostMetrics
			existing.AllowHostPTY = req.Policy.AllowHostPTY
			existing.ActAsConnector = req.Policy.ActAsConnector
			existing.SetSubnetPolicy(req.Policy.SubnetPolicy)
			existing.LastSeenAt = now
			existing.UpdatedAt = now

			if err := s.db.Save(&existing).Error; err != nil {
				writeError(w, http.StatusInternalServerError, "failed to update node")
				return
			}
			s.signal.UpdateNodeMeta(existing.ID, existing.Name, existing.AllowHostMetrics)
			s.broadcastPeerUpdate(existing.ID)
			writeJSON(w, http.StatusOK, existing.ToProto(user.Username, s.signal.IsOnline(existing.ID)))
			return
		} else if !errors.Is(err, gorm.ErrRecordNotFound) {
			writeError(w, http.StatusInternalServerError, "database error")
			return
		}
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

	if nodeID == "" {
		nodeID = uuid.NewString()
	}

	node := NodeModel{
		ID:               nodeID,
		OwnerUserID:      user.ID,
		Name:             name,
		Hostname:         strings.TrimSpace(req.Hostname),
		OSType:           strings.TrimSpace(req.OSType),
		Version:          strings.TrimSpace(req.Version),
		PublicKey:        strings.TrimSpace(req.PublicKey),
		NATType:          nat,
		Online:           false,
		AllowHostMetrics: req.Policy.AllowHostMetrics,
		AllowHostPTY:     req.Policy.AllowHostPTY,
		ActAsConnector:   req.Policy.ActAsConnector,
		LastSeenAt:       now,
		CreatedAt:        now,
		UpdatedAt:        now,
	}
	node.SetEndpoints(req.Endpoints)
	node.SetLANSubnets(req.LANSubnets)
	node.SetSubnetPolicy(req.Policy.SubnetPolicy)

	if err := s.db.Create(&node).Error; err != nil {
		writeError(w, http.StatusInternalServerError, "failed to register node")
		return
	}

	s.broadcastPeerUpdate(node.ID)
	writeJSON(w, http.StatusOK, node.ToProto(user.Username, s.signal.IsOnline(node.ID)))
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

	now := time.Now().UTC()
	node.AllowHostMetrics = req.AllowHostMetrics
	node.AllowHostPTY = req.AllowHostPTY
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
		return tx.Delete(&NodeModel{}, "id = ?", node.ID).Error
	})
	if err != nil {
		return err
	}

	s.relay.InvalidateAuthCache()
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
