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

func (s *Service) handleEvents(w http.ResponseWriter, r *http.Request) {
	if !requireNoBody(w, r) {
		return
	}
	lastID, _ := strconv.ParseUint(strings.TrimSpace(r.Header.Get("Last-Event-ID")), 10, 64)
	initial, subscriber := s.events.subscribe(lastID)
	if subscriber == nil {
		writeError(w, errors.New("connection event stream is closed"))
		return
	}
	defer s.events.disconnect(subscriber)

	controller := http.NewResponseController(w)
	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache")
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
		if !writeSSEEvent(w, controller, ev) {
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
			if !writeSSEEvent(w, controller, ev) {
				return
			}
		case <-heartbeat.C:
			if !writeSSE(w, controller, ": keepalive\n\n") {
				return
			}
		}
	}
}

func writeSSEEvent(w http.ResponseWriter, controller *http.ResponseController, ev serviceEvent) bool {
	return writeSSE(w, controller, fmt.Sprintf("id: %d\nevent: %s\ndata: %s\n\n", ev.id, ev.kind, ev.data))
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
