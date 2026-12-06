package server

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/gorilla/websocket"
)

type crashWSMessage struct {
	Type     string              `json:"type"`
	Enabled  *bool               `json:"enabled,omitempty"`
	Watching []string            `json:"watching,omitempty"`
	Crash    *AndroidCrashRecord `json:"crash,omitempty"`
}

func (s *Server) handleAndroidCrashesWS(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}

	conn, err := s.upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer conn.Close()

	events, cancel := s.crashWatcher.Subscribe()
	defer cancel()

	// Send initial status snapshot.
	st := s.crashWatcher.Status()
	initMsg := crashWSMessage{
		Type:     "status",
		Enabled:  &st.Enabled,
		Watching: st.Watching,
	}
	_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
	if err := conn.WriteJSON(initMsg); err != nil {
		return
	}

	// Drain client frames so close/ping frames are handled promptly.
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		for {
			if _, _, err := conn.ReadMessage(); err != nil {
				return
			}
		}
	}()

	ticker := time.NewTicker(25 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-readDone:
			return
		case <-r.Context().Done():
			return
		case <-ticker.C:
			_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if err := conn.WriteMessage(websocket.PingMessage, nil); err != nil {
				return
			}
		case ev, ok := <-events:
			if !ok {
				return
			}
			recCopy := ev.Crash
			msgType := ev.Type
			if msgType == "" {
				msgType = "crash"
			}
			_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
			if err := conn.WriteJSON(crashWSMessage{
				Type:  msgType,
				Crash: &recCopy,
			}); err != nil {
				return
			}
		}
	}
}

func (s *Server) handleAndroidCrashesList(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}
	serial := strings.TrimSpace(r.URL.Query().Get("deviceSerial"))
	if serial == "" {
		serial = strings.TrimSpace(r.URL.Query().Get("serial"))
	}
	records := s.crashWatcher.List(serial)
	st := s.crashWatcher.Status()
	writeJSON(w, map[string]any{
		"crashes":    records,
		"enabled":    st.Enabled,
		"watching":   st.Watching,
		"storageDir": st.StorageDir,
	})
}

func (s *Server) handleAndroidCrashDetail(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}
	id := strings.TrimSpace(r.URL.Query().Get("id"))
	if id == "" {
		writeAPIError(w, http.StatusBadRequest, "id parameter is required")
		return
	}
	rec, content, err := s.crashWatcher.Get(id)
	if err != nil {
		if errors.Is(err, errCrashNotFound) {
			writeAPIError(w, http.StatusNotFound, err.Error())
			return
		}
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	logPath, _, _ := s.crashWatcher.GetLogFilePath(id)
	writeJSON(w, map[string]any{
		"crash":   rec,
		"content": content,
		"logPath": logPath,
	})
}

func (s *Server) handleAndroidCrashDownload(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}
	id := strings.TrimSpace(r.URL.Query().Get("id"))
	if id == "" {
		writeAPIError(w, http.StatusBadRequest, "id parameter is required")
		return
	}
	fullPath, fileName, err := s.crashWatcher.GetLogFilePath(id)
	if err != nil {
		writeAPIError(w, http.StatusNotFound, err.Error())
		return
	}
	data, err := os.ReadFile(fullPath)
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("Content-Disposition", fmt.Sprintf(`attachment; filename="%s"`, fileName))
	_, _ = w.Write(data)
}

func (s *Server) handleAndroidCrashDelete(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}
	id := strings.TrimSpace(r.URL.Query().Get("id"))
	if id == "" {
		writeAPIError(w, http.StatusBadRequest, "id parameter is required")
		return
	}
	if err := s.crashWatcher.Delete(id); err != nil {
		if errors.Is(err, errCrashNotFound) {
			writeAPIError(w, http.StatusNotFound, err.Error())
			return
		}
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, map[string]any{"deleted": id})
}

func (s *Server) handleAndroidCrashesClear(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}
	serial := strings.TrimSpace(r.URL.Query().Get("deviceSerial"))
	if serial == "" {
		serial = strings.TrimSpace(r.URL.Query().Get("serial"))
	}
	removed := s.crashWatcher.Clear(serial)
	writeJSON(w, map[string]any{"removed": removed})
}

func (s *Server) handleAndroidCrashWatcherStatus(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}
	writeJSON(w, s.crashWatcher.Status())
}

func (s *Server) handleAndroidCrashWatcherToggle(w http.ResponseWriter, r *http.Request) {
	if s.crashWatcher == nil {
		writeAPIError(w, http.StatusServiceUnavailable, "crash watcher not initialized")
		return
	}
	var req struct {
		Enabled bool `json:"enabled"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, "invalid request body")
		return
	}
	var online []string
	if req.Enabled && s.eventStream != nil {
		for _, d := range s.eventStream.Snapshot() {
			if d.State == "device" && d.Serial != "" && !strings.HasPrefix(d.Serial, "ios:") {
				online = append(online, d.Serial)
			}
		}
	}
	s.crashWatcher.SetEnabled(req.Enabled, online)
	writeJSON(w, s.crashWatcher.Status())
}
