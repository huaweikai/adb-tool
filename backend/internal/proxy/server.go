package proxy

import (
	"bytes"
	"context"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	mitmcert "github.com/lqqyt2423/go-mitmproxy/cert"
	mitmproxy "github.com/lqqyt2423/go-mitmproxy/proxy"
	log "github.com/sirupsen/logrus"
)

func init() {
	// Keep proxy logs quiet by default; errors and warnings only
	log.SetLevel(log.WarnLevel)
}

// Server wraps go-mitmproxy for cross-platform HTTP/HTTPS capture and mocking.
type Server struct {
	caRootPath       string
	ruleStore        *RuleStore
	passthroughStore *PassthroughStore
	throttleStore    *ThrottleStore
	upstreamStore    *UpstreamStore
	upstreamBridge   *UpstreamBridge
	upstreamRootCAs  *x509.CertPool // optional root CA pool for HTTPS upstream proxies (nil = system roots; used in tests)
	sysProxy         *SystemProxyManager
	relayMgr         *DeviceRelayManager
	sessionBuf       *SessionStore
	port             int32
	mitmProxy        *mitmproxy.Proxy
	ca               *CA
	running          int32
	errLogger        func(msg string, err error)
	errLogMu         sync.RWMutex
	mu               sync.Mutex
}

// SetErrorLogger configures an optional callback for runtime proxy errors.
func (s *Server) SetErrorLogger(fn func(msg string, err error)) {
	s.errLogMu.Lock()
	defer s.errLogMu.Unlock()
	s.errLogger = fn
}

func (s *Server) logErr(msg string, err error) {
	s.errLogMu.RLock()
	fn := s.errLogger
	s.errLogMu.RUnlock()
	if fn != nil {
		fn(msg, err)
	}
}

// Config holds initialization parameters for the proxy server.
type Config struct {
	Port       int
	StorageDir string
	MaxHistory int
}

// NewServer initializes a new MITM proxy server backed by go-mitmproxy.
func NewServer(cfg Config) (*Server, error) {
	if cfg.Port <= 0 {
		cfg.Port = 8899
	}
	caDir := cfg.StorageDir
	if caDir == "" {
		home, err := os.UserHomeDir()
		if err != nil {
			caDir = filepath.Join(os.TempDir(), "adb_tool_ca")
		} else {
			caDir = filepath.Join(home, ".adb-tool", "ca")
		}
	}
	_ = os.MkdirAll(caDir, 0700)

	ruleStore := NewRuleStore(cfg.StorageDir)
	passthroughStore := NewPassthroughStore(cfg.StorageDir)
	throttleStore := NewThrottleStore(cfg.StorageDir)
	upstreamStore := NewUpstreamStore(cfg.StorageDir)
	sysProxy := NewSystemProxyManager(cfg.StorageDir)
	relayMgr := NewDeviceRelayManager()
	sessionBuf := NewSessionStore(cfg.MaxHistory)

	// Clear any stale auto-chained upstream left behind if the previous process
	// exited without an active system proxy backup.
	if upstreamStore.Get().AutoChained && !sysProxy.HasBackup() {
		_, _ = upstreamStore.RevertAutoChain()
	}

	srv := &Server{
		caRootPath:       caDir,
		ruleStore:        ruleStore,
		passthroughStore: passthroughStore,
		throttleStore:    throttleStore,
		upstreamStore:    upstreamStore,
		sysProxy:         sysProxy,
		relayMgr:         relayMgr,
		sessionBuf:       sessionBuf,
		port:             int32(cfg.Port),
	}
	srv.initCAStore()
	return srv, nil
}

func (s *Server) defaultCADir() string {
	return filepath.Join(s.caRootPath, "default")
}

func (s *Server) customCADir(id string) string {
	return filepath.Join(s.caRootPath, "cas", id)
}

func (s *Server) registryPath() string {
	return filepath.Join(s.caRootPath, "ca_registry.json")
}

func (s *Server) initCAStore() {
	s.mu.Lock()
	defer s.mu.Unlock()

	_ = os.MkdirAll(s.defaultCADir(), 0700)
	_ = os.MkdirAll(filepath.Join(s.caRootPath, "cas"), 0700)

	reg := loadCARegistry(s.registryPath())

	// Migrate legacy single-file CA layout if present.
	legacyCA := filepath.Join(s.caRootPath, "mitmproxy-ca.pem")
	legacyMarker := filepath.Join(s.caRootPath, "custom-ca.marker")
	defaultCAFile := filepath.Join(s.defaultCADir(), "mitmproxy-ca.pem")
	if _, err := os.Stat(legacyCA); err == nil {
		if _, markerErr := os.Stat(legacyMarker); markerErr == nil && len(reg.Entries) == 0 {
			id := newCAID()
			destDir := s.customCADir(id)
			_ = os.MkdirAll(destDir, 0700)
			if data, rerr := os.ReadFile(legacyCA); rerr == nil {
				_ = os.WriteFile(filepath.Join(destDir, "mitmproxy-ca.pem"), data, 0600)
				name := "Custom CA"
				if loaded, lerr := loadCertFromCADir(destDir); lerr == nil && loaded.rootCert != nil && loaded.rootCert.Subject.CommonName != "" {
					name = loaded.rootCert.Subject.CommonName
				}
				reg.Entries = append(reg.Entries, caRegistryEntry{
					ID:        id,
					Name:      name,
					CreatedAt: time.Now().UnixMilli(),
				})
				reg.ActiveID = id
				_ = saveCARegistry(s.registryPath(), reg)
			}
			_ = os.Remove(legacyMarker)
			_ = os.Remove(legacyCA)
		} else if _, defErr := os.Stat(defaultCAFile); os.IsNotExist(defErr) {
			if data, rerr := os.ReadFile(legacyCA); rerr == nil {
				_ = os.WriteFile(defaultCAFile, data, 0600)
			}
		}
	}

	// Ensure default CA always exists.
	if _, err := mitmcert.NewSelfSignCA(s.defaultCADir()); err != nil {
		s.logErr("init default CA failed", err)
	}

	// Load active CA.
	activeDir := s.activeCADirLocked()
	if loaded, err := loadCertFromCADir(activeDir); err == nil {
		s.ca = loaded
	} else if loadedDef, err2 := loadCertFromCADir(s.defaultCADir()); err2 == nil {
		s.ca = loadedDef
		reg.ActiveID = DefaultCAID
		_ = saveCARegistry(s.registryPath(), reg)
	}
}

func (s *Server) activeCADirLocked() string {
	reg := loadCARegistry(s.registryPath())
	if reg.ActiveID != "" && reg.ActiveID != DefaultCAID {
		dir := s.customCADir(reg.ActiveID)
		if _, err := os.Stat(filepath.Join(dir, "mitmproxy-ca.pem")); err == nil {
			return dir
		}
	}
	return s.defaultCADir()
}

// CA returns the CA wrapper instance.
func (s *Server) CA() *CA {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.ca
}

// ListCAs returns all available CAs (default + imported custom CAs).
func (s *Server) ListCAs() []*CAInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.listCAsLocked()
}

func (s *Server) listCAsLocked() []*CAInfo {
	reg := loadCARegistry(s.registryPath())
	result := make([]*CAInfo, 0, len(reg.Entries)+1)

	defCA, _ := loadCertFromCADir(s.defaultCADir())
	result = append(result, defCA.InfoWithMeta(
		DefaultCAID,
		"Default CA",
		false,
		reg.ActiveID == "" || reg.ActiveID == DefaultCAID,
		0,
	))

	for _, entry := range reg.Entries {
		ca, err := loadCertFromCADir(s.customCADir(entry.ID))
		if err != nil {
			continue
		}
		result = append(result, ca.InfoWithMeta(
			entry.ID,
			entry.Name,
			true,
			reg.ActiveID == entry.ID,
			entry.CreatedAt,
		))
	}
	return result
}

// CAInfo returns metadata for the currently active CA certificate.
func (s *Server) CAInfo() *CAInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, item := range s.listCAsLocked() {
		if item.Active {
			return item
		}
	}
	if s.ca != nil {
		return s.ca.Info(false)
	}
	return &CAInfo{ID: DefaultCAID, Name: "Default CA", IsDefault: true, Active: true}
}

// ImportCustomCA validates and stores a new custom CA certificate + RSA private key,
// activates it, and hot-restarts the proxy listener if it is currently running.
func (s *Server) ImportCustomCA(name string, certPEM, keyPEM []byte) (*CAInfo, error) {
	normKey, normCert, parsedCert, err := parseCustomCA(certPEM, keyPEM)
	if err != nil {
		return nil, err
	}
	name = strings.TrimSpace(name)
	if name == "" {
		if parsedCert.Subject.CommonName != "" {
			name = parsedCert.Subject.CommonName
		} else {
			name = "Custom CA"
		}
	}

	s.mu.Lock()
	wasRunning := atomic.LoadInt32(&s.running) == 1
	activePort := int(atomic.LoadInt32(&s.port))
	if wasRunning {
		_ = s.stopLocked()
	}

	id := newCAID()
	destDir := s.customCADir(id)
	if err := os.MkdirAll(destDir, 0700); err != nil {
		s.mu.Unlock()
		return nil, fmt.Errorf("create custom ca dir: %w", err)
	}

	combined := append(append([]byte{}, normKey...), normCert...)
	if err := os.WriteFile(filepath.Join(destDir, "mitmproxy-ca.pem"), combined, 0600); err != nil {
		s.mu.Unlock()
		return nil, fmt.Errorf("write custom ca file: %w", err)
	}
	_ = os.WriteFile(filepath.Join(destDir, "mitmproxy-ca-cert.pem"), normCert, 0644)
	_ = os.WriteFile(filepath.Join(destDir, "mitmproxy-ca-cert.cer"), normCert, 0644)

	now := time.Now().UnixMilli()
	reg := loadCARegistry(s.registryPath())
	reg.Entries = append(reg.Entries, caRegistryEntry{
		ID:        id,
		Name:      name,
		CreatedAt: now,
	})
	reg.ActiveID = id
	if err := saveCARegistry(s.registryPath(), reg); err != nil {
		s.mu.Unlock()
		return nil, fmt.Errorf("save ca registry: %w", err)
	}

	s.ca = NewCAFromCert(parsedCert)
	info := s.ca.InfoWithMeta(id, name, true, true, now)
	s.mu.Unlock()

	if wasRunning {
		if err := s.Start(activePort); err != nil {
			return info, fmt.Errorf("custom CA imported, but failed to restart proxy on :%d: %w", activePort, err)
		}
	}
	return info, nil
}

// SelectCA switches the active root CA by ID ("default" or a custom CA ID),
// hot-restarting the proxy listener if it is currently running.
func (s *Server) SelectCA(id string) (*CAInfo, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return nil, fmt.Errorf("ca id required")
	}

	s.mu.Lock()
	reg := loadCARegistry(s.registryPath())

	var targetDir string
	var entryName string
	var createdAt int64
	isCustom := id != DefaultCAID

	if !isCustom {
		targetDir = s.defaultCADir()
		entryName = "Default CA"
	} else {
		found := false
		for _, e := range reg.Entries {
			if e.ID == id {
				found = true
				entryName = e.Name
				createdAt = e.CreatedAt
				break
			}
		}
		if !found {
			s.mu.Unlock()
			return nil, fmt.Errorf("CA %q not found", id)
		}
		targetDir = s.customCADir(id)
	}

	loaded, err := loadCertFromCADir(targetDir)
	if err != nil {
		s.mu.Unlock()
		return nil, fmt.Errorf("load CA %q: %w", id, err)
	}

	wasRunning := atomic.LoadInt32(&s.running) == 1
	activePort := int(atomic.LoadInt32(&s.port))
	if wasRunning {
		_ = s.stopLocked()
	}

	reg.ActiveID = id
	if err := saveCARegistry(s.registryPath(), reg); err != nil {
		s.mu.Unlock()
		return nil, fmt.Errorf("save ca registry: %w", err)
	}

	s.ca = loaded
	info := loaded.InfoWithMeta(id, entryName, isCustom, true, createdAt)
	s.mu.Unlock()

	if wasRunning {
		if err := s.Start(activePort); err != nil {
			return info, fmt.Errorf("CA switched, but failed to restart proxy on :%d: %w", activePort, err)
		}
	}
	return info, nil
}

// RenameCA updates the display name of a custom CA.
func (s *Server) RenameCA(id, name string) (*CAInfo, error) {
	id = strings.TrimSpace(id)
	name = strings.TrimSpace(name)
	if id == "" || name == "" {
		return nil, fmt.Errorf("id and name required")
	}
	if id == DefaultCAID {
		return nil, fmt.Errorf("cannot rename default CA")
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	reg := loadCARegistry(s.registryPath())
	idx := -1
	for i, e := range reg.Entries {
		if e.ID == id {
			idx = i
			break
		}
	}
	if idx < 0 {
		return nil, fmt.Errorf("CA %q not found", id)
	}

	reg.Entries[idx].Name = name
	if err := saveCARegistry(s.registryPath(), reg); err != nil {
		return nil, fmt.Errorf("save ca registry: %w", err)
	}

	loaded, _ := loadCertFromCADir(s.customCADir(id))
	return loaded.InfoWithMeta(id, name, true, reg.ActiveID == id, reg.Entries[idx].CreatedAt), nil
}

// DeleteCA removes a custom CA by ID. If it was active, automatically falls back to the default CA.
func (s *Server) DeleteCA(id string) error {
	id = strings.TrimSpace(id)
	if id == "" {
		return fmt.Errorf("id required")
	}
	if id == DefaultCAID {
		return fmt.Errorf("cannot delete default CA")
	}

	s.mu.Lock()
	reg := loadCARegistry(s.registryPath())
	idx := -1
	for i, e := range reg.Entries {
		if e.ID == id {
			idx = i
			break
		}
	}
	if idx < 0 {
		s.mu.Unlock()
		return fmt.Errorf("CA %q not found", id)
	}

	wasActive := reg.ActiveID == id
	wasRunning := atomic.LoadInt32(&s.running) == 1
	activePort := int(atomic.LoadInt32(&s.port))
	if wasActive && wasRunning {
		_ = s.stopLocked()
	}

	reg.Entries = append(reg.Entries[:idx], reg.Entries[idx+1:]...)
	if wasActive {
		reg.ActiveID = DefaultCAID
	}
	if err := saveCARegistry(s.registryPath(), reg); err != nil {
		s.mu.Unlock()
		return fmt.Errorf("save ca registry: %w", err)
	}
	_ = os.RemoveAll(s.customCADir(id))

	if wasActive {
		if defCA, err := loadCertFromCADir(s.defaultCADir()); err == nil {
			s.ca = defCA
		}
	}
	s.mu.Unlock()

	if wasActive && wasRunning {
		return s.Start(activePort)
	}
	return nil
}

// ResetDefaultCA switches the active CA back to the built-in default CA.
func (s *Server) ResetDefaultCA() (*CAInfo, error) {
	return s.SelectCA(DefaultCAID)
}

// Rules returns the RuleStore instance.
func (s *Server) Rules() *RuleStore {
	return s.ruleStore
}

// Passthrough returns the SSL passthrough allowlist store.
func (s *Server) Passthrough() *PassthroughStore {
	return s.passthroughStore
}

// Throttle returns the global weak-network throttle store.
func (s *Server) Throttle() *ThrottleStore {
	return s.throttleStore
}

// Upstream returns the external upstream proxy configuration store.
func (s *Server) Upstream() *UpstreamStore {
	return s.upstreamStore
}

// SetUpstream validates and updates the live upstream proxy configuration (hot-applied without restart).
func (s *Server) SetUpstream(cfg UpstreamConfig) (UpstreamConfig, error) {
	if s.upstreamStore == nil {
		return defaultUpstreamConfig(), fmt.Errorf("upstream store not initialized")
	}
	return s.upstreamStore.Set(cfg, s.Port(), GetLocalIPs())
}

// DetectUpstreamCandidates probes OS system proxy (or backup), env vars, and common local proxy ports.
func (s *Server) DetectUpstreamCandidates(ctx context.Context) []UpstreamCandidate {
	port := s.Port()
	var sysCands []UpstreamCandidate
	if s.sysProxy != nil {
		orig, _ := s.sysProxy.DetectOriginalProxies(port)
		sysCands = orig.Candidates
	}
	return DetectUpstreamCandidates(ctx, port, GetLocalIPs(), sysCands, true)
}

// TestUpstream validates and checks reachability (including TLS verification for https://)
// of the given upstream proxy config.
func (s *Server) TestUpstream(ctx context.Context, cfg UpstreamConfig) UpstreamTestResult {
	return testUpstreamConnectivityWithRoots(ctx, cfg, s.Port(), GetLocalIPs(), s.upstreamRootCAs)
}

// Sessions returns the SessionStore instance.
func (s *Server) Sessions() *SessionStore {
	return s.sessionBuf
}

// IsRunning reports whether the proxy is currently listening.
func (s *Server) IsRunning() bool {
	return atomic.LoadInt32(&s.running) == 1
}

// Port returns the active listening port.
func (s *Server) Port() int {
	return int(atomic.LoadInt32(&s.port))
}

var ErrTargetVerificationProxyRunning = errors.New("stop the proxy before changing target certificate verification")

// SetVerifyTargetCertificate saves the policy used at the next proxy start.
func (s *Server) SetVerifyTargetCertificate(enabled bool) (PassthroughSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.IsRunning() {
		return PassthroughSettings{}, ErrTargetVerificationProxyRunning
	}
	return s.passthroughStore.setVerifyTargetCertificate(enabled)
}

const proxyStreamLargeBodiesBytes int64 = 1024 * 1024 * 5

// Start begins listening on the given port.
func (s *Server) Start(port int) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	if atomic.LoadInt32(&s.running) == 1 {
		if int(atomic.LoadInt32(&s.port)) == port {
			return nil
		}
		_ = s.stopLocked()
	}

	addr := fmt.Sprintf(":%d", port)
	probeLn, err := net.Listen("tcp", addr)
	if err != nil {
		return fmt.Errorf("listen on port %d failed: %w", port, err)
	}
	_ = probeLn.Close()

	opts := &mitmproxy.Options{
		Addr:              addr,
		SslInsecure:       !s.passthroughStore.VerifyTargetCertificate(),
		CaRootPath:        s.activeCADirLocked(),
		StreamLargeBodies: proxyStreamLargeBodiesBytes,
	}

	p, err := mitmproxy.NewProxy(opts)
	if err != nil {
		return fmt.Errorf("create mitm proxy: %w", err)
	}

	bridge := newUpstreamBridge(s.upstreamRootCAs)
	addon := &proxyAddon{server: s}
	p.AddAddon(addon)
	p.SetUpstreamProxy(s.upstreamStore.ProxyFuncWithBridge(s.Port, GetLocalIPs, bridge))
	p.SetShouldInterceptRule(func(req *http.Request) bool {
		if req == nil || s.passthroughStore == nil {
			return true
		}
		host := req.Host
		if host == "" && req.URL != nil {
			host = req.URL.Host
		}
		return !s.passthroughStore.ShouldPassthrough(host)
	})

	cert := p.GetCertificate()
	s.ca = NewCAFromCert(&cert)
	s.mitmProxy = p
	s.upstreamBridge = bridge
	atomic.StoreInt32(&s.port, int32(port))
	if s.relayMgr != nil {
		s.relayMgr.UpdateTargetPort(port)
	}
	atomic.StoreInt32(&s.running, 1)

	startErrCh := make(chan error, 1)
	go func() {
		err := p.Start()
		if err != nil && !strings.Contains(err.Error(), "Server closed") && !strings.Contains(err.Error(), "use of closed network connection") {
			s.logErr("proxy server exited with error", err)
			select {
			case startErrCh <- err:
			default:
			}
		}
		s.mu.Lock()
		if s.mitmProxy == p {
			atomic.StoreInt32(&s.running, 0)
			s.mitmProxy = nil
			if s.upstreamBridge == bridge {
				_ = bridge.Close()
				s.upstreamBridge = nil
			}
		}
		s.mu.Unlock()
	}()

	select {
	case err := <-startErrCh:
		atomic.StoreInt32(&s.running, 0)
		s.mitmProxy = nil
		if s.upstreamBridge == bridge {
			_ = bridge.Close()
			s.upstreamBridge = nil
		}
		return fmt.Errorf("start mitm proxy on :%d: %w", port, err)
	case <-time.After(80 * time.Millisecond):
		return nil
	}
}

// Stop terminates the proxy listener and restores the desktop system proxy if managed by this tool.
func (s *Server) Stop() error {
	s.mu.Lock()
	port := int(atomic.LoadInt32(&s.port))
	err := s.stopLocked()
	s.mu.Unlock()

	var sysDisableErr error
	if s.sysProxy != nil && s.sysProxy.HasBackup() {
		if dErr := s.sysProxy.Disable(port); dErr != nil {
			sysDisableErr = dErr
			s.logErr("auto-restore system proxy on stop failed", dErr)
		}
	}
	if sysDisableErr == nil && s.upstreamStore != nil {
		if _, rErr := s.upstreamStore.RevertAutoChain(); rErr != nil {
			s.logErr("revert auto-chained upstream on stop failed", rErr)
		}
	}
	return err
}

// Close stops the proxy server, restores system proxy, and closes all per-device relay listeners.
func (s *Server) Close() error {
	err := s.Stop()
	if s.relayMgr != nil {
		s.relayMgr.CloseAll()
	}
	return err
}

// EnsureDeviceRelay allocates a per-device loopback relay port pointing at the running proxy.
// The boolean indicates whether a new relay listener was allocated by this call.
func (s *Server) EnsureDeviceRelay(serial, displayName string) (int, bool, error) {
	if s.relayMgr == nil {
		return 0, false, fmt.Errorf("device relay manager not initialized")
	}
	port := s.Port()
	if port <= 0 {
		return 0, false, fmt.Errorf("proxy server is not running")
	}
	return s.relayMgr.EnsureRelay(serial, displayName, port)
}

// ReleaseDeviceRelay stops the dedicated loopback relay listener for [serial].
func (s *Server) ReleaseDeviceRelay(serial string) {
	if s.relayMgr != nil {
		s.relayMgr.Release(serial)
	}
}

func (s *Server) stopLocked() error {
	if s.upstreamBridge != nil {
		_ = s.upstreamBridge.Close()
		s.upstreamBridge = nil
	}
	if atomic.LoadInt32(&s.running) == 0 || s.mitmProxy == nil {
		return nil
	}
	err := s.mitmProxy.Close()
	atomic.StoreInt32(&s.running, 0)
	s.mitmProxy = nil
	return err
}

// proxyAddon is the event hook plugin for go-mitmproxy.
type proxyAddon struct {
	mitmproxy.BaseAddon
	server          *Server
	headerThrottled sync.Map // map[uuid.UUID]struct{} for flows whose delay/drop already ran in Requestheaders
}

func (a *proxyAddon) markHeaderThrottled(f *mitmproxy.Flow) {
	if f != nil {
		a.headerThrottled.Store(f.Id, struct{}{})
	}
}

func (a *proxyAddon) consumeHeaderThrottled(f *mitmproxy.Flow) bool {
	if f == nil {
		return false
	}
	_, loaded := a.headerThrottled.LoadAndDelete(f.Id)
	return loaded
}

func (a *proxyAddon) clearHeaderThrottled(f *mitmproxy.Flow) {
	if f != nil {
		a.headerThrottled.Delete(f.Id)
	}
}

// AccessProxyServer intercepts direct requests made to the proxy's IP:port (e.g. from browser).
func (a *proxyAddon) AccessProxyServer(req *http.Request, res http.ResponseWriter) {
	path := req.URL.Path
	if path == "/ca.crt" || path == "/cert/pem" {
		res.Header().Set("Content-Type", "application/x-x509-ca-cert")
		res.Header().Set("Content-Disposition", `attachment; filename="adb_tool_ca.crt"`)
		if a.server.CA() != nil {
			_, _ = res.Write(a.server.CA().GetCACertPEM())
		}
		return
	}
	if path == "/ca.der" || path == "/cert/der" {
		res.Header().Set("Content-Type", "application/x-x509-ca-cert")
		res.Header().Set("Content-Disposition", `attachment; filename="adb_tool_ca.der"`)
		if a.server.CA() != nil {
			_, _ = res.Write(a.server.CA().GetCACertDER())
		}
		return
	}

	// Render landing page HTML for mobile browser configuration
	res.Header().Set("Content-Type", "text/html; charset=utf-8")
	_, _ = res.Write([]byte(renderLandingHTML(a.server.Port())))
}

func extractHost(f *mitmproxy.Flow) string {
	host := f.Request.URL.Hostname()
	if host == "" {
		host = strings.Split(f.Request.URL.Host, ":")[0]
	}
	if host == "" {
		host = strings.Split(f.Request.Header.Get("Host"), ":")[0]
	}
	return strings.ToLower(strings.TrimSpace(host))
}

func isWebSocketUpgrade(f *mitmproxy.Flow) bool {
	if f == nil || f.Request == nil || f.Request.Header == nil {
		return false
	}
	return strings.Contains(strings.ToLower(f.Request.Header.Get("Connection")), "upgrade") &&
		strings.EqualFold(strings.TrimSpace(f.Request.Header.Get("Upgrade")), "websocket")
}

// Requestheaders intercepts headers before request body is read.
func (a *proxyAddon) Requestheaders(f *mitmproxy.Flow) {
	host := extractHost(f)
	// Magic domains for mobile cert install: mitm.it and adb.tool
	if host == "mitm.it" || host == "adb.tool" {
		f.Response = a.handleMitmLanding(f)
		return
	}
	// Large uploads (>= StreamLargeBodies), unknown-length chunked uploads
	// (ContentLength < 0, which may exceed StreamLargeBodies and skip Addon.Request()),
	// and WebSocket upgrade handshakes must execute per-URL fault/mock rules and
	// weak-network drop/delay BEFORE go-mitmproxy dials the upstream server.
	raw := f.Request.Raw()
	isLargeOrChunked := raw != nil && (raw.ContentLength >= proxyStreamLargeBodiesBytes || raw.ContentLength < 0)
	earlyIntercept := isWebSocketUpgrade(f) || isLargeOrChunked
	if earlyIntercept {
		if a.applyRequestBlockingRule(f) {
			return
		}
	}
	// When upstream proxy chaining is active (or has been toggled live), use go-mitmproxy's
	// pooled upstream client so switching between direct and upstream proxy takes effect
	// immediately instead of reusing a previously pinned ServerConn.
	if a.server != nil && a.server.upstreamStore != nil && a.server.upstreamStore.ShouldUseSeparateClient() {
		f.UseSeparateClient = true
	}
	// When global weak-network throttling is active, use go-mitmproxy's pooled
	// upstream client so upstream idle timeouts or transient disconnects during
	// long delays automatically redial instead of failing on a closed pinned ServerConn.
	if tp, abortCh, clientID, ok := a.matchThrottle(f); ok {
		f.UseSeparateClient = true
		if earlyIntercept {
			a.applyThrottleRequest(f, tp, abortCh, clientID, false)
			// WebSocket/WSS upgrade handshakes never invoke Addon.Request() or
			// StreamRequestModifier(), so only mark non-WS flows to avoid leaking entries.
			if f.Response == nil && !isWebSocketUpgrade(f) {
				a.markHeaderThrottled(f)
			}
		}
	}
}

func clampDelayMs(ms int) int {
	if ms <= 0 {
		return 0
	}
	if ms > 120000 {
		return 120000
	}
	return ms
}

func applyArtificialDelay(ms int) {
	if clamped := clampDelayMs(ms); clamped > 0 {
		time.Sleep(time.Duration(clamped) * time.Millisecond)
	}
}

func flowContext(f *mitmproxy.Flow) context.Context {
	if f != nil && f.Request != nil && f.Request.Raw() != nil {
		return f.Request.Raw().Context()
	}
	return context.Background()
}

func (a *proxyAddon) matchThrottle(f *mitmproxy.Flow) (ThrottleProfile, <-chan struct{}, string, bool) {
	if a.server == nil || a.server.throttleStore == nil || f == nil || f.Request == nil {
		return ThrottleProfile{}, nil, "", false
	}
	if f.Request.Method == http.MethodConnect {
		return ThrottleProfile{}, nil, "", false
	}
	tp, abortCh := a.server.throttleStore.GetWithSignal()
	if !tp.Enabled || !tp.HasEffect() {
		return ThrottleProfile{}, nil, "", false
	}
	clientIP := ""
	if f.ConnContext != nil && f.ConnContext.ClientConn != nil && f.ConnContext.ClientConn.Conn != nil {
		clientIP = f.ConnContext.ClientConn.Conn.RemoteAddr().String()
	}
	clientID, _ := ClassifyClientOrigin(clientIP, a.server.relayMgr)
	if !tp.Matches(clientID, extractHost(f)) {
		return ThrottleProfile{}, nil, "", false
	}
	return tp, abortCh, clientID, true
}

func (a *proxyAddon) applyRequestBlockingRule(f *mitmproxy.Flow) bool {
	if a.server == nil || a.server.ruleStore == nil || f == nil || f.Request == nil || f.Request.URL == nil {
		return false
	}
	fullURL := f.Request.URL.String()

	// Check request-blocking fault rules ("drop" or "timeout") first.
	for _, faultRule := range a.server.ruleStore.MatchAllByActions(f.Request.Method, fullURL, "fault") {
		ft := strings.ToLower(strings.TrimSpace(faultRule.FaultType))
		if ft != "drop" && ft != "timeout" {
			continue
		}
		applyArtificialDelay(faultRule.DelayMs)

		header := make(http.Header)
		header.Set("X-Mocked-By", "ADB-Tool-Proxy")
		header.Set("Content-Type", "application/json; charset=utf-8")

		if ft == "drop" {
			bodyBytes := []byte(`{"error":"connection dropped by ADB Tool fault rule"}`)
			header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
			f.Response = &mitmproxy.Response{
				StatusCode: http.StatusBadGateway,
				Header:     header,
				Body:       bodyBytes,
			}
			sess := a.flowToSession(f, true, faultRule.Name)
			sess.StatusText = "Fault Dropped"
			a.server.sessionBuf.Add(sess)
			return true
		}

		// ft == "timeout"
		bodyBytes := []byte(`{"error":"simulated gateway timeout by ADB Tool fault rule"}`)
		header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
		f.Response = &mitmproxy.Response{
			StatusCode: http.StatusGatewayTimeout,
			Header:     header,
			Body:       bodyBytes,
		}
		sess := a.flowToSession(f, true, faultRule.Name)
		sess.StatusText = "Fault Timeout"
		a.server.sessionBuf.Add(sess)
		return true
	}

	matchedRule := a.server.ruleStore.MatchByActions(f.Request.Method, fullURL, "mock")
	if matchedRule != nil {
		applyArtificialDelay(matchedRule.DelayMs)

		header := make(http.Header)
		for k, v := range matchedRule.MockHeaders {
			lowerKey := strings.ToLower(strings.TrimSpace(k))
			if lowerKey == "content-encoding" || lowerKey == "transfer-encoding" || lowerKey == "content-length" {
				continue
			}
			header.Set(k, v)
		}
		header.Set("X-Mocked-By", "ADB-Tool-Proxy")
		bodyBytes := []byte(matchedRule.MockBody)
		header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
		if header.Get("Content-Type") == "" {
			header.Set("Content-Type", "application/json; charset=utf-8")
		}

		statusCode := matchedRule.MockStatus
		if statusCode <= 0 {
			statusCode = http.StatusOK
		}
		f.Response = &mitmproxy.Response{
			StatusCode: statusCode,
			Header:     header,
			Body:       bodyBytes,
		}

		// Record and broadcast mocked session
		sess := a.flowToSession(f, true, matchedRule.Name)
		a.server.sessionBuf.Add(sess)
		return true
	}

	return false
}

func (a *proxyAddon) recordThrottleCanceled(f *mitmproxy.Flow) {
	header := make(http.Header)
	header.Set("X-Mocked-By", "ADB-Tool-Proxy")
	f.Response = &mitmproxy.Response{
		StatusCode: 499,
		Header:     header,
		Body:       []byte(`{"error":"request canceled while waiting in weak-network delay"}`),
	}
	sess := a.flowToSession(f, false, "Throttle (Canceled)")
	sess.StatusText = "Client Canceled"
	a.server.sessionBuf.Add(sess)
}

// hangBlackholeRequest holds a dropped request silently until the client disconnects,
// the safety bound elapses, or throttling is disabled/changed (abortCh closes).
// When called before go-mitmproxy reads the request body (beforeBodyRead == true, e.g.
// in Requestheaders for chunked/large uploads), net/http has not started its background
// EOF reader yet; draining raw.Body here allows immediate detection of client disconnects
// instead of hanging until the 10-minute safety timeout.
func hangBlackholeRequest(
	f *mitmproxy.Flow,
	abortCh <-chan struct{},
	beforeBodyRead bool,
) (proceed bool, closeConn bool) {
	ctx := flowContext(f)
	if !beforeBodyRead || f == nil || f.Request == nil || isWebSocketUpgrade(f) {
		return hangUntilCancelOrAbort(ctx, abortCh), false
	}
	raw := f.Request.Raw()
	if raw == nil || raw.Body == nil || raw.Body == http.NoBody {
		return hangUntilCancelOrAbort(ctx, abortCh), false
	}
	if isAbortClosed(abortCh) {
		return true, false
	}

	// Retain consumed bytes without growing memory with the upload size. Only
	// the body reader goroutine touches the file until it hands it back to us.
	file, err := os.CreateTemp("", "adb-tool-blackhole-*")
	if err != nil {
		return hangUntilCancelOrAbort(ctx, abortCh), true
	}
	origBody := raw.Body
	drainDone := make(chan struct{})
	stop := make(chan struct{})
	var bodyErr error
	defer func() {
		if !proceed {
			close(stop)
		}
	}()

	flowDone := f.Done()
	go func() {
		defer os.Remove(file.Name())
		defer file.Close()
		_, bodyErr = io.Copy(file, blackholeUploadReader{origBody, abortCh, stop})
		close(drainDone)
		select {
		case <-stop:
		case <-flowDone:
		}
	}()

	timer := time.NewTimer(time.Duration(maxThrottleSleepMs) * time.Millisecond)
	defer timer.Stop()

	// Wait for release and for the background reader to relinquish the body.
	// After release it stops at the next read boundary, even on a partial upload.
	drain := (<-chan struct{})(drainDone)
	release := abortCh
	released := false
	for drain != nil || !released {
		select {
		case <-ctx.Done():
			return false, true
		case <-timer.C:
			return false, true
		case <-drain:
			if bodyErr != nil {
				return false, true
			}
			drain = nil
		case <-release:
			release = nil
			released = true
		}
	}
	if ctx.Err() != nil {
		return false, true
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return false, true
	}
	raw.Body = io.NopCloser(io.MultiReader(file, origBody))
	return true, false
}

type blackholeUploadReader struct {
	reader  io.Reader
	release <-chan struct{}
	stop    <-chan struct{}
}

func (r blackholeUploadReader) Read(p []byte) (int, error) {
	select {
	case <-r.release:
		return 0, io.EOF
	case <-r.stop:
		return 0, io.EOF
	default:
		return r.reader.Read(p)
	}
}

func (a *proxyAddon) applyThrottleRequest(
	f *mitmproxy.Flow,
	tp ThrottleProfile,
	abortCh <-chan struct{},
	clientID string,
	includeBufferedUpload bool,
) {
	if isAbortClosed(abortCh) {
		return
	}
	if a.server != nil && a.server.throttleStore != nil {
		a.server.throttleStore.RecordMatchIfCurrent(abortCh)
	}
	delayMs := tp.SampleDelayMs(nil)
	if delayMs > 0 {
		if !sleepWithContextOrAbort(flowContext(f), abortCh, delayMs) {
			// Short-circuit with a synthetic response so go-mitmproxy does NOT
			// continue forwarding a canceled request to a closed connection.
			a.recordThrottleCanceled(f)
			return
		}
		// If the user disabled or switched throttle profile while waiting,
		// do not apply the stale profile's upload pacing or drop rules.
		if isAbortClosed(abortCh) {
			return
		}
	}
	// For buffered POST/PUT requests (!f.Stream), pace upload bandwidth here
	// instead of wrapping reqBody in StreamRequestModifier, so Go keeps the
	// exact Content-Length from *bytes.Reader without switching to chunked TE.
	// Pace incrementally in ~50ms slices so canceled uploads do not hoard
	// shared bandwidth from subsequent requests.
	if includeBufferedUpload && !f.Stream && tp.UploadKbps > 0 && len(f.Request.Body) > 0 {
		if !a.applyBufferedUploadPacing(f, tp, abortCh, clientID) {
			return
		}
		if isAbortClosed(abortCh) {
			return
		}
	}
	if isAbortClosed(abortCh) {
		return
	}
	if tp.ShouldDrop(nil) {
		if a.server != nil && a.server.throttleStore != nil {
			a.server.throttleStore.RecordDropIfCurrent(abortCh)
		}
		if tp.DropMode == "blackhole" {
			// Hold silently until the client hits its own readTimeout / closes the socket,
			// or release immediately if the user disables/changes throttling.
			// When !includeBufferedUpload we are in Requestheaders before body read.
			proceed, closeConn := hangBlackholeRequest(f, abortCh, !includeBufferedUpload)
			if proceed {
				return
			}
			header := make(http.Header)
			header.Set("X-Mocked-By", "ADB-Tool-Proxy")
			header.Set("Content-Type", "application/json; charset=utf-8")
			if closeConn {
				header.Set("Connection", "close")
			}
			bodyBytes := []byte(`{"error":"request timed out silently in ADB Tool blackhole throttle"}`)
			header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
			f.Response = &mitmproxy.Response{
				StatusCode: 499,
				Header:     header,
				Body:       bodyBytes,
			}
			sess := a.flowToSession(f, false, "Throttle (Blackhole)")
			sess.StatusText = "Blackhole Timeout"
			a.server.sessionBuf.Add(sess)
			return
		}

		header := make(http.Header)
		header.Set("X-Mocked-By", "ADB-Tool-Proxy")
		header.Set("Content-Type", "application/json; charset=utf-8")

		if tp.DropMode == "timeout" {
			bodyBytes := []byte(`{"error":"simulated gateway timeout by ADB Tool weak-network throttle"}`)
			header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
			f.Response = &mitmproxy.Response{
				StatusCode: http.StatusGatewayTimeout,
				Header:     header,
				Body:       bodyBytes,
			}
			sess := a.flowToSession(f, false, "Throttle (Timeout)")
			sess.StatusText = "Throttle Timeout"
			a.server.sessionBuf.Add(sess)
			return
		}

		bodyBytes := []byte(`{"error":"connection dropped by ADB Tool weak-network throttle"}`)
		header.Set("Content-Length", strconv.Itoa(len(bodyBytes)))
		f.Response = &mitmproxy.Response{
			StatusCode: http.StatusBadGateway,
			Header:     header,
			Body:       bodyBytes,
		}
		sess := a.flowToSession(f, false, "Throttle (Drop)")
		sess.StatusText = "Throttle Dropped"
		a.server.sessionBuf.Add(sess)
		return
	}
}

func (a *proxyAddon) applyBufferedUploadPacing(
	f *mitmproxy.Flow,
	tp ThrottleProfile,
	abortCh <-chan struct{},
	clientID string,
) bool {
	if f == nil || f.Stream || tp.UploadKbps <= 0 || len(f.Request.Body) == 0 {
		return true
	}
	bps := int64(tp.UploadKbps) * 1024
	var bucket *bandwidthBucket
	if tp.SharedBandwidth && a.server != nil && a.server.throttleStore != nil {
		bucket = a.server.throttleStore.GetBucket("up", clientID, bps)
	}
	if !paceBufferedUpload(flowContext(f), abortCh, len(f.Request.Body), bps, bucket) {
		a.recordThrottleCanceled(f)
		return false
	}
	return true
}

// Request handles intercepted requests, matching Fault and Mock rules.
func (a *proxyAddon) Request(f *mitmproxy.Flow) {
	alreadyThrottled := a.consumeHeaderThrottled(f)
	if f.Response != nil {
		return
	}

	host := extractHost(f)
	if host == "mitm.it" || host == "adb.tool" {
		f.Response = a.handleMitmLanding(f)
		return
	}

	if a.applyRequestBlockingRule(f) {
		return
	}

	// Global weak-network throttle (delay + upload pacing + optional probabilistic drop/timeout).
	if tp, abortCh, clientID, ok := a.matchThrottle(f); ok {
		f.UseSeparateClient = true
		if alreadyThrottled {
			// Delay and drop already executed in Requestheaders for a small chunked upload;
			// only apply buffered upload pacing here.
			a.applyBufferedUploadPacing(f, tp, abortCh, clientID)
		} else {
			a.applyThrottleRequest(f, tp, abortCh, clientID, true)
		}
	}
}

// StreamRequestModifier applies global upload bandwidth throttling to large streaming uploads.
// Buffered requests (!f.Stream) are paced in Request() to preserve exact Content-Length.
func (a *proxyAddon) StreamRequestModifier(f *mitmproxy.Flow, in io.Reader) io.Reader {
	if f == nil || !f.Stream {
		return in
	}
	handledInHeaders := a.consumeHeaderThrottled(f) ||
		(f.Request != nil && f.Request.Raw() != nil && f.Request.Raw().ContentLength >= proxyStreamLargeBodiesBytes)
	tp, abortCh, clientID, ok := a.matchThrottle(f)
	if !ok {
		return in
	}
	if !handledInHeaders {
		if isAbortClosed(abortCh) {
			return in
		}
		if a.server != nil && a.server.throttleStore != nil {
			a.server.throttleStore.RecordMatchIfCurrent(abortCh)
		}
		if delayMs := tp.SampleDelayMs(nil); delayMs > 0 {
			if !sleepWithContextOrAbort(flowContext(f), abortCh, delayMs) {
				return failingReader{err: context.Canceled}
			}
			if isAbortClosed(abortCh) {
				return in
			}
		}
		if isAbortClosed(abortCh) {
			return in
		}
		if tp.ShouldDrop(nil) {
			if a.server != nil && a.server.throttleStore != nil {
				a.server.throttleStore.RecordDropIfCurrent(abortCh)
			}
			if tp.DropMode == "blackhole" {
				if hangUntilCancelOrAbort(flowContext(f), abortCh) {
					return in
				}
				return failingReader{err: context.DeadlineExceeded}
			}
			return failingReader{err: fmt.Errorf("simulated weak-network %s by ADB Tool throttle", tp.DropMode)}
		}
	}
	if isAbortClosed(abortCh) {
		return in
	}
	if tp.UploadKbps > 0 {
		bps := int64(tp.UploadKbps) * 1024
		var bucket *bandwidthBucket
		if tp.SharedBandwidth && a.server != nil && a.server.throttleStore != nil {
			bucket = a.server.throttleStore.GetBucket("up", clientID, bps)
		}
		return newThrottledReaderWithOptions(in, bps, flowContext(f), abortCh, bucket, nil)
	}
	return in
}

// StreamResponseModifier applies global download bandwidth throttling to streaming responses.
func (a *proxyAddon) StreamResponseModifier(f *mitmproxy.Flow, in io.Reader) io.Reader {
	if f == nil || !f.Stream || f.Response == nil {
		return in
	}
	if f.Response.Header.Get("X-Mocked-By") == "ADB-Tool-Proxy" {
		return in
	}
	if tp, abortCh, clientID, ok := a.matchThrottle(f); ok && tp.DownloadKbps > 0 {
		flowID := f.Id.String()
		startTime := f.StartTime
		bps := int64(tp.DownloadKbps) * 1024
		var bucket *bandwidthBucket
		if tp.SharedBandwidth && a.server != nil && a.server.throttleStore != nil {
			bucket = a.server.throttleStore.GetBucket("down", clientID, bps)
		}
		return newThrottledReaderWithOptions(
			in,
			bps,
			flowContext(f),
			abortCh,
			bucket,
			func() {
				if a.server != nil && a.server.sessionBuf != nil {
					a.server.sessionBuf.UpdateDuration(flowID, time.Since(startTime).Milliseconds())
				}
			},
		)
	}
	return in
}

// Response handles responses from upstream servers, matching Rewrite / JSON Patch / Delay rules and recording sessions.
func (a *proxyAddon) Response(f *mitmproxy.Flow) {
	a.clearHeaderThrottled(f)
	if f == nil || f.Response == nil {
		return
	}
	if f.Response.Header.Get("X-Mocked-By") == "ADB-Tool-Proxy" {
		return
	}

	fullURL := f.Request.URL.String()
	matchedRules := a.server.ruleStore.MatchAllByActions(f.Request.Method, fullURL, "json_patch", "rewrite", "fault")
	isMocked := false
	bodyModified := false
	var matchedNames []string
	totalDelayMs := 0

	if len(matchedRules) > 0 {
		needsDecode := false
		for _, rule := range matchedRules {
			if rule.Action == "json_patch" || rule.Action == "rewrite" {
				needsDecode = true
				break
			}
		}
		if needsDecode {
			// Automatically decodes gzip, brotli, deflate, or zstd once before modification
			f.Response.ReplaceToDecodedBody()
		}

		for _, rule := range matchedRules {
			switch rule.Action {
			case "fault":
				ft := strings.ToLower(strings.TrimSpace(rule.FaultType))
				if ft == "" || ft == "delay" {
					if rule.DelayMs > 0 {
						totalDelayMs += rule.DelayMs
						isMocked = true
						matchedNames = append(matchedNames, rule.Name)
					}
				}
			case "json_patch":
				ruleApplied := false
				patched, changed, err := ApplyJSONPatches(f.Response.Body, rule.JSONPatches)
				if err == nil && changed {
					f.Response.Body = patched
					bodyModified = true
					ruleApplied = true
				}
				if rule.NewStatus > 0 {
					f.Response.StatusCode = rule.NewStatus
					ruleApplied = true
				}
				if rule.DelayMs > 0 {
					totalDelayMs += rule.DelayMs
					ruleApplied = true
				}
				if ruleApplied {
					isMocked = true
					matchedNames = append(matchedNames, rule.Name)
				}
			case "rewrite":
				if len(rule.FindText) > 0 {
					f.Response.Body = bytes.ReplaceAll(
						f.Response.Body,
						[]byte(rule.FindText),
						[]byte(rule.ReplaceText),
					)
					bodyModified = true
				}
				if rule.NewStatus > 0 {
					f.Response.StatusCode = rule.NewStatus
				} else if rule.MockStatus > 0 {
					f.Response.StatusCode = rule.MockStatus
				}
				if rule.DelayMs > 0 {
					totalDelayMs += rule.DelayMs
				}
				isMocked = true
				matchedNames = append(matchedNames, rule.Name)
			}
		}
		if totalDelayMs > 0 {
			applyArtificialDelay(totalDelayMs)
		}
		if isMocked {
			f.Response.Header.Set("X-Rewritten-By", "ADB-Tool-Proxy")
			if bodyModified {
				f.Response.Header.Set("Content-Length", strconv.Itoa(len(f.Response.Body)))
			}
		}
	}

	tp, abortCh, clientID, throttled := a.matchThrottle(f)
	if throttled {
		matchedNames = append(matchedNames, tp.SessionLabel())
	}

	sess := a.flowToSession(f, isMocked, strings.Join(matchedNames, ", "))
	a.server.sessionBuf.Add(sess)

	// Apply downstream bandwidth throttling to buffered responses by streaming Body via BodyReader.
	if throttled && tp.DownloadKbps > 0 && len(f.Response.Body) > 0 {
		bodyCopy := f.Response.Body
		sessID := sess.ID
		startTime := f.StartTime
		bps := int64(tp.DownloadKbps) * 1024
		var bucket *bandwidthBucket
		if tp.SharedBandwidth && a.server != nil && a.server.throttleStore != nil {
			bucket = a.server.throttleStore.GetBucket("down", clientID, bps)
		}
		f.Response.Body = nil
		f.Response.BodyReader = newThrottledReaderWithOptions(
			bytes.NewReader(bodyCopy),
			bps,
			flowContext(f),
			abortCh,
			bucket,
			func() {
				if a.server != nil && a.server.sessionBuf != nil {
					a.server.sessionBuf.UpdateDuration(sessID, time.Since(startTime).Milliseconds())
				}
			},
		)
	}
}

// Responseheaders records CONNECT tunnel requests and streaming/SSE responses
// that bypass the Response body hook (e.g. when the client rejects TLS/CA).
func (a *proxyAddon) Responseheaders(f *mitmproxy.Flow) {
	a.clearHeaderThrottled(f)
	if f == nil || f.Request == nil || f.Response == nil {
		return
	}
	if f.Request.Method == http.MethodConnect {
		sess := a.flowToSession(f, false, "")
		host := sess.Host
		if host == "" && f.Request.Raw() != nil {
			host = f.Request.Raw().Host
		}
		if host == "" {
			host = f.Request.Header.Get("Host")
		}
		sess.Host = host
		sess.Scheme = "tunnel"
		if host != "" {
			sess.URL = "tunnel://" + host
		}
		if sess.Path == "" {
			sess.Path = "/"
		}
		sess.StatusCode = http.StatusOK
		sess.StatusText = "Tunnel"
		sess.RespBody = "HTTPS CONNECT Tunnel (" + host + ")\n\n" +
			"If no decrypted requests appear, the client may have rejected the proxy CA or used certificate pinning. " +
			"If target certificate verification is enabled, check the target's certificate and use its hostname instead of an IP address."
		sess.RespSize = int64(len(sess.RespBody))
		a.server.sessionBuf.Add(sess)
		return
	}
	contentType := strings.ToLower(f.Response.Header.Get("Content-Type"))
	if f.Stream || strings.Contains(contentType, "text/event-stream") {
		sess := a.flowToSession(f, false, "")
		if sess.RespBody == "" {
			sess.RespBody = "(streaming response)"
		}
		a.server.sessionBuf.Add(sess)
	}
}

// RequestError records failed upstream requests so users can diagnose proxy/TLS/network issues.
func (a *proxyAddon) RequestError(f *mitmproxy.Flow, err error) {
	a.clearHeaderThrottled(f)
	if f == nil || f.Request == nil {
		return
	}
	a.server.logErr("proxy request error: "+f.Request.URL.String(), err)
	sess := a.flowToSession(f, false, "")
	if sess.StatusCode == 0 {
		sess.StatusCode = http.StatusBadGateway
	}
	sess.StatusText = "Proxy Error"
	if err != nil {
		sess.RespBody = err.Error()
		sess.RespSize = int64(len(sess.RespBody))
	}
	a.server.sessionBuf.Add(sess)
}

// HTTPConnectError records failed CONNECT tunnel attempts (e.g. unreachable upstream or firewall).
func (a *proxyAddon) HTTPConnectError(f *mitmproxy.Flow, err error) {
	if f == nil || f.Request == nil {
		return
	}
	a.server.logErr("proxy connect error: "+f.Request.URL.String(), err)
	sess := a.flowToSession(f, false, "")
	if sess.StatusCode == 0 {
		sess.StatusCode = http.StatusBadGateway
	}
	sess.StatusText = "Connect Error"
	if err != nil {
		sess.RespBody = err.Error()
		sess.RespSize = int64(len(sess.RespBody))
	}
	a.server.sessionBuf.Add(sess)
}

func (a *proxyAddon) handleMitmLanding(f *mitmproxy.Flow) *mitmproxy.Response {
	path := f.Request.URL.Path
	ca := a.server.CA()

	if path == "/ca.crt" || path == "/cert/pem" {
		var pemData []byte
		if ca != nil {
			pemData = ca.GetCACertPEM()
		}
		return &mitmproxy.Response{
			StatusCode: 200,
			Header: http.Header{
				"Content-Type":        []string{"application/x-x509-ca-cert"},
				"Content-Disposition": []string{`attachment; filename="adb_tool_ca.crt"`},
				"Content-Length":      []string{strconv.Itoa(len(pemData))},
			},
			Body: pemData,
		}
	}

	if path == "/ca.der" || path == "/cert/der" {
		var derData []byte
		if ca != nil {
			derData = ca.GetCACertDER()
		}
		return &mitmproxy.Response{
			StatusCode: 200,
			Header: http.Header{
				"Content-Type":        []string{"application/x-x509-ca-cert"},
				"Content-Disposition": []string{`attachment; filename="adb_tool_ca.der"`},
				"Content-Length":      []string{strconv.Itoa(len(derData))},
			},
			Body: derData,
		}
	}

	html := renderLandingHTML(a.server.Port())
	return &mitmproxy.Response{
		StatusCode: 200,
		Header: http.Header{
			"Content-Type":   []string{"text/html; charset=utf-8"},
			"Content-Length": []string{strconv.Itoa(len(html))},
		},
		Body: []byte(html),
	}
}

func (a *proxyAddon) flowToSession(f *mitmproxy.Flow, isMocked bool, matchedRule string) *ProxySession {
	reqHeaders := make(map[string]string)
	for k, v := range f.Request.Header {
		reqHeaders[k] = strings.Join(v, ", ")
	}

	respHeaders := make(map[string]string)
	var respBody string
	var respBodyEncoding string
	var respSize int
	var statusCode int
	var statusText string

	if f.Response != nil {
		for k, v := range f.Response.Header {
			respHeaders[k] = strings.Join(v, ", ")
		}
		statusCode = f.Response.StatusCode
		statusText = http.StatusText(statusCode)
		respSize = len(f.Response.Body)

		// Decode body (gzip/br/deflate/zstd) before encoding for UI display
		rawRespBytes := f.Response.Body
		if decoded, err := f.Response.DecodedBody(); err == nil && len(decoded) > 0 {
			rawRespBytes = decoded
		}
		respBody, respBodyEncoding = EncodeResponseBodyForSession(
			rawRespBytes,
			f.Response.Header.Get("Content-Type"),
		)
	}

	reqBodyBytes, _ := f.Request.DecodedBody()
	reqBody := string(reqBodyBytes)
	if len(reqBody) > 256*1024 {
		reqBody = reqBody[:256*1024] + "\n...(truncated)"
	}

	clientIP := ""
	if f.ConnContext != nil && f.ConnContext.ClientConn != nil && f.ConnContext.ClientConn.Conn != nil {
		clientIP = f.ConnContext.ClientConn.Conn.RemoteAddr().String()
	}

	scheme := f.Request.URL.Scheme
	if scheme == "" {
		if f.ConnContext != nil && f.ConnContext.ClientConn != nil && f.ConnContext.ClientConn.Tls {
			scheme = "https"
		} else {
			scheme = "http"
		}
	}

	duration := int(time.Since(f.StartTime).Milliseconds())
	if duration < 0 {
		duration = 0
	}

	clientID, clientName := ClassifyClientOrigin(clientIP, a.server.relayMgr)

	return &ProxySession{
		ID:               f.Id.String(),
		Timestamp:        f.StartTime.UnixMilli(),
		Method:           f.Request.Method,
		URL:              f.Request.URL.String(),
		Host:             f.Request.URL.Host,
		Path:             f.Request.URL.Path,
		Scheme:           scheme,
		StatusCode:       statusCode,
		StatusText:       statusText,
		DurationMs:       int64(duration),
		ReqHeaders:       reqHeaders,
		ReqBody:          reqBody,
		ReqSize:          int64(len(f.Request.Body)),
		RespHeaders:      respHeaders,
		RespBody:         respBody,
		RespBodyEncoding: respBodyEncoding,
		RespSize:         int64(respSize),
		IsMocked:         isMocked,
		MatchedRule:      matchedRule,
		ClientIP:         clientIP,
		ClientID:         clientID,
		ClientName:       clientName,
	}
}

type ifaceIP struct {
	ifaceName string
	ip        net.IP
}

var virtualIfaceKeywords = []string{
	"mihomo", "clash", "sing-box", "singbox", "flclash", "nekobox", "v2ray",
	"vmware", "vmnet", "virtualbox", "vbox", "vethernet", "hyper-v", "wsl",
	"docker", "podman", "tailscale", "wireguard", "zerotier", "radmin",
	"hamachi", "npcap", "loopback", "virbr", "veth", "utun", "tun", "tap",
}

func isVirtualInterfaceName(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if lower == "" {
		return false
	}
	for _, kw := range virtualIfaceKeywords {
		if strings.Contains(lower, kw) {
			return true
		}
	}
	return false
}

func isVirtualOrReservedIP(ip net.IP) bool {
	v4 := ip.To4()
	if v4 == nil {
		return true
	}
	if v4.IsLoopback() || v4.IsLinkLocalUnicast() || v4.IsLinkLocalMulticast() || v4.IsUnspecified() {
		return true
	}
	// 198.18.0.0/15 — RFC 2544 benchmark range, widely used by Clash/Mihomo/sing-box TUN fake-ip
	if v4[0] == 198 && (v4[1] == 18 || v4[1] == 19) {
		return true
	}
	// 100.64.0.0/10 — CGNAT / Tailscale
	if v4[0] == 100 && v4[1] >= 64 && v4[1] <= 127 {
		return true
	}
	return false
}

func ipPriority(item ifaceIP, preferredIP string) int {
	ipStr := item.ip.String()
	score := 0
	if preferredIP != "" && ipStr == preferredIP {
		score += 1000
	}
	v4 := item.ip.To4()
	if v4 != nil {
		switch {
		case v4[0] == 192 && v4[1] == 168:
			score += 300
		case v4[0] == 10:
			score += 200
		case v4[0] == 172 && v4[1] >= 16 && v4[1] <= 31:
			score += 150
		default:
			score += 50
		}
	}
	lowerName := strings.ToLower(item.ifaceName)
	if strings.Contains(lowerName, "wi-fi") || strings.Contains(lowerName, "wifi") ||
		strings.Contains(lowerName, "wlan") || strings.Contains(lowerName, "en0") {
		score += 80
	} else if strings.Contains(lowerName, "ethernet") || strings.Contains(lowerName, "以太网") {
		score += 60
	}
	return score
}

func filterAndSortLocalIPs(candidates []ifaceIP, preferredIP string) []string {
	var primary []ifaceIP
	var fallback []ifaceIP

	for _, c := range candidates {
		if c.ip == nil || c.ip.To4() == nil || c.ip.IsLoopback() {
			continue
		}
		fallback = append(fallback, c)
		if isVirtualOrReservedIP(c.ip) || isVirtualInterfaceName(c.ifaceName) {
			continue
		}
		primary = append(primary, c)
	}

	selected := primary
	if len(selected) == 0 {
		selected = fallback
	}
	if len(selected) == 0 {
		return []string{"127.0.0.1"}
	}

	sort.SliceStable(selected, func(i, j int) bool {
		return ipPriority(selected[i], preferredIP) > ipPriority(selected[j], preferredIP)
	})

	seen := make(map[string]struct{}, len(selected))
	ips := make([]string, 0, len(selected))
	for _, item := range selected {
		s := item.ip.String()
		if _, ok := seen[s]; ok {
			continue
		}
		seen[s] = struct{}{}
		ips = append(ips, s)
	}
	return ips
}

func detectDefaultOutboundIP() string {
	conn, err := net.Dial("udp4", "8.8.8.8:80")
	if err != nil {
		return ""
	}
	defer conn.Close()
	if udpAddr, ok := conn.LocalAddr().(*net.UDPAddr); ok && udpAddr.IP != nil {
		if !isVirtualOrReservedIP(udpAddr.IP) {
			return udpAddr.IP.String()
		}
	}
	return ""
}

// GetLocalIPs enumerates non-loopback IPv4 addresses of this host,
// filtering out virtual/TUN interfaces and prioritizing the active LAN IP.
func GetLocalIPs() []string {
	ifaces, err := net.Interfaces()
	if err != nil {
		return []string{"127.0.0.1"}
	}
	var candidates []ifaceIP
	for _, iface := range ifaces {
		if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, addr := range addrs {
			var ip net.IP
			switch v := addr.(type) {
			case *net.IPNet:
				ip = v.IP
			case *net.IPAddr:
				ip = v.IP
			}
			if ip != nil && ip.To4() != nil && !ip.IsLoopback() {
				candidates = append(candidates, ifaceIP{
					ifaceName: iface.Name,
					ip:        ip.To4(),
				})
			}
		}
	}
	return filterAndSortLocalIPs(candidates, detectDefaultOutboundIP())
}

func renderLandingHTML(port int) string {
	return fmt.Sprintf(`<!DOCTYPE html>
<html>
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>ADB Tool Proxy CA</title>
    <style>
        body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; margin: 0; padding: 24px; background: #f7f9fa; color: #333; text-align: center; }
        .card { max-width: 480px; margin: 30px auto; background: #fff; border-radius: 12px; padding: 28px; box-shadow: 0 4px 16px rgba(0,0,0,0.08); }
        h1 { font-size: 20px; margin-bottom: 8px; color: #007aff; }
        p { font-size: 14px; color: #666; line-height: 1.5; }
        .btn { display: block; margin: 14px 0; padding: 12px 20px; background: #007aff; color: #fff; text-decoration: none; border-radius: 8px; font-weight: 600; font-size: 15px; }
        .btn.secondary { background: #34c759; }
        .note { font-size: 12px; color: #999; margin-top: 20px; text-align: left; background: #f0f4f8; padding: 12px; border-radius: 6px; }
    </style>
</head>
<body>
    <div class="card">
        <h1>ADB Tool Proxy CA</h1>
        <p>Traffic is successfully passing through ADB Tool Proxy (Port %d).</p>
        <p>Download and install the root certificate to inspect HTTPS traffic:</p>
        <a class="btn" href="/ca.crt">Download Certificate (.crt / PEM)</a>
        <a class="btn secondary" href="/ca.der">Download Certificate (.der)</a>
        <div class="note">
            <strong>iOS Instructions:</strong><br>
            1. Tap button above to download profile.<br>
            2. Settings &rarr; Profile Downloaded &rarr; Install.<br>
            3. Settings &rarr; General &rarr; About &rarr; Certificate Trust Settings &rarr; Enable full trust.<br><br>
            <strong>Android Instructions:</strong><br>
            1. Tap button above to download ca.crt.<br>
            2. Settings &rarr; Security &rarr; Install Certificate &rarr; CA Certificate.
        </div>
    </div>
</body>
</html>`, port)
}
