package proxy

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/http/httpproxy"
)

// ErrInvalidUpstreamConfig marks validation failures (HTTP 400) as distinct from
// persistence / I/O errors (HTTP 500).
var ErrInvalidUpstreamConfig = errors.New("invalid upstream proxy config")

// UpstreamEndpoint identifies a single upstream proxy endpoint (scheme + host + port)
// along with optional endpoint-scoped credentials so split HTTP/HTTPS routes never
// share credentials across different proxy servers.
type UpstreamEndpoint struct {
	Scheme   string `json:"scheme"` // "http" | "https" | "socks5"
	Host     string `json:"host"`
	Port     int    `json:"port"`
	Username string `json:"username,omitempty"`
	Password string `json:"password,omitempty"`
}

// Normalize canonicalizes an endpoint's scheme, host, port, and credentials.
func (e UpstreamEndpoint) Normalize() UpstreamEndpoint {
	norm := (UpstreamConfig{
		Scheme:   e.Scheme,
		Host:     e.Host,
		Port:     e.Port,
		Username: e.Username,
		Password: e.Password,
	}).Normalize()
	return UpstreamEndpoint{
		Scheme:   norm.Scheme,
		Host:     norm.Host,
		Port:     norm.Port,
		Username: norm.Username,
		Password: norm.Password,
	}
}

// Address formats the endpoint as "scheme://host:port" (empty when incomplete).
func (e UpstreamEndpoint) Address() string {
	norm := e.Normalize()
	if norm.Host == "" || norm.Port <= 0 {
		return ""
	}
	return fmt.Sprintf("%s://%s", norm.Scheme, net.JoinHostPort(norm.Host, strconv.Itoa(norm.Port)))
}

// Equal reports whether two endpoints refer to the same scheme, host, and port.
func (e UpstreamEndpoint) Equal(other UpstreamEndpoint) bool {
	a := e.Normalize()
	b := other.Normalize()
	return a.Scheme == b.Scheme && strings.EqualFold(a.Host, b.Host) && a.Port == b.Port
}

// UpstreamConfig configures an optional external upstream proxy (e.g. Clash, Surge,
// v2rayN, or a corporate HTTP/SOCKS5 proxy) that ADB Tool's MITM proxy chains to.
type UpstreamConfig struct {
	Enabled       bool              `json:"enabled"`
	Scheme        string            `json:"scheme"`                  // "http" | "https" | "socks5"
	Host          string            `json:"host"`                    // e.g. "127.0.0.1"
	Port          int               `json:"port"`                    // 1..65535
	HTTPEndpoint  *UpstreamEndpoint `json:"httpEndpoint,omitempty"`  // optional protocol-specific route for plain HTTP targets
	HTTPSEndpoint *UpstreamEndpoint `json:"httpsEndpoint,omitempty"` // optional protocol-specific route for HTTPS / CONNECT targets
	Username      string            `json:"username,omitempty"`      // optional auth username
	Password      string            `json:"password,omitempty"`      // optional auth password
	BypassHosts   string            `json:"bypassHosts,omitempty"`   // comma/semicolon-separated hosts, wildcards, or CIDRs
	BypassLocal   bool              `json:"bypassLocal"`             // skip localhost, private LAN IPs, and *.local
	AutoChained   bool              `json:"autoChained,omitempty"`   // true when auto-chained from OS system proxy on enable
}

// UpstreamCandidate describes an automatically detected local/system proxy candidate.
type UpstreamCandidate struct {
	Scheme    string `json:"scheme"` // "http" | "https" | "socks5"
	Host      string `json:"host"`
	Port      int    `json:"port"`
	Source    string `json:"source"` // "system_proxy" | "system_proxy_backup" | "env" | "local_port"
	Label     string `json:"label"`
	Reachable bool   `json:"reachable"`
}

// UpstreamTestResult reports reachability of a candidate upstream proxy.
type UpstreamTestResult struct {
	Reachable bool   `json:"reachable"`
	LatencyMs int64  `json:"latencyMs"`
	Error     string `json:"error,omitempty"`
}

func defaultUpstreamConfig() UpstreamConfig {
	return UpstreamConfig{
		Enabled:     false,
		Scheme:      "http",
		BypassLocal: true,
	}
}

// HasProtocolRoutes reports whether protocol-specific HTTP/HTTPS upstream routes are configured.
func (c UpstreamConfig) HasProtocolRoutes() bool {
	return c.HTTPEndpoint != nil || c.HTTPSEndpoint != nil
}

// Normalize trims and canonicalizes fields.
func (c UpstreamConfig) Normalize() UpstreamConfig {
	scheme := strings.ToLower(strings.TrimSpace(c.Scheme))
	switch scheme {
	case "http", "https", "socks5":
	case "socks", "socks5h":
		scheme = "socks5"
	default:
		scheme = "http"
	}
	c.Scheme = scheme

	host := strings.TrimSpace(c.Host)
	// Strip accidental scheme prefix if user pasted "http://127.0.0.1:7890" into Host.
	if strings.Contains(host, "://") {
		if u, err := url.Parse(host); err == nil && u.Hostname() != "" {
			if s := strings.ToLower(u.Scheme); s == "http" || s == "https" || s == "socks5" || s == "socks5h" || s == "socks" {
				if s == "socks" || s == "socks5h" {
					c.Scheme = "socks5"
				} else {
					c.Scheme = s
				}
			}
			host = u.Hostname()
			if c.Port <= 0 && u.Port() != "" {
				if p, err := strconv.Atoi(u.Port()); err == nil {
					c.Port = p
				}
			}
			if c.Username == "" && u.User != nil {
				c.Username = u.User.Username()
				if pwd, ok := u.User.Password(); ok {
					c.Password = pwd
				}
			}
		}
	} else if h, pStr, err := net.SplitHostPort(host); err == nil && h != "" {
		host = h
		if c.Port <= 0 {
			if p, pErr := strconv.Atoi(pStr); pErr == nil {
				c.Port = p
			}
		}
	}
	host = strings.Trim(host, "[]")
	c.Host = strings.TrimSpace(host)
	c.Username = strings.TrimSpace(c.Username)
	c.BypassHosts = strings.TrimSpace(c.BypassHosts)
	if c.Port < 0 {
		c.Port = 0
	}
	if c.Port > 65535 {
		c.Port = 65535
	}
	if c.HTTPEndpoint != nil {
		ep := c.HTTPEndpoint.Normalize()
		if ep.Host == "" && ep.Port <= 0 {
			c.HTTPEndpoint = nil
		} else {
			c.HTTPEndpoint = &ep
		}
	}
	if c.HTTPSEndpoint != nil {
		ep := c.HTTPSEndpoint.Normalize()
		if ep.Host == "" && ep.Port <= 0 {
			c.HTTPSEndpoint = nil
		} else {
			c.HTTPSEndpoint = &ep
		}
	}
	return c
}

// Address returns a safe display address without credentials (e.g. "http://127.0.0.1:7890"
// or "http=http://127.0.0.1:8080; https=http://127.0.0.1:8443").
func (c UpstreamConfig) Address() string {
	norm := c.Normalize()
	if norm.HasProtocolRoutes() {
		var parts []string
		if norm.HTTPEndpoint != nil {
			if addr := norm.HTTPEndpoint.Address(); addr != "" {
				parts = append(parts, "http="+addr)
			}
		}
		if norm.HTTPSEndpoint != nil {
			if addr := norm.HTTPSEndpoint.Address(); addr != "" {
				parts = append(parts, "https="+addr)
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "; ")
		}
	}
	if norm.Host == "" || norm.Port <= 0 {
		return ""
	}
	return fmt.Sprintf("%s://%s", norm.Scheme, net.JoinHostPort(norm.Host, strconv.Itoa(norm.Port)))
}

func buildProxyURL(scheme, host string, port int, username, password string) *url.URL {
	if host == "" || port <= 0 {
		return nil
	}
	u := &url.URL{
		Scheme: scheme,
		Host:   net.JoinHostPort(host, strconv.Itoa(port)),
	}
	if username != "" {
		if password != "" {
			u.User = url.UserPassword(username, password)
		} else {
			u.User = url.User(username)
		}
	}
	return u
}

// ProxyURL builds the default *url.URL for single-endpoint configs.
func (c UpstreamConfig) ProxyURL() *url.URL {
	norm := c.Normalize()
	return buildProxyURL(norm.Scheme, norm.Host, norm.Port, norm.Username, norm.Password)
}

func isHTTPSRequest(req *http.Request) bool {
	if req == nil {
		return true
	}
	if strings.EqualFold(req.Method, http.MethodConnect) {
		return true
	}
	if req.URL != nil {
		switch strings.ToLower(strings.TrimSpace(req.URL.Scheme)) {
		case "https", "wss":
			return true
		case "http", "ws":
			return false
		}
	}
	return false
}

// EndpointForRequest selects the upstream endpoint for [req], preserving split
// HTTP / HTTPS routes and endpoint-scoped credentials when configured.
// Returns nil when the protocol should go direct.
func (c UpstreamConfig) EndpointForRequest(req *http.Request) *UpstreamEndpoint {
	norm := c.Normalize()
	if norm.HasProtocolRoutes() {
		if isHTTPSRequest(req) {
			return norm.HTTPSEndpoint
		}
		return norm.HTTPEndpoint
	}
	if norm.Host == "" || norm.Port <= 0 {
		return nil
	}
	return &UpstreamEndpoint{
		Scheme:   norm.Scheme,
		Host:     norm.Host,
		Port:     norm.Port,
		Username: norm.Username,
		Password: norm.Password,
	}
}

func isSelfProxyTarget(host string, port int, selfPort int, lanIPs []string) bool {
	if selfPort <= 0 || port != selfPort {
		return false
	}
	h := strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
	if h == "" {
		return false
	}
	if h == "127.0.0.1" || h == "localhost" || h == "::1" || h == "0.0.0.0" {
		return true
	}
	if ip := net.ParseIP(h); ip != nil && ip.IsLoopback() {
		return true
	}
	for _, lan := range lanIPs {
		if strings.EqualFold(strings.TrimSpace(lan), h) {
			return true
		}
	}
	return false
}

func validateEndpoint(ep UpstreamEndpoint, selfPort int, lanIPs []string) error {
	if ep.Host == "" {
		return fmt.Errorf("%w: upstream proxy host is required", ErrInvalidUpstreamConfig)
	}
	if ep.Port <= 0 || ep.Port > 65535 {
		return fmt.Errorf("%w: upstream proxy port must be between 1 and 65535", ErrInvalidUpstreamConfig)
	}
	if isSelfProxyTarget(ep.Host, ep.Port, selfPort, lanIPs) {
		return fmt.Errorf("%w: upstream proxy %s:%d cannot point to ADB Tool's own listening port (%d)", ErrInvalidUpstreamConfig, ep.Host, ep.Port, selfPort)
	}
	return nil
}

// Validate checks host/port validity and rejects self-referencing proxy loops
// as well as ambiguous shared credentials across split HTTP/HTTPS routes.
func (c UpstreamConfig) Validate(selfPort int, lanIPs []string) error {
	norm := c.Normalize()
	if !norm.Enabled {
		return nil
	}
	if norm.HasProtocolRoutes() {
		if norm.Username != "" || norm.Password != "" {
			return fmt.Errorf("%w: shared username/password cannot be used with split HTTP/HTTPS routes; configure credentials per endpoint or switch to a single upstream", ErrInvalidUpstreamConfig)
		}
		if norm.HTTPEndpoint != nil {
			if err := validateEndpoint(*norm.HTTPEndpoint, selfPort, lanIPs); err != nil {
				return err
			}
		}
		if norm.HTTPSEndpoint != nil {
			if err := validateEndpoint(*norm.HTTPSEndpoint, selfPort, lanIPs); err != nil {
				return err
			}
		}
		if norm.Host != "" && norm.Port > 0 {
			if err := validateEndpoint(UpstreamEndpoint{Scheme: norm.Scheme, Host: norm.Host, Port: norm.Port}, selfPort, lanIPs); err != nil {
				return err
			}
		}
		return nil
	}
	return validateEndpoint(UpstreamEndpoint{Scheme: norm.Scheme, Host: norm.Host, Port: norm.Port}, selfPort, lanIPs)
}

func isPrivateOrLocalHost(host string) bool {
	h := strings.ToLower(strings.Trim(strings.TrimSpace(host), "[]"))
	if h == "" {
		return false
	}
	if h == "localhost" || strings.HasSuffix(h, ".localhost") || strings.HasSuffix(h, ".local") {
		return true
	}
	if ip := net.ParseIP(h); ip != nil {
		return ip.IsLoopback() || ip.IsPrivate() || ip.IsLinkLocalUnicast() || ip.IsLinkLocalMulticast()
	}
	return false
}

// ShouldBypass reports whether traffic to [targetHost] should connect directly instead of via upstream.
func (c UpstreamConfig) ShouldBypass(targetHost string) bool {
	h := strings.ToLower(strings.Trim(strings.TrimSpace(targetHost), "[]"))
	if h == "" {
		return false
	}
	// Strip port if present
	if splitHost, _, err := net.SplitHostPort(targetHost); err == nil && splitHost != "" {
		h = strings.ToLower(strings.Trim(strings.TrimSpace(splitHost), "[]"))
	} else if idx := strings.LastIndexByte(h, ':'); idx > 0 && !strings.Contains(h, "::") {
		if _, err := strconv.Atoi(h[idx+1:]); err == nil {
			h = h[:idx]
		}
	}

	// Never route magic certificate download domains through an external upstream.
	if h == "mitm.it" || h == "adb.tool" {
		return true
	}
	if c.BypassLocal && isPrivateOrLocalHost(h) {
		return true
	}
	if strings.TrimSpace(c.BypassHosts) == "" {
		return false
	}

	targetIP := net.ParseIP(h)
	parts := strings.FieldsFunc(c.BypassHosts, func(r rune) bool {
		return r == ',' || r == '，' || r == ';' || r == '；' || r == '\n' || r == '\r' || r == ' '
	})
	for _, raw := range parts {
		pat := strings.ToLower(strings.TrimSpace(raw))
		if pat == "" {
			continue
		}
		if pat == "<local>" {
			if !strings.Contains(h, ".") {
				return true
			}
			continue
		}
		if pat == "*" {
			return true
		}
		if strings.Contains(pat, "/") {
			if targetIP != nil {
				if _, cidr, err := net.ParseCIDR(pat); err == nil && cidr.Contains(targetIP) {
					return true
				}
			}
			continue
		}
		if strings.HasPrefix(pat, "*.") {
			bare := pat[2:]
			if bare != "" && (h == bare || strings.HasSuffix(h, "."+bare)) {
				return true
			}
			continue
		}
		if strings.HasPrefix(pat, ".") {
			bare := pat[1:]
			if bare != "" && (h == bare || strings.HasSuffix(h, pat)) {
				return true
			}
			continue
		}
		if h == pat {
			return true
		}
	}
	return false
}

// writeFileAtomic writes [data] to a temporary file in the target directory,
// fsyncs it, and atomically renames it over [path] so existing files are never
// truncated or corrupted on failure.
func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0755); err != nil {
		return fmt.Errorf("create directory %q: %w", dir, err)
	}
	tmp, err := os.CreateTemp(dir, ".adb-tool-tmp-*")
	if err != nil {
		return fmt.Errorf("create temp file in %q: %w", dir, err)
	}
	tmpPath := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpPath)
		}
	}()

	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("chmod temp file: %w", err)
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("write temp file: %w", err)
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("sync temp file: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("close temp file: %w", err)
	}
	if err := os.Rename(tmpPath, path); err != nil {
		return fmt.Errorf("replace %q: %w", path, err)
	}
	cleanup = false
	return nil
}

type persistedUpstreamState struct {
	Configured                *bool           `json:"configured,omitempty"`
	Config                    UpstreamConfig  `json:"config"`
	PrevBeforeChain           *UpstreamConfig `json:"prevBeforeChain,omitempty"`
	PrevConfiguredBeforeChain *bool           `json:"prevConfiguredBeforeChain,omitempty"`
}

// UpstreamStore persists and coordinates dynamic upstream proxy configuration.
type UpstreamStore struct {
	mu                        sync.RWMutex
	cfg                       UpstreamConfig
	configured                bool // false until user explicitly configures/disables upstream (preserves env proxy fallback)
	prevBeforeChain           *UpstreamConfig
	prevConfiguredBeforeChain bool
	file                      string
	everEnabled               bool
}

func NewUpstreamStore(storageDir string) *UpstreamStore {
	s := &UpstreamStore{
		cfg: defaultUpstreamConfig(),
	}
	if storageDir != "" {
		s.file = filepath.Join(storageDir, "upstream.json")
		s.load()
	}
	return s
}

func (s *UpstreamStore) load() {
	data, err := os.ReadFile(s.file)
	if err != nil {
		return
	}
	var state persistedUpstreamState
	if err := json.Unmarshal(data, &state); err == nil && (state.Configured != nil || state.Config.Scheme != "" || state.Config.Host != "" || state.Config.Port > 0 || state.Config.BypassLocal || state.Config.HasProtocolRoutes() || state.PrevBeforeChain != nil) {
		s.cfg = state.Config.Normalize()
		if state.Configured != nil {
			s.configured = *state.Configured
		} else {
			// Existing file created by an explicit user action in a previous version.
			s.configured = true
		}
		if state.PrevBeforeChain != nil {
			prev := state.PrevBeforeChain.Normalize()
			s.prevBeforeChain = &prev
		}
		if state.PrevConfiguredBeforeChain != nil {
			s.prevConfiguredBeforeChain = *state.PrevConfiguredBeforeChain
		} else if s.prevBeforeChain != nil {
			s.prevConfiguredBeforeChain = s.prevBeforeChain.Enabled || s.prevBeforeChain.Host != "" || s.prevBeforeChain.Port > 0
		}
		if s.cfg.Enabled {
			s.everEnabled = true
		}
		return
	}
	var legacy UpstreamConfig
	if err := json.Unmarshal(data, &legacy); err == nil {
		s.cfg = legacy.Normalize()
		s.configured = true
		if s.cfg.Enabled {
			s.everEnabled = true
		}
	}
}

func (s *UpstreamStore) saveLocked() error {
	if s.file == "" {
		return nil
	}
	configured := s.configured
	state := persistedUpstreamState{
		Configured:      &configured,
		Config:          s.cfg,
		PrevBeforeChain: s.prevBeforeChain,
	}
	if s.prevBeforeChain != nil {
		prevConf := s.prevConfiguredBeforeChain
		state.PrevConfiguredBeforeChain = &prevConf
	}
	data, err := json.MarshalIndent(state, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal upstream proxy config: %w", err)
	}
	if err := writeFileAtomic(s.file, data, 0600); err != nil {
		return fmt.Errorf("persist upstream proxy config: %w", err)
	}
	return nil
}

func (s *UpstreamStore) Get() UpstreamConfig {
	if s == nil {
		return defaultUpstreamConfig()
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.cfg
}

// IsExplicitlyConfigured reports whether the user has explicitly saved an upstream
// setting (either enabling a proxy or explicitly turning upstream off).
func (s *UpstreamStore) IsExplicitlyConfigured() bool {
	if s == nil {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.configured
}

// ShouldUseSeparateClient reports whether flows should use go-mitmproxy's pooled
// client so live upstream enable/disable/switch never reuses stale pinned ServerConns.
func (s *UpstreamStore) ShouldUseSeparateClient() bool {
	if s == nil {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.cfg.Enabled || s.everEnabled
}

func sameOptionalEndpoint(a, b *UpstreamEndpoint) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return a.Equal(*b)
}

func sameAutoChainEndpoints(cur, next UpstreamConfig) bool {
	return cur.Scheme == next.Scheme &&
		strings.EqualFold(cur.Host, next.Host) &&
		cur.Port == next.Port &&
		sameOptionalEndpoint(cur.HTTPEndpoint, next.HTTPEndpoint) &&
		sameOptionalEndpoint(cur.HTTPSEndpoint, next.HTTPSEndpoint)
}

// Set validates and applies a user upstream proxy configuration.
// If the current config is auto-chained and the caller keeps the auto-chained
// endpoints intact (e.g. only updating bypass settings), the split routes and
// pre-chain restore snapshot are preserved until the user switches endpoints
// or disables upstream.
func (s *UpstreamStore) Set(cfg UpstreamConfig, selfPort int, lanIPs []string) (UpstreamConfig, error) {
	norm := cfg.Normalize()
	if err := norm.Validate(selfPort, lanIPs); err != nil {
		return s.Get(), err
	}
	if s == nil {
		norm.AutoChained = false
		return norm, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	prevCfg := s.cfg
	prevConfigured := s.configured
	prevBeforeChain := s.prevBeforeChain
	prevConfiguredBeforeChain := s.prevConfiguredBeforeChain
	prevEverEnabled := s.everEnabled

	keepAutoChain := s.cfg.AutoChained && norm.AutoChained && norm.Enabled && sameAutoChainEndpoints(s.cfg, norm)
	if !keepAutoChain {
		norm.AutoChained = false
		s.prevBeforeChain = nil
		s.prevConfiguredBeforeChain = false
	}

	s.cfg = norm
	s.configured = true
	if norm.Enabled {
		s.everEnabled = true
	}
	if err := s.saveLocked(); err != nil {
		s.cfg = prevCfg
		s.configured = prevConfigured
		s.prevBeforeChain = prevBeforeChain
		s.prevConfiguredBeforeChain = prevConfiguredBeforeChain
		s.everEnabled = prevEverEnabled
		return prevCfg, err
	}
	return norm, nil
}

// ActivateAutoChain enables an auto-chained upstream proxy derived from the OS system proxy,
// preserving the user's prior manual upstream config so DisableSystemProxy can restore it.
func (s *UpstreamStore) ActivateAutoChain(cfg UpstreamConfig, selfPort int, lanIPs []string) (UpstreamConfig, error) {
	norm := cfg.Normalize()
	norm.Enabled = true
	norm.AutoChained = true
	if err := norm.Validate(selfPort, lanIPs); err != nil {
		return s.Get(), err
	}
	if s == nil {
		return norm, nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	prevCfg := s.cfg
	prevConfigured := s.configured
	prevBeforeChain := s.prevBeforeChain
	prevConfiguredBeforeChain := s.prevConfiguredBeforeChain
	prevEverEnabled := s.everEnabled

	if !s.cfg.AutoChained && s.prevBeforeChain == nil {
		prev := s.cfg
		s.prevBeforeChain = &prev
		s.prevConfiguredBeforeChain = s.configured
	}
	s.cfg = norm
	s.configured = true
	s.everEnabled = true
	if err := s.saveLocked(); err != nil {
		s.cfg = prevCfg
		s.configured = prevConfigured
		s.prevBeforeChain = prevBeforeChain
		s.prevConfiguredBeforeChain = prevConfiguredBeforeChain
		s.everEnabled = prevEverEnabled
		return prevCfg, err
	}
	return norm, nil
}

// RevertAutoChain restores the prior manual upstream config if the active upstream was
// auto-chained from OS system proxy enablement. Manual user configs are left untouched.
// If persisting the reverted config fails, in-memory state is rolled back so callers can retry.
func (s *UpstreamStore) RevertAutoChain() (UpstreamConfig, error) {
	if s == nil {
		return defaultUpstreamConfig(), nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.cfg.AutoChained {
		return s.cfg, nil
	}
	prevCfg := s.cfg
	prevConfigured := s.configured
	prevBeforeChain := s.prevBeforeChain
	prevConfiguredBeforeChain := s.prevConfiguredBeforeChain

	if s.prevBeforeChain != nil {
		s.cfg = s.prevBeforeChain.Normalize()
		s.cfg.AutoChained = false
		s.configured = s.prevConfiguredBeforeChain
		s.prevBeforeChain = nil
		s.prevConfiguredBeforeChain = false
	} else {
		s.cfg = defaultUpstreamConfig()
		s.configured = false
	}
	if err := s.saveLocked(); err != nil {
		s.cfg = prevCfg
		s.configured = prevConfigured
		s.prevBeforeChain = prevBeforeChain
		s.prevConfiguredBeforeChain = prevConfiguredBeforeChain
		return prevCfg, err
	}
	return s.cfg, nil
}

func resolveEnvProxyURL(req *http.Request, selfPort int, lanIPs []string) (*url.URL, error) {
	if req == nil {
		return nil, nil
	}
	targetHost := ""
	if req.URL != nil && req.URL.Host != "" {
		targetHost = req.URL.Host
	} else if req.Host != "" {
		targetHost = req.Host
	}
	if targetHost == "" {
		return nil, nil
	}
	hostOnly := strings.ToLower(strings.Trim(strings.TrimSpace(targetHost), "[]"))
	if h, _, err := net.SplitHostPort(targetHost); err == nil && h != "" {
		hostOnly = strings.ToLower(strings.Trim(strings.TrimSpace(h), "[]"))
	}
	if hostOnly == "mitm.it" || hostOnly == "adb.tool" {
		return nil, nil
	}

	scheme := "http"
	if req.URL != nil && req.URL.Scheme != "" {
		scheme = strings.ToLower(strings.TrimSpace(req.URL.Scheme))
	} else if strings.EqualFold(req.Method, http.MethodConnect) {
		scheme = "https"
	}

	envCfg := httpproxy.FromEnvironment()
	if scheme == "http" && strings.TrimSpace(envCfg.HTTPProxy) == "" && strings.TrimSpace(envCfg.HTTPSProxy) != "" {
		// Preserve legacy go-mitmproxy fallback where setting ONLY HTTPS_PROXY
		// also routed plain HTTP requests, while keeping scheme="http" so
		// port-scoped NO_PROXY rules (e.g. intranet.example:80) still match.
		envCfg = &httpproxy.Config{
			HTTPProxy:  envCfg.HTTPSProxy,
			HTTPSProxy: envCfg.HTTPSProxy,
			NoProxy:    envCfg.NoProxy,
			CGI:        envCfg.CGI,
		}
	}
	proxyURL, err := envCfg.ProxyFunc()(&url.URL{
		Scheme: scheme,
		Host:   targetHost,
	})
	if err != nil || proxyURL == nil {
		return proxyURL, err
	}
	if p, pErr := strconv.Atoi(proxyURL.Port()); pErr == nil && isSelfProxyTarget(proxyURL.Hostname(), p, selfPort, lanIPs) {
		return nil, nil
	}
	return proxyURL, nil
}

// ProxyFunc returns a dynamic go-mitmproxy SetUpstreamProxy callback without a bridge.
func (s *UpstreamStore) ProxyFunc(portFn func() int, lanIPsFn func() []string) func(*http.Request) (*url.URL, error) {
	return s.ProxyFuncWithBridge(portFn, lanIPsFn, nil)
}

// ProxyFuncWithBridge returns a dynamic go-mitmproxy SetUpstreamProxy callback.
//
// Routing precedence:
//  1. When upstream is enabled: bypass rules -> protocol-matched endpoint -> self-loop guard -> bridge (if needed).
//  2. When upstream is explicitly disabled (configured == true): direct (nil, nil).
//  3. When upstream has never been configured (configured == false): preserve legacy
//     HTTP_PROXY / HTTPS_PROXY / NO_PROXY environment variable routing (with self-loop guard & bridge).
func (s *UpstreamStore) ProxyFuncWithBridge(
	portFn func() int,
	lanIPsFn func() []string,
	bridge *UpstreamBridge,
) func(*http.Request) (*url.URL, error) {
	return func(req *http.Request) (*url.URL, error) {
		selfPort := 0
		if portFn != nil {
			selfPort = portFn()
		}
		var lanIPs []string
		if lanIPsFn != nil {
			lanIPs = lanIPsFn()
		}

		s.mu.RLock()
		cfg := s.cfg
		configured := s.configured
		s.mu.RUnlock()

		if !cfg.Enabled {
			if configured {
				return nil, nil
			}
			envURL, err := resolveEnvProxyURL(req, selfPort, lanIPs)
			if err != nil || envURL == nil {
				return envURL, err
			}
			if bridge != nil {
				return bridge.RouteURL(envURL)
			}
			return envURL, nil
		}

		if req != nil {
			targetHost := ""
			if req.URL != nil && req.URL.Host != "" {
				targetHost = req.URL.Host
			} else if req.Host != "" {
				targetHost = req.Host
			}
			if targetHost != "" && cfg.ShouldBypass(targetHost) {
				return nil, nil
			}
		}

		ep := cfg.EndpointForRequest(req)
		if ep == nil || ep.Host == "" || ep.Port <= 0 {
			return nil, nil
		}
		if isSelfProxyTarget(ep.Host, ep.Port, selfPort, lanIPs) {
			return nil, nil
		}

		targetURL := buildProxyURL(ep.Scheme, ep.Host, ep.Port, ep.Username, ep.Password)
		if targetURL == nil {
			return nil, nil
		}
		if bridge != nil {
			return bridge.RouteURL(targetURL)
		}
		return targetURL, nil
	}
}

func dialUpstreamTCP(ctx context.Context, host string, port int, timeout time.Duration) (time.Duration, error) {
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	d := net.Dialer{Timeout: timeout}
	start := time.Now()
	conn, err := d.DialContext(ctx, "tcp", addr)
	elapsed := time.Since(start)
	if err != nil {
		return elapsed, err
	}
	_ = conn.Close()
	return elapsed, nil
}

func dialUpstreamHTTPS(ctx context.Context, host string, port int, timeout time.Duration, rootCAs *x509.CertPool) (time.Duration, error) {
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	dialCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	d := net.Dialer{Timeout: timeout}
	start := time.Now()
	conn, err := d.DialContext(dialCtx, "tcp", addr)
	if err != nil {
		return time.Since(start), err
	}
	tlsConn := tls.Client(conn, &tls.Config{
		ServerName:         host,
		RootCAs:            rootCAs,
		InsecureSkipVerify: false,
	})
	err = tlsConn.HandshakeContext(dialCtx)
	elapsed := time.Since(start)
	_ = tlsConn.Close()
	return elapsed, err
}

// TestUpstreamConnectivity validates [cfg] and performs a reachability check
// (including strict TLS certificate & hostname verification for https:// upstreams).
func TestUpstreamConnectivity(ctx context.Context, cfg UpstreamConfig, selfPort int, lanIPs []string) UpstreamTestResult {
	return testUpstreamConnectivityWithRoots(ctx, cfg, selfPort, lanIPs, nil)
}

func testUpstreamConnectivityWithRoots(ctx context.Context, cfg UpstreamConfig, selfPort int, lanIPs []string, rootCAs *x509.CertPool) UpstreamTestResult {
	norm := cfg.Normalize()
	norm.Enabled = true
	if err := norm.Validate(selfPort, lanIPs); err != nil {
		return UpstreamTestResult{Reachable: false, Error: err.Error()}
	}
	var elapsed time.Duration
	var err error
	if norm.Scheme == "https" {
		elapsed, err = dialUpstreamHTTPS(ctx, norm.Host, norm.Port, 3*time.Second, rootCAs)
	} else {
		elapsed, err = dialUpstreamTCP(ctx, norm.Host, norm.Port, 2*time.Second)
	}
	if err != nil {
		return UpstreamTestResult{
			Reachable: false,
			LatencyMs: elapsed.Milliseconds(),
			Error:     err.Error(),
		}
	}
	ms := elapsed.Milliseconds()
	if ms < 1 {
		ms = 1
	}
	return UpstreamTestResult{
		Reachable: true,
		LatencyMs: ms,
	}
}

type knownLocalProxyPort struct {
	Port   int
	Scheme string
	Label  string
}

var commonLocalProxyPorts = []knownLocalProxyPort{
	{Port: 7897, Scheme: "http", Label: "Clash Verge / Mihomo (7897)"},
	{Port: 7890, Scheme: "http", Label: "Clash / ClashX (7890)"},
	{Port: 6152, Scheme: "http", Label: "Surge HTTP (6152)"},
	{Port: 10809, Scheme: "http", Label: "v2rayN HTTP (10809)"},
	{Port: 1087, Scheme: "http", Label: "V2RayU / ShadowsocksX-NG (1087)"},
	{Port: 2080, Scheme: "http", Label: "Sing-box / Nekoray (2080)"},
	{Port: 7891, Scheme: "socks5", Label: "Clash SOCKS5 (7891)"},
	{Port: 6153, Scheme: "socks5", Label: "Surge SOCKS5 (6153)"},
	{Port: 10808, Scheme: "socks5", Label: "v2rayN SOCKS5 (10808)"},
	{Port: 1080, Scheme: "socks5", Label: "Local SOCKS5 (1080)"},
}

func parseProxyURLCandidate(raw string, source, label string) *UpstreamCandidate {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil
	}
	if !strings.Contains(s, "://") {
		s = "http://" + s
	}
	u, err := url.Parse(s)
	if err != nil {
		return nil
	}
	host := strings.TrimSpace(u.Hostname())
	port, err := strconv.Atoi(u.Port())
	if host == "" || err != nil || port <= 0 || port > 65535 {
		return nil
	}
	scheme := strings.ToLower(strings.TrimSpace(u.Scheme))
	switch scheme {
	case "http", "https", "socks5":
	case "socks", "socks5h":
		scheme = "socks5"
	default:
		return nil
	}
	return &UpstreamCandidate{
		Scheme: scheme,
		Host:   host,
		Port:   port,
		Source: source,
		Label:  label,
	}
}

func detectEnvProxyCandidates() []UpstreamCandidate {
	envKeys := []struct {
		key   string
		label string
	}{
		{"HTTPS_PROXY", "Env HTTPS_PROXY"},
		{"https_proxy", "Env https_proxy"},
		{"HTTP_PROXY", "Env HTTP_PROXY"},
		{"http_proxy", "Env http_proxy"},
		{"ALL_PROXY", "Env ALL_PROXY"},
		{"all_proxy", "Env all_proxy"},
	}
	var out []UpstreamCandidate
	for _, ek := range envKeys {
		val := strings.TrimSpace(os.Getenv(ek.key))
		if val == "" {
			continue
		}
		if cand := parseProxyURLCandidate(val, "env", ek.label); cand != nil {
			out = append(out, *cand)
		}
	}
	return out
}

// DetectUpstreamCandidates inspects OS system proxy (or backup), environment variables,
// and common local proxy ports, excluding ADB Tool's own listening port.
func DetectUpstreamCandidates(
	ctx context.Context,
	selfPort int,
	lanIPs []string,
	sysCandidates []UpstreamCandidate,
	probeCommonPorts bool,
) []UpstreamCandidate {
	var raw []UpstreamCandidate
	raw = append(raw, sysCandidates...)
	raw = append(raw, detectEnvProxyCandidates()...)

	seen := make(map[string]struct{})
	var candidates []UpstreamCandidate
	addIfUnique := func(c UpstreamCandidate) {
		if c.Host == "" || c.Port <= 0 || isSelfProxyTarget(c.Host, c.Port, selfPort, lanIPs) {
			return
		}
		key := fmt.Sprintf("%s://%s:%d", strings.ToLower(c.Scheme), strings.ToLower(c.Host), c.Port)
		if _, ok := seen[key]; ok {
			return
		}
		seen[key] = struct{}{}
		candidates = append(candidates, c)
	}

	for _, c := range raw {
		addIfUnique(c)
	}

	// Probe reachability of system/env candidates concurrently.
	var wg sync.WaitGroup
	for i := range candidates {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			_, err := dialUpstreamTCP(ctx, candidates[idx].Host, candidates[idx].Port, 150*time.Millisecond)
			candidates[idx].Reachable = err == nil
		}(i)
	}

	// Concurrently probe common local proxy ports (only keep reachable ones).
	portHits := make([]*UpstreamCandidate, len(commonLocalProxyPorts))
	if probeCommonPorts {
		for i, kp := range commonLocalProxyPorts {
			if isSelfProxyTarget("127.0.0.1", kp.Port, selfPort, lanIPs) {
				continue
			}
			wg.Add(1)
			go func(idx int, item knownLocalProxyPort) {
				defer wg.Done()
				if _, err := dialUpstreamTCP(ctx, "127.0.0.1", item.Port, 120*time.Millisecond); err == nil {
					portHits[idx] = &UpstreamCandidate{
						Scheme:    item.Scheme,
						Host:      "127.0.0.1",
						Port:      item.Port,
						Source:    "local_port",
						Label:     item.Label,
						Reachable: true,
					}
				}
			}(i, kp)
		}
	}
	wg.Wait()

	for _, hit := range portHits {
		if hit != nil {
			// Avoid duplicating a port already discovered from system proxy or env on loopback.
			dupHostPort := false
			for _, existing := range candidates {
				if existing.Port == hit.Port && (existing.Host == "127.0.0.1" || strings.EqualFold(existing.Host, "localhost")) {
					dupHostPort = true
					break
				}
			}
			if !dupHostPort {
				addIfUnique(*hit)
			}
		}
	}

	return candidates
}
