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
	BypassDomains []string `json:"bypassDomains,omitempty"`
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

func (m *SystemProxyManager) saveBackupLocked(snap *sysProxySnapshot) {
	if m.backupPath == "" || snap == nil {
		return
	}
	data, err := json.MarshalIndent(snap, "", "  ")
	if err != nil {
		return
	}
	_ = os.WriteFile(m.backupPath, data, 0600)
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

// EnableSystemProxy configures the OS HTTP/HTTPS proxy to point at 127.0.0.1:<port>.
func (s *Server) EnableSystemProxy() (SystemProxyStatus, error) {
	if s.sysProxy == nil {
		return SystemProxyStatus{Supported: false, Platform: runtime.GOOS}, errors.New("system proxy manager not initialized")
	}
	if !s.IsRunning() {
		return s.GetSystemProxyStatus(), errors.New("start capture server before enabling system proxy")
	}
	port := s.Port()
	if err := s.sysProxy.Enable("127.0.0.1", port); err != nil {
		return s.GetSystemProxyStatus(), err
	}
	return s.sysProxy.Status(port, s.CA()), nil
}

// DisableSystemProxy restores the OS proxy to its backed-up pre-capture state (or turns it off).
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
