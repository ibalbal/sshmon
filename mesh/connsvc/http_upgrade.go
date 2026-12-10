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

func (s *upgradedStream) CloseWrite() error {
	if writer, ok := s.Conn.(interface{ CloseWrite() error }); ok {
		return writer.CloseWrite()
	}
	return nil
}

// upgradeStream switches a control connection to the SSH bridge protocol,
// preserving data the HTTP server read beyond the end of the request.
func upgradeStream(w http.ResponseWriter) (net.Conn, error) {
	wire, rw, err := http.NewResponseController(w).Hijack()
	if err != nil {
		return nil, err
	}
	const response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: sshmon-bridge\r\nConnection: Upgrade\r\n\r\n"
	if _, err := io.WriteString(wire, response); err != nil {
		_ = wire.Close()
		return nil, err
	}
	stream := &upgradedStream{Conn: wire}
	if rw != nil {
		stream.reader = rw.Reader
	}
	return stream, nil
}
