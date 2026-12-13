package conn

import (
	"bytes"
	"encoding/json"
	"errors"

	"sshmon/mesh/proto"
)

type apiErrorFields APIError

func (e APIError) validateUpgrade() error {
	if e.Code != ErrCodeUpgradeRequired {
		if e.Upgrade != nil {
			return errors.New("unexpected upgrade payload")
		}
		return nil
	}
	u := e.Upgrade
	if e.Retryable || (e.Stage != StageChannel && e.Stage != StagePeer) || u == nil || u.RequiredVersion == "" ||
		(u.Target != "app" && u.Target != "localNetd" && u.Target != "peerNetd") {
		return errors.New("invalid upgradeRequired error")
	}
	return nil
}

func (e APIError) MarshalJSON() ([]byte, error) {
	if err := e.validateUpgrade(); err != nil {
		return nil, err
	}
	var detail any
	switch {
	case e.engineReasons != nil:
		detail = e.engineReasons
	case e.Detail != nil:
		detail = e.Detail
	}
	return json.Marshal(struct {
		apiErrorFields
		Detail any `json:"detail,omitempty"`
	}{apiErrorFields(e), detail})
}

func (e *APIError) UnmarshalJSON(data []byte) error {
	var wire struct {
		apiErrorFields
		Upgrade json.RawMessage `json:"upgrade"`
		Detail  json.RawMessage `json:"detail"`
	}
	if err := decodeErrorJSON(data, &wire); err != nil {
		return err
	}
	decoded := APIError(wire.apiErrorFields)
	if wire.Upgrade != nil {
		if decoded.Code != ErrCodeUpgradeRequired {
			return errors.New("unexpected upgrade payload")
		}
		if err := decodeErrorJSON(wire.Upgrade, &decoded.Upgrade); err != nil {
			return err
		}
	}
	if err := decoded.validateUpgrade(); err != nil {
		return err
	}
	if detail := bytes.TrimSpace(wire.Detail); len(detail) > 0 && !bytes.Equal(detail, []byte("null")) {
		if detail[0] == '[' {
			if err := json.Unmarshal(detail, &decoded.engineReasons); err != nil {
				return err
			}
		} else {
			decoded.Detail = new(proto.DenyDetail)
			if err := decodeErrorJSON(detail, decoded.Detail); err != nil {
				return err
			}
		}
	}
	*e = decoded
	return nil
}

func decodeErrorJSON(data []byte, dst any) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	return decoder.Decode(dst)
}
