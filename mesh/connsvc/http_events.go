package connsvc

import (
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	eventHeartbeatInterval = 15 * time.Second
	eventWriteTimeout      = 10 * time.Second
)

type eventCursor struct {
	epoch string
	seq   uint64
}

func parseEventCursor(raw string) eventCursor {
	epoch, rawSeq, ok := strings.Cut(strings.TrimSpace(raw), ":")
	if !ok || epoch == "" {
		return eventCursor{}
	}
	seq, err := strconv.ParseUint(rawSeq, 10, 64)
	if err != nil {
		return eventCursor{}
	}
	return eventCursor{epoch: epoch, seq: seq}
}

func (c eventCursor) String() string {
	return c.epoch + ":" + strconv.FormatUint(c.seq, 10)
}

func (s *Service) handleEvents(w http.ResponseWriter, r *http.Request) {
	if !requireNoBody(w, r) {
		return
	}
	initial, subscriber := s.events.subscribe(parseEventCursor(r.Header.Get("Last-Event-ID")))
	if subscriber == nil {
		writeError(w, errors.New("connection event stream is closed"))
		return
	}
	defer s.events.disconnect(subscriber)

	controller := http.NewResponseController(w)
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("AirTTY-Event-Epoch", s.events.epoch)
	w.WriteHeader(http.StatusOK)
	if !writeSSE(w, controller, "") {
		return
	}
	for _, ev := range initial {
		select {
		case <-subscriber.done:
			return
		case <-r.Context().Done():
			return
		default:
		}
		if !writeSSEEvent(w, controller, s.events.epoch, ev) {
			return
		}
	}

	heartbeat := time.NewTicker(eventHeartbeatInterval)
	defer heartbeat.Stop()
	for {
		select {
		case <-subscriber.done:
			return
		default:
		}
		select {
		case <-r.Context().Done():
			return
		case <-subscriber.done:
			return
		case ev := <-subscriber.queue:
			if !writeSSEEvent(w, controller, s.events.epoch, ev) {
				return
			}
		case <-heartbeat.C:
			if !writeSSE(w, controller, ": keepalive\n\n") {
				return
			}
		}
	}
}

func writeSSEEvent(w http.ResponseWriter, controller *http.ResponseController, epoch string, ev serviceEvent) bool {
	return writeSSE(w, controller, fmt.Sprintf("id: %s\nevent: %s\ndata: %s\n\n", eventCursor{epoch: epoch, seq: ev.id}, ev.kind, ev.data))
}

func writeSSE(w http.ResponseWriter, controller *http.ResponseController, frame string) bool {
	err := controller.SetWriteDeadline(time.Now().Add(eventWriteTimeout))
	if err == nil {
		defer controller.SetWriteDeadline(time.Time{})
	} else if !errors.Is(err, http.ErrNotSupported) {
		return false
	}
	if frame != "" {
		if _, err := fmt.Fprint(w, frame); err != nil {
			return false
		}
	}
	return controller.Flush() == nil
}
