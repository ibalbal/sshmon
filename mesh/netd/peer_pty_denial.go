package netd

import (
	"encoding/json"
	"errors"
	"io"

	"sshmon/mesh/frame"
	"sshmon/mesh/proto"
)

// ReadPTYFrame preserves non-denial frames and consumes authorization denials
// at the hook boundary, before connsvc relays a frame to the client.
func (s *connPeerStream) ReadPTYFrame(scratch []byte) (byte, []byte, []byte, error) {
	kind, payload, scratch, err := frame.ReadInto(s.trackedStream, scratch)
	if err != nil {
		if !errors.Is(err, io.EOF) && !errors.Is(err, frame.ErrPayloadTooLarge) {
			err = connPeerStreamError(err, s.peerGrant)
		}
		return kind, nil, scratch, err
	}
	if kind == proto.PTYFrameControl {
		var control proto.PTYDenialControl
		if json.Unmarshal(payload, &control) == nil && control.Type == proto.PTYControlTypeDenied {
			return kind, nil, scratch, connPeerStreamError(control.PeerDenial, s.peerGrant)
		}
	}
	return kind, payload, scratch, nil
}
