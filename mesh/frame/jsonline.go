package frame

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"io"
)

// MaxHeaderLine is the size limit for a JSON control/header line on a stream.
const MaxHeaderLine = 64 * 1024

// WriteJSONLine writes v as one line of compact JSON followed by '\n'.
func WriteJSONLine(w io.Writer, v any) error {
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = w.Write(append(raw, '\n'))
	return err
}

// ReadJSONLine reads one '\n'-terminated JSON line of at most maxBytes into dst.
func ReadJSONLine(br *bufio.Reader, maxBytes int, dst any) error {
	var line []byte
	for {
		frag, err := br.ReadSlice('\n')
		line = append(line, frag...)
		if len(line) > maxBytes {
			return errors.New("json header line exceeds maximum allowed size")
		}
		if err == nil {
			break
		}
		if !errors.Is(err, bufio.ErrBufferFull) {
			return err
		}
	}
	line = bytes.TrimSpace(line)
	if len(line) == 0 {
		return errors.New("empty json header line")
	}
	return json.Unmarshal(line, dst)
}
