package conn

import (
	"bytes"
	"encoding/json"

	"sshmon/mesh/proto"
)

type apiErrorFields APIError

func (e APIError) MarshalJSON() ([]byte, error) {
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
		Detail json.RawMessage `json:"detail"`
	}
	if err := decodeErrorJSON(data, &wire); err != nil {
		return err
	}
	decoded := APIError(wire.apiErrorFields)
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
