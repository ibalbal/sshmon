package connsvc

import (
	"bufio"
	"io"
	"net"
	"net/http"
)

type upgradedStream struct {
	net.Conn
	reader *bufio.Reader
}

func (s *upgradedStream) Read(p []byte) (int, error) {
	if s.reader != nil && s.reader.Buffered() > 0 {
		return s.reader.Read(p)
	}
	return s.Conn.Read(p)
}

// upgradeStream switches a control connection to the SSH bridge protocol,
// preserving data the HTTP server read beyond the end of the request.
func upgradeStream(w http.ResponseWriter) (net.Conn, error) {
	response := "HTTP/1.1 101 Switching Protocols\r\nUpgrade: sshmon-bridge\r\nConnection: Upgrade\r\n"
	// Hijack bypasses net/http's serialization of ResponseWriter headers.
	if epoch := w.Header().Get("AirTTY-Instance"); epoch != "" {
		response += "AirTTY-Instance: " + epoch + "\r\n"
	}
	wire, rw, err := http.NewResponseController(w).Hijack()
	if err != nil {
		return nil, err
	}
	if _, err := io.WriteString(wire, response+"\r\n"); err != nil {
		_ = wire.Close()
		return nil, err
	}
	stream := &upgradedStream{Conn: wire}
	if rw != nil {
		stream.reader = rw.Reader
	}
	return stream, nil
}
