package server

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"
	"strings"

	"adb-tool/backend/internal/proxy"
)

func (s *Server) handleProxyStart(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	var req struct {
		Port int `json:"port"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)
	port := req.Port
	if port <= 0 {
		port = s.proxyServer.Port()
		if port <= 0 {
			port = 8899
		}
	}

	if err := s.proxyServer.Start(port); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	Log.Add("proxy started", fmt.Sprintf("listening on :%d", s.proxyServer.Port()), nil, 0)
	writeJSON(w, map[string]interface{}{
		"ok":   true,
		"port": s.proxyServer.Port(),
	})
}

func (s *Server) handleProxyStop(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}

	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	if err := s.proxyServer.Stop(); err != nil {
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	Log.Add("proxy stopped", "", nil, 0)
	writeJSON(w, map[string]interface{}{
		"ok": true,
	})
}

func (s *Server) handleProxyStatus(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeJSON(w, map[string]interface{}{
			"running":      false,
			"port":         8899,
			"lanIps":       proxy.GetLocalIPs(),
			"sessionCount": 0,
			"ruleCount":    0,
		})
		return
	}

	writeJSON(w, map[string]interface{}{
		"running":          s.proxyServer.IsRunning(),
		"port":             s.proxyServer.Port(),
		"lanIps":           proxy.GetLocalIPs(),
		"sessionCount":     s.proxyServer.Sessions().Count(),
		"ruleCount":        len(s.proxyServer.Rules().GetAll()),
		"passthroughCount": len(s.proxyServer.Passthrough().Settings().Hosts),
		"throttle":         s.proxyServer.Throttle().Get(),
		"throttleStats":    s.proxyServer.Throttle().Stats(),
		"upstream":         s.proxyServer.Upstream().Get(),
	})
}

func (s *Server) handleProxySessions(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeJSON(w, []*proxy.ProxySession{})
		return
	}

	filter := r.URL.Query().Get("filter")
	limitStr := r.URL.Query().Get("limit")
	limit := 100
	if l, err := strconv.Atoi(limitStr); err == nil && l > 0 {
		limit = l
	}

	sessions := s.proxyServer.Sessions().GetAll(filter, limit)
	writeJSON(w, sessions)
}

func (s *Server) handleProxySessionDetail(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusNotFound, "session not found")
		return
	}

	id := r.URL.Query().Get("id")
	sess := s.proxyServer.Sessions().GetByID(id)
	if sess == nil {
		writeAPIError(w, http.StatusNotFound, "session not found")
		return
	}
	writeJSON(w, sess)
}

func (s *Server) handleProxySessionsClear(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.proxyServer != nil {
		s.proxyServer.Sessions().Clear()
	}
	writeJSON(w, map[string]interface{}{"ok": true})
}

func (s *Server) handleProxyReplay(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	var req proxy.ReplayRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}

	sess, err := s.proxyServer.Replay(r.Context(), req)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}

	Log.Add("proxy replay", fmt.Sprintf("%s %s -> %d (%dms)", sess.Method, sess.URL, sess.StatusCode, sess.DurationMs), nil, 0)
	writeJSON(w, sess)
}

func (s *Server) handleProxyRules(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	switch r.Method {
	case http.MethodGet:
		rules := s.proxyServer.Rules().GetAll()
		writeJSON(w, rules)

	case http.MethodPost:
		defer r.Body.Close()
		var rule proxy.MockRule
		if err := json.NewDecoder(r.Body).Decode(&rule); err != nil {
			writeAPIError(w, http.StatusBadRequest, err.Error())
			return
		}
		saved := s.proxyServer.Rules().Save(&rule)
		writeJSON(w, saved)

	case http.MethodDelete:
		id := r.URL.Query().Get("id")
		if id == "" {
			writeAPIError(w, http.StatusBadRequest, "id required")
			return
		}
		ok := s.proxyServer.Rules().Delete(id)
		writeJSON(w, map[string]interface{}{"ok": ok})

	default:
		writeAPIError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (s *Server) handleProxyRulesImport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	var raw json.RawMessage
	if err := json.NewDecoder(r.Body).Decode(&raw); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}

	var rules []*proxy.MockRule
	replace := false

	trimmed := strings.TrimSpace(string(raw))
	if strings.HasPrefix(trimmed, "[") {
		if err := json.Unmarshal(raw, &rules); err != nil {
			writeAPIError(w, http.StatusBadRequest, "invalid rules array: "+err.Error())
			return
		}
	} else {
		var payload struct {
			Rules   []*proxy.MockRule `json:"rules"`
			Replace bool              `json:"replace"`
		}
		if err := json.Unmarshal(raw, &payload); err != nil {
			writeAPIError(w, http.StatusBadRequest, "invalid import payload: "+err.Error())
			return
		}
		rules = payload.Rules
		replace = payload.Replace
	}

	updated := s.proxyServer.Rules().Import(rules, replace)
	Log.Add("proxy rules imported", fmt.Sprintf("imported=%d total=%d replace=%v", len(rules), len(updated), replace), nil, 0)
	writeJSON(w, map[string]interface{}{
		"imported": len(rules),
		"rules":    updated,
	})
}

func (s *Server) handleProxyPassthrough(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil || s.proxyServer.Passthrough() == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	store := s.proxyServer.Passthrough()
	var updated proxy.PassthroughSettings
	var err error
	switch r.Method {
	case http.MethodGet:
		writeJSON(w, store.Settings())
		return

	case http.MethodPost:
		defer r.Body.Close()
		var req struct {
			Host                    string   `json:"host"`
			Hosts                   []string `json:"hosts"`
			Merge                   bool     `json:"merge"`
			DecryptSelected         *bool    `json:"decryptSelected"`
			VerifyTargetCertificate *bool    `json:"verifyTargetCertificate"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeAPIError(w, http.StatusBadRequest, err.Error())
			return
		}
		switch {
		case req.VerifyTargetCertificate != nil && (req.DecryptSelected != nil || req.Hosts != nil || req.Host != ""):
			writeAPIError(w, http.StatusBadRequest, "change certificate verification separately")
			return
		case req.VerifyTargetCertificate != nil:
			updated, err = s.proxyServer.SetVerifyTargetCertificate(*req.VerifyTargetCertificate)
		case req.DecryptSelected != nil && (req.Hosts != nil || req.Host != ""):
			writeAPIError(w, http.StatusBadRequest, "change the mode separately from the host list")
			return
		case req.DecryptSelected != nil:
			updated, err = store.SetDecryptSelected(*req.DecryptSelected)
		case req.Hosts != nil && req.Merge:
			updated, err = store.Add(req.Hosts...)
		case req.Hosts != nil:
			updated, err = store.SetAll(req.Hosts)
		case strings.TrimSpace(req.Host) != "":
			updated, err = store.Add(req.Host)
		default:
			writeAPIError(w, http.StatusBadRequest, "host, hosts, decryptSelected or verifyTargetCertificate required")
			return
		}

	case http.MethodDelete:
		host := strings.TrimSpace(r.URL.Query().Get("host"))
		if host == "" {
			writeAPIError(w, http.StatusBadRequest, "host required")
			return
		}
		updated, err = store.Remove(host)

	default:
		writeAPIError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if err != nil {
		if errors.Is(err, proxy.ErrTargetVerificationProxyRunning) {
			writeAPIError(w, http.StatusConflict, err.Error())
			return
		}
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	Log.Add("proxy passthrough updated", fmt.Sprintf("count=%d decryptSelected=%t", len(updated.Hosts), updated.DecryptSelected), nil, 0)
	writeJSON(w, updated)
}

func (s *Server) handleProxyThrottle(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil || s.proxyServer.Throttle() == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	switch r.Method {
	case http.MethodGet:
		writeJSON(w, s.proxyServer.Throttle().Get())

	case http.MethodPost, http.MethodPut:
		defer r.Body.Close()
		var req proxy.ThrottleProfile
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			writeAPIError(w, http.StatusBadRequest, err.Error())
			return
		}
		saved := s.proxyServer.Throttle().Set(req)
		Log.Add("proxy throttle updated", fmt.Sprintf(
			"enabled=%v preset=%s delay=%d..%dms down=%dKB/s up=%dKB/s shared=%v drop=%d%%(%s) client=%s host=%s(%s)",
			saved.Enabled, saved.Preset, saved.MinDelayMs, saved.MaxDelayMs,
			saved.DownloadKbps, saved.UploadKbps, saved.SharedBandwidth, saved.DropRatePct, saved.DropMode,
			saved.TargetClientID, saved.HostPattern, saved.HostMode,
		), nil, 0)
		writeJSON(w, saved)

	default:
		writeAPIError(w, http.StatusMethodNotAllowed, "method not allowed")
	}
}

func (s *Server) handleProxyCACert(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil || s.proxyServer.CA() == nil {
		writeAPIError(w, http.StatusInternalServerError, "CA not initialized")
		return
	}

	format := r.URL.Query().Get("format")
	if format == "der" {
		w.Header().Set("Content-Type", "application/x-x509-ca-cert")
		w.Header().Set("Content-Disposition", `attachment; filename="adb_tool_ca.der"`)
		_, _ = w.Write(s.proxyServer.CA().GetCACertDER())
		return
	}

	w.Header().Set("Content-Type", "application/x-x509-ca-cert")
	w.Header().Set("Content-Disposition", `attachment; filename="adb_tool_ca.crt"`)
	_, _ = w.Write(s.proxyServer.CA().GetCACertPEM())
}

func (s *Server) handleProxyCAInfo(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	writeJSON(w, s.proxyServer.CAInfo())
}

func (s *Server) handleProxyCAList(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	writeJSON(w, s.proxyServer.ListCAs())
}

func (s *Server) handleProxyCAImport(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	var req struct {
		Name    string `json:"name"`
		CertPEM string `json:"certPem"`
		KeyPEM  string `json:"keyPem"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	if strings.TrimSpace(req.CertPEM) == "" {
		writeAPIError(w, http.StatusBadRequest, "certPem required")
		return
	}

	info, err := s.proxyServer.ImportCustomCA(req.Name, []byte(req.CertPEM), []byte(req.KeyPEM))
	if err != nil {
		Log.Add("proxy custom CA import error", err.Error(), err, 0)
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	Log.Add("proxy custom CA imported", fmt.Sprintf("id=%s name=%s cn=%s", info.ID, info.Name, info.CommonName), nil, 0)
	writeJSON(w, info)
}

func (s *Server) handleProxyCASelect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	var req struct {
		ID string `json:"id"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}

	info, err := s.proxyServer.SelectCA(req.ID)
	if err != nil {
		Log.Add("proxy CA select error", err.Error(), err, 0)
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	Log.Add("proxy CA switched", fmt.Sprintf("id=%s name=%s", info.ID, info.Name), nil, 0)
	writeJSON(w, info)
}

func (s *Server) handleProxyCARename(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	var req struct {
		ID   string `json:"id"`
		Name string `json:"name"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}

	info, err := s.proxyServer.RenameCA(req.ID, req.Name)
	if err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	Log.Add("proxy CA renamed", fmt.Sprintf("id=%s name=%s", info.ID, info.Name), nil, 0)
	writeJSON(w, info)
}

func (s *Server) handleProxyCADelete(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodDelete {
		writeAPIError(w, http.StatusMethodNotAllowed, "DELETE required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	id := strings.TrimSpace(r.URL.Query().Get("id"))
	if id == "" {
		writeAPIError(w, http.StatusBadRequest, "id required")
		return
	}
	if err := s.proxyServer.DeleteCA(id); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	Log.Add("proxy CA deleted", fmt.Sprintf("id=%s", id), nil, 0)
	writeJSON(w, map[string]interface{}{"ok": true})
}

func (s *Server) handleProxyCAReset(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}

	info, err := s.proxyServer.ResetDefaultCA()
	if err != nil {
		Log.Add("proxy CA reset error", err.Error(), err, 0)
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	Log.Add("proxy CA reset to default", fmt.Sprintf("cn=%s", info.CommonName), nil, 0)
	writeJSON(w, info)
}

func (s *Server) handleProxySystemStatus(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	writeJSON(w, s.proxyServer.GetSystemProxyStatus())
}

func (s *Server) handleProxyUpstream(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	switch r.Method {
	case http.MethodGet:
		writeJSON(w, s.proxyServer.Upstream().Get())
	case http.MethodPost, http.MethodPut:
		defer r.Body.Close()
		var cfg proxy.UpstreamConfig
		if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
			writeAPIError(w, http.StatusBadRequest, err.Error())
			return
		}
		saved, err := s.proxyServer.SetUpstream(cfg)
		if err != nil {
			statusCode := http.StatusInternalServerError
			if errors.Is(err, proxy.ErrInvalidUpstreamConfig) {
				statusCode = http.StatusBadRequest
			}
			writeAPIError(w, statusCode, err.Error())
			return
		}
		Log.Add(
			"proxy upstream updated",
			fmt.Sprintf("enabled=%v addr=%s bypassLocal=%v", saved.Enabled, saved.Address(), saved.BypassLocal),
			nil,
			0,
		)
		writeJSON(w, saved)
	default:
		writeAPIError(w, http.StatusMethodNotAllowed, "GET, POST or PUT required")
	}
}

func (s *Server) handleProxyUpstreamDetect(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeAPIError(w, http.StatusMethodNotAllowed, "GET required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	candidates := s.proxyServer.DetectUpstreamCandidates(r.Context())
	if candidates == nil {
		candidates = []proxy.UpstreamCandidate{}
	}
	writeJSON(w, map[string]interface{}{
		"candidates": candidates,
		"current":    s.proxyServer.Upstream().Get(),
	})
}

func (s *Server) handleProxyUpstreamTest(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	defer r.Body.Close()
	var cfg proxy.UpstreamConfig
	if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	res := s.proxyServer.TestUpstream(r.Context(), cfg)
	writeJSON(w, res)
}

func (s *Server) handleProxySystemEnable(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	defer r.Body.Close()
	var req struct {
		ChainUpstream bool `json:"chainUpstream"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)

	status, err := s.proxyServer.EnableSystemProxyWithOptions(req.ChainUpstream)
	if err != nil {
		Log.Add("system proxy enable error", err.Error(), err, 0)
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	Log.Add(
		"system proxy enabled",
		fmt.Sprintf("service=%s addr=%s:%d chainUpstream=%v", status.ServiceName, status.Host, status.Port, req.ChainUpstream),
		nil,
		0,
	)
	writeJSON(w, status)
}

func (s *Server) handleProxySystemDisable(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	status, err := s.proxyServer.DisableSystemProxy()
	if err != nil {
		Log.Add("system proxy disable error", err.Error(), err, 0)
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	Log.Add("system proxy disabled", fmt.Sprintf("service=%s", status.ServiceName), nil, 0)
	writeJSON(w, status)
}

func (s *Server) handleProxyCAInstallLocal(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	status, err := s.proxyServer.InstallLocalCA()
	if err != nil {
		Log.Add("local CA install error", err.Error(), err, 0)
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	Log.Add("local CA installed", fmt.Sprintf("trusted=%v", status.CATrusted), nil, 0)
	writeJSON(w, status)
}

func (s *Server) handleProxyCARemoveLocal(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "proxy engine not initialized")
		return
	}
	status, err := s.proxyServer.RemoveLocalCA()
	if err != nil {
		Log.Add("local CA remove error", err.Error(), err, 0)
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	Log.Add("local CA removed", fmt.Sprintf("trusted=%v", status.CATrusted), nil, 0)
	writeJSON(w, status)
}

func (s *Server) handleProxyWs(w http.ResponseWriter, r *http.Request) {
	if s.proxyServer == nil {
		http.Error(w, "proxy not initialized", http.StatusInternalServerError)
		return
	}

	conn, err := s.upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	defer conn.Close()

	ch := s.proxyServer.Sessions().Subscribe()
	defer s.proxyServer.Sessions().Unsubscribe(ch)

	done := make(chan struct{})
	go func() {
		defer close(done)
		for {
			if _, _, err := conn.ReadMessage(); err != nil {
				return
			}
		}
	}()

	for {
		select {
		case <-done:
			return
		case session, ok := <-ch:
			if !ok {
				return
			}
			if err := conn.WriteJSON(session); err != nil {
				return
			}
		}
	}
}

// Android ADB Proxy helper handlers

func writeAdbProxyPermissionError(w http.ResponseWriter, output string) bool {
	if !strings.Contains(output, "android.permission.WRITE_SECURE_SETTINGS") {
		return false
	}
	writeAPIErrorData(w, http.StatusForbidden, "Android denied permission to change the device proxy", map[string]string{
		"code": "adb_proxy_secure_settings_denied",
	})
	return true
}

func (s *Server) handleProxyAdbSet(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	var req struct {
		Serial     string `json:"serial"`
		DeviceName string `json:"deviceName"`
		Host       string `json:"host"`
		Port       int    `json:"port"`
		UseReverse bool   `json:"useReverse"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	req.Serial = strings.TrimSpace(req.Serial)
	req.DeviceName = strings.TrimSpace(req.DeviceName)
	req.Host = strings.TrimSpace(req.Host)
	if req.UseReverse && req.Host == "" {
		req.Host = "127.0.0.1"
	}
	if req.Serial == "" || req.Host == "" || req.Port <= 0 {
		writeAPIError(w, http.StatusBadRequest, "serial, host and port required")
		return
	}

	if req.UseReverse || req.Host == "127.0.0.1" {
		deviceTcpSpec := fmt.Sprintf("tcp:%d", req.Port)
		hostTcpSpec := deviceTcpSpec
		createdRelay := false
		if s.proxyServer != nil && s.proxyServer.IsRunning() {
			if relayPort, created, rErr := s.proxyServer.EnsureDeviceRelay(req.Serial, req.DeviceName); rErr == nil && relayPort > 0 {
				hostTcpSpec = fmt.Sprintf("tcp:%d", relayPort)
				createdRelay = created
			}
		}
		if out, err := s.adb.runRawContext(r.Context(), "-s", req.Serial, "reverse", deviceTcpSpec, hostTcpSpec); err != nil {
			if createdRelay && s.proxyServer != nil {
				s.proxyServer.ReleaseDeviceRelay(req.Serial)
			}
			writeAPIError(w, http.StatusInternalServerError, fmt.Sprintf("adb reverse error: %v (out: %s)", err, out))
			return
		}
		req.Host = "127.0.0.1"
	}

	proxyAddr := fmt.Sprintf("%s:%d", req.Host, req.Port)
	out, err := s.adb.runRawContext(r.Context(), "-s", req.Serial, "shell", "settings", "put", "global", "http_proxy", proxyAddr)
	if writeAdbProxyPermissionError(w, out) {
		return
	}
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, fmt.Sprintf("set proxy error: %v (out: %s)", err, out))
		return
	}
	Log.Add("adb proxy set", fmt.Sprintf("device=%s proxy=%s reverse=%v", req.Serial, proxyAddr, req.UseReverse || req.Host == "127.0.0.1"), nil, 0)
	writeJSON(w, map[string]interface{}{"ok": true, "proxy": proxyAddr})
}

func (s *Server) handleProxyAdbClear(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	var req struct {
		Serial string `json:"serial"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	req.Serial = strings.TrimSpace(req.Serial)
	if req.Serial == "" {
		writeAPIError(w, http.StatusBadRequest, "serial required")
		return
	}

	out, _ := s.adb.runRawContext(r.Context(), "-s", req.Serial, "shell", "settings", "put", "global", "http_proxy", ":0")
	if writeAdbProxyPermissionError(w, out) {
		return
	}
	_, _ = s.adb.runRawContext(r.Context(), "-s", req.Serial, "shell", "settings", "delete", "global", "http_proxy")
	_, _ = s.adb.runRawContext(r.Context(), "-s", req.Serial, "shell", "settings", "delete", "global", "global_http_proxy_host")
	_, _ = s.adb.runRawContext(r.Context(), "-s", req.Serial, "shell", "settings", "delete", "global", "global_http_proxy_port")
	if s.proxyServer != nil {
		s.proxyServer.ReleaseDeviceRelay(req.Serial)
		if s.proxyServer.Port() > 0 {
			_, _ = s.adb.runRawContext(r.Context(), "-s", req.Serial, "reverse", "--remove", fmt.Sprintf("tcp:%d", s.proxyServer.Port()))
		}
	}

	Log.Add("adb proxy cleared", fmt.Sprintf("device=%s", req.Serial), nil, 0)
	writeJSON(w, map[string]interface{}{"ok": true})
}

func (s *Server) handleProxyAdbStatus(w http.ResponseWriter, r *http.Request) {
	serial := strings.TrimSpace(r.URL.Query().Get("serial"))
	if serial == "" {
		writeAPIError(w, http.StatusBadRequest, "serial required")
		return
	}

	out, err := s.adb.runRawContext(r.Context(), "-s", serial, "shell", "settings", "get", "global", "http_proxy")
	if err != nil {
		writeAPIError(w, http.StatusInternalServerError, err.Error())
		return
	}
	proxyVal := strings.TrimSpace(out)
	if proxyVal == "null" || proxyVal == ":0" {
		proxyVal = ""
	}
	writeJSON(w, map[string]interface{}{"proxy": proxyVal})
}

func (s *Server) handleProxyAdbRestartForeground(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	var req struct {
		Serial      string `json:"serial"`
		PackageName string `json:"packageName"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	req.Serial = strings.TrimSpace(req.Serial)
	req.PackageName = strings.TrimSpace(req.PackageName)
	if req.Serial == "" {
		writeAPIError(w, http.StatusBadRequest, "serial required")
		return
	}
	if strings.HasPrefix(req.Serial, "ios:") {
		writeAPIError(w, http.StatusBadRequest, "restarting foreground app is only supported for Android devices")
		return
	}

	pkg, component, err := s.adb.RestartForegroundApp(r.Context(), req.Serial, req.PackageName)
	if err != nil {
		Log.Add("adb restart foreground app error", fmt.Sprintf("device=%s err=%v", req.Serial, err), err, 0)
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	Log.Add("adb restart foreground app", fmt.Sprintf("device=%s pkg=%s comp=%s", req.Serial, pkg, component), nil, 0)
	writeJSON(w, map[string]interface{}{
		"ok":          true,
		"packageName": pkg,
		"component":   component,
	})
}

func (s *Server) handleProxyAdbCAStatus(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		writeAPIError(w, http.StatusMethodNotAllowed, "GET required")
		return
	}
	serial := strings.TrimSpace(r.URL.Query().Get("serial"))
	if serial == "" {
		writeAPIError(w, http.StatusBadRequest, "serial required")
		return
	}
	if strings.HasPrefix(serial, "ios:") {
		writeAPIError(w, http.StatusBadRequest, "ADB CA status check is only supported for Android devices")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "CA not initialized")
		return
	}
	ca := s.proxyServer.CA()
	if ca == nil {
		writeAPIError(w, http.StatusInternalServerError, "CA not initialized")
		return
	}
	status := s.adb.CheckDeviceCAStatus(r.Context(), serial, ca.SubjectHashOld(), ca.SHA256Hex())
	writeJSON(w, status)
}

func (s *Server) handleProxyAdbCAPush(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAPIError(w, http.StatusMethodNotAllowed, "POST required")
		return
	}
	defer r.Body.Close()

	var req struct {
		Serial       string `json:"serial"`
		OpenSettings *bool  `json:"openSettings"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeAPIError(w, http.StatusBadRequest, err.Error())
		return
	}
	req.Serial = strings.TrimSpace(req.Serial)
	if req.Serial == "" {
		writeAPIError(w, http.StatusBadRequest, "serial required")
		return
	}
	if strings.HasPrefix(req.Serial, "ios:") {
		writeAPIError(w, http.StatusBadRequest, "ADB CA push is only supported for Android devices")
		return
	}
	if s.proxyServer == nil {
		writeAPIError(w, http.StatusInternalServerError, "CA not initialized")
		return
	}
	ca := s.proxyServer.CA()
	if ca == nil {
		writeAPIError(w, http.StatusInternalServerError, "CA not initialized")
		return
	}

	openSettings := true
	if req.OpenSettings != nil {
		openSettings = *req.OpenSettings
	}
	res, err := s.adb.PushAndOpenCAInstaller(
		r.Context(),
		req.Serial,
		ca.GetCACertPEM(),
		ca.SubjectHashOld(),
		ca.SHA256Hex(),
		openSettings,
	)
	if err != nil {
		Log.Add("adb push CA error", fmt.Sprintf("device=%s err=%v", req.Serial, err), err, 0)
		status := http.StatusInternalServerError
		if errors.Is(err, errUnsupportedCAPushUser) {
			status = http.StatusConflict
		}
		writeAPIError(w, status, err.Error())
		return
	}
	Log.Add(
		"adb CA pushed",
		fmt.Sprintf("device=%s path=%s settingsOpened=%v action=%s caLocation=%s",
			req.Serial, res.RemotePath, res.SettingsOpened, res.OpenedAction, res.CAStatus.Location),
		nil,
		0,
	)
	writeJSON(w, res)
}
