package proxy

import (
	"crypto/sha1"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
)

// SystemProxyStatus reports the current desktop OS system proxy and local CA trust state.
type SystemProxyStatus struct {
	Supported     bool   `json:"supported"`
	Enabled       bool   `json:"enabled"`
	ManagedByTool bool   `json:"managedByTool"`
	Host          string `json:"host"`
	Port          int    `json:"port"`
	ServiceName   string `json:"serviceName,omitempty"`
	CurrentProxy  string `json:"currentProxy,omitempty"`
	OriginalProxy string `json:"originalProxy,omitempty"`
	Platform      string `json:"platform"`
	CATrusted     bool   `json:"caTrusted"`
}

// sysProxySnapshot records the previous OS proxy settings so DisableSystemProxy
// can cleanly restore whatever the user had before (e.g. off, or another proxy like Clash).
type sysProxySnapshot struct {
	ServiceName   string   `json:"serviceName,omitempty"`
	WebEnabled    bool     `json:"webEnabled"`
	WebHost       string   `json:"webHost,omitempty"`
	WebPort       int      `json:"webPort,omitempty"`
	SecureEnabled bool     `json:"secureEnabled"`
	SecureHost    string   `json:"secureHost,omitempty"`
	SecurePort    int      `json:"securePort,omitempty"`
	SocksEnabled  bool     `json:"socksEnabled,omitempty"`
	SocksHost     string   `json:"socksHost,omitempty"`
	SocksPort     int      `json:"socksPort,omitempty"`
	BypassDomains []string `json:"bypassDomains,omitempty"`
	// macOS can manage more than one network service before restoring them.
	AdditionalServices []sysProxySnapshot `json:"additionalServices,omitempty"`
	// Windows fields
	WinProxyEnable   uint32 `json:"winProxyEnable,omitempty"`
	WinProxyServer   string `json:"winProxyServer,omitempty"`
	WinProxyOverride string `json:"winProxyOverride,omitempty"`
}

// SystemProxyManager coordinates enabling/disabling the desktop OS proxy with
// crash-safe snapshot backup/restore.
type SystemProxyManager struct {
	mu         sync.Mutex
	backupPath string
}

func NewSystemProxyManager(storageDir string) *SystemProxyManager {
	p := ""
	if storageDir != "" {
		p = filepath.Join(storageDir, "sysproxy_backup.json")
	}
	return &SystemProxyManager{backupPath: p}
}

func (m *SystemProxyManager) loadBackupLocked() *sysProxySnapshot {
	if m.backupPath == "" {
		return nil
	}
	data, err := os.ReadFile(m.backupPath)
	if err != nil {
		return nil
	}
	var snap sysProxySnapshot
	if err := json.Unmarshal(data, &snap); err != nil {
		return nil
	}
	return &snap
}

func (m *SystemProxyManager) saveBackupLocked(snap *sysProxySnapshot) error {
	if m.backupPath == "" || snap == nil {
		return nil
	}
	data, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal system proxy backup: %w", err)
	}
	if err := writeFileAtomic(m.backupPath, data, 0600); err != nil {
		return fmt.Errorf("save system proxy backup: %w", err)
	}
	return nil
}

func (m *SystemProxyManager) clearBackupLocked() {
	if m.backupPath == "" {
		return
	}
	_ = os.Remove(m.backupPath)
}

func (m *SystemProxyManager) HasBackup() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.loadBackupLocked() != nil
}

// mergeBypassDomains ensures local loopback addresses are always bypassed so
// the desktop app's own API calls to localhost:9876 never loop through the MITM proxy.
func mergeBypassDomains(existing []string, required []string) []string {
	seen := make(map[string]struct{}, len(existing)+len(required))
	out := make([]string, 0, len(existing)+len(required))
	add := func(raw string) {
		s := strings.TrimSpace(raw)
		if s == "" {
			return
		}
		key := strings.ToLower(s)
		if _, ok := seen[key]; ok {
			return
		}
		seen[key] = struct{}{}
		out = append(out, s)
	}
	for _, r := range required {
		add(r)
	}
	for _, e := range existing {
		add(e)
	}
	return out
}

func caCertSHA256Hex(ca *CA) string {
	if ca == nil {
		return ""
	}
	der := ca.GetCACertDER()
	if len(der) == 0 {
		return ""
	}
	sum := sha256.Sum256(der)
	return strings.ToUpper(hex.EncodeToString(sum[:]))
}

func caCertSHA1Hex(ca *CA) string {
	if ca == nil {
		return ""
	}
	der := ca.GetCACertDER()
	if len(der) == 0 {
		return ""
	}
	sum := sha1.Sum(der)
	return strings.ToUpper(hex.EncodeToString(sum[:]))
}

func isLocalProxyMatch(host string, port int, expectedPort int) bool {
	if port <= 0 || expectedPort <= 0 || port != expectedPort {
		return false
	}
	h := strings.ToLower(strings.TrimSpace(host))
	return h == "127.0.0.1" || h == "localhost"
}

// GetSystemProxyStatus returns the current desktop system proxy and local CA trust status.
func (s *Server) GetSystemProxyStatus() SystemProxyStatus {
	if s.sysProxy == nil {
		return SystemProxyStatus{
			Supported: false,
			Platform:  runtime.GOOS,
		}
	}
	port := s.Port()
	if port <= 0 {
		port = 8899
	}
	return s.sysProxy.Status(port, s.CA())
}

// extractedSystemUpstreams captures OS proxy endpoints while preserving distinct
// HTTP vs HTTPS protocol routing when the OS configures them separately.
type extractedSystemUpstreams struct {
	Unified    *UpstreamCandidate
	HTTP       *UpstreamCandidate
	HTTPS      *UpstreamCandidate
	Candidates []UpstreamCandidate
}

func sameUpstreamCandidate(a, b *UpstreamCandidate) bool {
	if a == nil || b == nil {
		return false
	}
	return strings.EqualFold(a.Scheme, b.Scheme) &&
		strings.EqualFold(strings.TrimSpace(a.Host), strings.TrimSpace(b.Host)) &&
		a.Port == b.Port
}

func finalizeExtractedSystemUpstreams(httpCand, httpsCand, socksCand *UpstreamCandidate, labelBase string) extractedSystemUpstreams {
	var res extractedSystemUpstreams

	// When HTTP and HTTPS point to the exact same endpoint, collapse into a single unified proxy.
	if httpCand != nil && httpsCand != nil && sameUpstreamCandidate(httpCand, httpsCand) {
		unified := *httpsCand
		unified.Label = labelBase
		res.Unified = &unified
		res.Candidates = []UpstreamCandidate{unified}
		return res
	}

	// SOCKS5-only proxy applies to all protocols.
	if httpCand == nil && httpsCand == nil && socksCand != nil {
		unified := *socksCand
		res.Unified = &unified
		res.Candidates = []UpstreamCandidate{unified}
		return res
	}

	// Preserve distinct per-protocol HTTP and HTTPS routes (falling back to SOCKS5 for
	// any unspecified protocol when SOCKS5 is also active in the OS).
	effHTTP := httpCand
	effHTTPS := httpsCand
	if effHTTP == nil && socksCand != nil {
		cp := *socksCand
		effHTTP = &cp
	}
	if effHTTPS == nil && socksCand != nil {
		cp := *socksCand
		effHTTPS = &cp
	}
	if effHTTP != nil && effHTTPS != nil && sameUpstreamCandidate(effHTTP, effHTTPS) {
		unified := *effHTTPS
		res.Unified = &unified
		res.Candidates = []UpstreamCandidate{unified}
		return res
	}

	res.HTTP = effHTTP
	res.HTTPS = effHTTPS
	if effHTTPS != nil {
		c := *effHTTPS
		if effHTTP != nil {
			c.Label = labelBase + " (HTTPS)"
		}
		res.Candidates = append(res.Candidates, c)
	}
	if effHTTP != nil && !sameUpstreamCandidate(effHTTP, effHTTPS) {
		c := *effHTTP
		if effHTTPS != nil {
			c.Label = labelBase + " (HTTP)"
		}
		res.Candidates = append(res.Candidates, c)
	}
	return res
}

func (u extractedSystemUpstreams) isEmpty() bool {
	return u.Unified == nil && u.HTTP == nil && u.HTTPS == nil
}

func (u extractedSystemUpstreams) formatAddress() string {
	if u.Unified != nil {
		return formatCandidateAddress(u.Unified)
	}
	var parts []string
	if u.HTTP != nil {
		if addr := formatCandidateAddress(u.HTTP); addr != "" {
			parts = append(parts, "http="+addr)
		}
	}
	if u.HTTPS != nil {
		if addr := formatCandidateAddress(u.HTTPS); addr != "" {
			parts = append(parts, "https="+addr)
		}
	}
	return strings.Join(parts, "; ")
}

func (u extractedSystemUpstreams) toAutoChainConfig(bypassDomains []string) *UpstreamConfig {
	if u.isEmpty() {
		return nil
	}
	bypass := strings.Join(filterExternalBypassDomains(bypassDomains), ", ")
	if u.Unified != nil {
		return &UpstreamConfig{
			Enabled:     true,
			Scheme:      u.Unified.Scheme,
			Host:        u.Unified.Host,
			Port:        u.Unified.Port,
			BypassLocal: true,
			BypassHosts: bypass,
			AutoChained: true,
		}
	}
	primary := u.HTTPS
	if primary == nil {
		primary = u.HTTP
	}
	cfg := &UpstreamConfig{
		Enabled:     true,
		Scheme:      primary.Scheme,
		Host:        primary.Host,
		Port:        primary.Port,
		BypassLocal: true,
		BypassHosts: bypass,
		AutoChained: true,
	}
	if u.HTTP != nil {
		cfg.HTTPEndpoint = &UpstreamEndpoint{
			Scheme: u.HTTP.Scheme,
			Host:   u.HTTP.Host,
			Port:   u.HTTP.Port,
		}
	}
	if u.HTTPS != nil {
		cfg.HTTPSEndpoint = &UpstreamEndpoint{
			Scheme: u.HTTPS.Scheme,
			Host:   u.HTTPS.Host,
			Port:   u.HTTPS.Port,
		}
	}
	return cfg
}

func parseWinProxyServerUpstreams(server string, excludePort int, source string) extractedSystemUpstreams {
	s := strings.TrimSpace(server)
	if s == "" {
		return extractedSystemUpstreams{}
	}
	label := "Windows System Proxy"
	if source == "system_proxy_backup" {
		label = "Original Windows System Proxy"
	}
	if strings.Contains(s, "=") {
		var httpCand, httpsCand, socksCand *UpstreamCandidate
		for _, part := range strings.Split(s, ";") {
			kv := strings.SplitN(strings.TrimSpace(part), "=", 2)
			if len(kv) != 2 {
				continue
			}
			k := strings.ToLower(strings.TrimSpace(kv[0]))
			v := strings.TrimSpace(kv[1])
			switch k {
			case "https":
				rawURL := v
				if !strings.Contains(rawURL, "://") {
					rawURL = "http://" + rawURL
				}
				if c := parseProxyURLCandidate(rawURL, source, label+" (HTTPS)"); c != nil && !isLocalProxyMatch(c.Host, c.Port, excludePort) {
					httpsCand = c
				}
			case "http":
				rawURL := v
				if !strings.Contains(rawURL, "://") {
					rawURL = "http://" + rawURL
				}
				if c := parseProxyURLCandidate(rawURL, source, label+" (HTTP)"); c != nil && !isLocalProxyMatch(c.Host, c.Port, excludePort) {
					httpCand = c
				}
			case "socks", "socks5":
				if c := parseProxyURLCandidate("socks5://"+strings.TrimPrefix(strings.TrimPrefix(v, "socks5://"), "socks://"), source, label+" (SOCKS5)"); c != nil && !isLocalProxyMatch(c.Host, c.Port, excludePort) {
					socksCand = c
				}
			}
		}
		return finalizeExtractedSystemUpstreams(httpCand, httpsCand, socksCand, label)
	}
	c := parseProxyURLCandidate(s, source, label)
	if c == nil || isLocalProxyMatch(c.Host, c.Port, excludePort) {
		return extractedSystemUpstreams{}
	}
	return extractedSystemUpstreams{
		Unified:    c,
		Candidates: []UpstreamCandidate{*c},
	}
}

func extractSnapshotUpstreams(snap *sysProxySnapshot, excludePort int, source string) extractedSystemUpstreams {
	if snap == nil {
		return extractedSystemUpstreams{}
	}
	labelBase := "System Proxy"
	if source == "system_proxy_backup" {
		labelBase = "Original System Proxy"
	}
	if snap.ServiceName != "" {
		labelBase = fmt.Sprintf("%s (%s)", labelBase, snap.ServiceName)
	}

	var httpCand, httpsCand, socksCand *UpstreamCandidate
	if snap.SecureEnabled && snap.SecureHost != "" && snap.SecurePort > 0 && !isLocalProxyMatch(snap.SecureHost, snap.SecurePort, excludePort) {
		httpsCand = &UpstreamCandidate{
			Scheme: "http",
			Host:   snap.SecureHost,
			Port:   snap.SecurePort,
			Source: source,
			Label:  labelBase + " (HTTPS)",
		}
	}
	if snap.WebEnabled && snap.WebHost != "" && snap.WebPort > 0 && !isLocalProxyMatch(snap.WebHost, snap.WebPort, excludePort) {
		httpCand = &UpstreamCandidate{
			Scheme: "http",
			Host:   snap.WebHost,
			Port:   snap.WebPort,
			Source: source,
			Label:  labelBase + " (HTTP)",
		}
	}
	if snap.SocksEnabled && snap.SocksHost != "" && snap.SocksPort > 0 && !isLocalProxyMatch(snap.SocksHost, snap.SocksPort, excludePort) {
		socksCand = &UpstreamCandidate{
			Scheme: "socks5",
			Host:   snap.SocksHost,
			Port:   snap.SocksPort,
			Source: source,
			Label:  labelBase + " (SOCKS5)",
		}
	}
	if httpCand != nil || httpsCand != nil || socksCand != nil {
		return finalizeExtractedSystemUpstreams(httpCand, httpsCand, socksCand, labelBase)
	}
	if snap.WinProxyEnable != 0 && snap.WinProxyServer != "" {
		return parseWinProxyServerUpstreams(snap.WinProxyServer, excludePort, source)
	}
	return extractedSystemUpstreams{}
}

func formatCandidateAddress(c *UpstreamCandidate) string {
	if c == nil || c.Host == "" || c.Port <= 0 {
		return ""
	}
	return (UpstreamConfig{Scheme: c.Scheme, Host: c.Host, Port: c.Port}).Address()
}

func filterExternalBypassDomains(domains []string) []string {
	var out []string
	seen := make(map[string]struct{})
	for _, raw := range domains {
		d := strings.TrimSpace(raw)
		if d == "" {
			continue
		}
		lower := strings.ToLower(d)
		if lower == "localhost" || lower == "127.0.0.1" || lower == "::1" || lower == "*.local" || lower == "<local>" {
			continue
		}
		if _, ok := seen[lower]; ok {
			continue
		}
		seen[lower] = struct{}{}
		out = append(out, d)
	}
	return out
}

// EnableSystemProxy configures the OS HTTP/HTTPS proxy to point at 127.0.0.1:<port>.
func (s *Server) EnableSystemProxy() (SystemProxyStatus, error) {
	return s.EnableSystemProxyWithOptions(false)
}

// EnableSystemProxyWithOptions configures the OS HTTP/HTTPS proxy to point at 127.0.0.1:<port>.
// When [chainUpstream] is true and a previous non-tool OS proxy (e.g. Clash/Surge VPN) exists,
// that proxy (including distinct HTTP/HTTPS endpoints if configured) is automatically chained
// as the upstream before switching the OS proxy, and is reverted on disable.
func (s *Server) EnableSystemProxyWithOptions(chainUpstream bool) (SystemProxyStatus, error) {
	if s.sysProxy == nil {
		return SystemProxyStatus{Supported: false, Platform: runtime.GOOS}, errors.New("system proxy manager not initialized")
	}
	if !s.IsRunning() {
		return s.GetSystemProxyStatus(), errors.New("start capture server before enabling system proxy")
	}
	port := s.Port()
	autoChainedNow := false
	if chainUpstream && s.upstreamStore != nil {
		origUpstreams, origBypass := s.sysProxy.DetectOriginalProxies(port)
		if chainCfg := origUpstreams.toAutoChainConfig(origBypass); chainCfg != nil {
			if _, err := s.upstreamStore.ActivateAutoChain(*chainCfg, port, GetLocalIPs()); err != nil {
				return s.GetSystemProxyStatus(), fmt.Errorf("chain original upstream proxy: %w", err)
			}
			autoChainedNow = true
		}
	}
	if err := s.sysProxy.Enable("127.0.0.1", port); err != nil {
		if autoChainedNow && s.upstreamStore != nil {
			if _, rErr := s.upstreamStore.RevertAutoChain(); rErr != nil {
				s.logErr("revert auto-chained upstream after system proxy enable error", rErr)
				return s.GetSystemProxyStatus(), fmt.Errorf("%w (also failed to revert auto-chained upstream: %v)", err, rErr)
			}
		}
		return s.GetSystemProxyStatus(), err
	}
	return s.sysProxy.Status(port, s.CA()), nil
}

// DisableSystemProxy restores the OS proxy to its backed-up pre-capture state (or turns it off),
// and reverts any auto-chained upstream proxy that was activated alongside system proxy mode.
func (s *Server) DisableSystemProxy() (SystemProxyStatus, error) {
	if s.sysProxy == nil {
		return SystemProxyStatus{Supported: false, Platform: runtime.GOOS}, nil
	}
	port := s.Port()
	if port <= 0 {
		port = 8899
	}
	if err := s.sysProxy.Disable(port); err != nil {
		return s.GetSystemProxyStatus(), err
	}
	if s.upstreamStore != nil {
		if _, err := s.upstreamStore.RevertAutoChain(); err != nil {
			s.logErr("revert auto-chained upstream config failed", err)
			return s.sysProxy.Status(port, s.CA()), fmt.Errorf("system proxy disabled, but failed to persist auto-chained upstream revert: %w", err)
		}
	}
	return s.sysProxy.Status(port, s.CA()), nil
}

// InstallLocalCA installs and trusts the currently active proxy CA certificate
// in the current user's desktop OS trust store (macOS login keychain / Windows CurrentUser Root).
func (s *Server) InstallLocalCA() (SystemProxyStatus, error) {
	ca := s.CA()
	if ca == nil {
		return s.GetSystemProxyStatus(), errors.New("CA not initialized")
	}
	pemData := ca.GetCACertPEM()
	if len(pemData) == 0 {
		return s.GetSystemProxyStatus(), errors.New("CA certificate PEM is empty")
	}

	tmpDir, err := os.MkdirTemp("", "adb_tool_local_ca_*")
	if err != nil {
		return s.GetSystemProxyStatus(), fmt.Errorf("create temp dir: %w", err)
	}
	defer os.RemoveAll(tmpDir)

	certPath := filepath.Join(tmpDir, "adb_tool_proxy_ca.crt")
	if err := os.WriteFile(certPath, pemData, 0600); err != nil {
		return s.GetSystemProxyStatus(), fmt.Errorf("write temp CA cert: %w", err)
	}

	if err := installLocalCACertFile(certPath); err != nil {
		return s.GetSystemProxyStatus(), err
	}
	return s.GetSystemProxyStatus(), nil
}

// RemoveLocalCA removes the currently active proxy CA certificate and its trust
// settings from the current user's desktop OS trust store.
func (s *Server) RemoveLocalCA() (SystemProxyStatus, error) {
	ca := s.CA()
	if ca == nil {
		return s.GetSystemProxyStatus(), errors.New("CA not initialized")
	}
	pemData := ca.GetCACertPEM()
	sha1Hex := caCertSHA1Hex(ca)
	if len(pemData) == 0 || sha1Hex == "" {
		return s.GetSystemProxyStatus(), errors.New("CA certificate data is empty")
	}

	tmpDir, err := os.MkdirTemp("", "adb_tool_local_ca_rm_*")
	if err != nil {
		return s.GetSystemProxyStatus(), fmt.Errorf("create temp dir: %w", err)
	}
	defer os.RemoveAll(tmpDir)

	certPath := filepath.Join(tmpDir, "adb_tool_proxy_ca.crt")
	if err := os.WriteFile(certPath, pemData, 0600); err != nil {
		return s.GetSystemProxyStatus(), fmt.Errorf("write temp CA cert: %w", err)
	}

	if err := removeLocalCACert(certPath, sha1Hex); err != nil {
		return s.GetSystemProxyStatus(), err
	}
	return s.GetSystemProxyStatus(), nil
}
