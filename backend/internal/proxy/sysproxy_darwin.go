//go:build darwin

package proxy

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
)

var darwinRequiredBypass = []string{"localhost", "127.0.0.1", "::1", "*.local"}

func parseDefaultRouteInterface(routeOutput string) string {
	for _, line := range strings.Split(routeOutput, "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(trimmed, "interface:") {
			return strings.TrimSpace(strings.TrimPrefix(trimmed, "interface:"))
		}
	}
	return ""
}

func parseNetworkServiceForDevice(orderOutput string, device string) string {
	device = strings.TrimSpace(device)
	if device == "" {
		return ""
	}
	target := "Device: " + device + ")"
	var lastService string
	for _, rawLine := range strings.Split(orderOutput, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		if strings.HasPrefix(line, "(") && !strings.HasPrefix(line, "(Hardware Port:") {
			// e.g. "(1) Ethernet" or "(*) Disabled Service"
			closeIdx := strings.IndexByte(line, ')')
			if closeIdx > 0 && closeIdx < len(line)-1 {
				prefix := line[1:closeIdx]
				if prefix == "*" {
					lastService = ""
				} else {
					lastService = strings.TrimSpace(line[closeIdx+1:])
				}
			}
			continue
		}
		if strings.HasPrefix(line, "(Hardware Port:") && strings.Contains(line, target) {
			if lastService != "" {
				return lastService
			}
		}
	}
	return ""
}

func parseNetworksetupProxyOutput(output string) (enabled bool, host string, port int) {
	for _, rawLine := range strings.Split(output, "\n") {
		line := strings.TrimSpace(rawLine)
		switch {
		case strings.HasPrefix(line, "Enabled:"):
			val := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(line, "Enabled:")))
			enabled = val == "yes" || val == "1" || val == "true"
		case strings.HasPrefix(line, "Server:"):
			host = strings.TrimSpace(strings.TrimPrefix(line, "Server:"))
		case strings.HasPrefix(line, "Port:"):
			p, _ := strconv.Atoi(strings.TrimSpace(strings.TrimPrefix(line, "Port:")))
			port = p
		}
	}
	return enabled, host, port
}

func detectActiveDarwinNetworkService() (string, error) {
	routeOut, err := exec.Command("route", "-n", "get", "default").CombinedOutput()
	if err == nil {
		iface := parseDefaultRouteInterface(string(routeOut))
		if iface != "" {
			orderOut, err2 := exec.Command("networksetup", "-listnetworkserviceorder").CombinedOutput()
			if err2 == nil {
				if svc := parseNetworkServiceForDevice(string(orderOut), iface); svc != "" {
					return svc, nil
				}
			}
		}
	}

	// Fallback: pick first enabled service, preferring Wi-Fi / Ethernet.
	listOut, err := exec.Command("networksetup", "-listallnetworkservices").CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("list network services: %w (%s)", err, strings.TrimSpace(string(listOut)))
	}
	var candidates []string
	for _, rawLine := range strings.Split(string(listOut), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "An asterisk") || strings.HasPrefix(line, "*") {
			continue
		}
		candidates = append(candidates, line)
	}
	for _, pref := range []string{"Wi-Fi", "Ethernet"} {
		for _, c := range candidates {
			if strings.EqualFold(c, pref) {
				return c, nil
			}
		}
	}
	if len(candidates) > 0 {
		return candidates[0], nil
	}
	return "", fmt.Errorf("no active macOS network service found")
}

func getDarwinProxyState(service string) (sysProxySnapshot, error) {
	snap := sysProxySnapshot{ServiceName: service}
	if out, err := exec.Command("networksetup", "-getwebproxy", service).CombinedOutput(); err == nil {
		snap.WebEnabled, snap.WebHost, snap.WebPort = parseNetworksetupProxyOutput(string(out))
	} else {
		return snap, fmt.Errorf("getwebproxy %q: %w (%s)", service, err, strings.TrimSpace(string(out)))
	}
	if out, err := exec.Command("networksetup", "-getsecurewebproxy", service).CombinedOutput(); err == nil {
		snap.SecureEnabled, snap.SecureHost, snap.SecurePort = parseNetworksetupProxyOutput(string(out))
	}
	if out, err := exec.Command("networksetup", "-getproxybypassdomains", service).CombinedOutput(); err == nil {
		text := strings.TrimSpace(string(out))
		if text != "" && !strings.Contains(text, "There aren't any bypass domains") {
			for _, line := range strings.Split(text, "\n") {
				if d := strings.TrimSpace(line); d != "" {
					snap.BypassDomains = append(snap.BypassDomains, d)
				}
			}
		}
	}
	return snap, nil
}

func (m *SystemProxyManager) Status(expectedPort int, ca *CA) SystemProxyStatus {
	m.mu.Lock()
	backup := m.loadBackupLocked()
	m.mu.Unlock()

	status := SystemProxyStatus{
		Supported:     true,
		ManagedByTool: backup != nil,
		Host:          "127.0.0.1",
		Port:          expectedPort,
		Platform:      runtime.GOOS,
		CATrusted:     isLocalCATrusted(ca),
	}

	service := ""
	if backup != nil && backup.ServiceName != "" {
		service = backup.ServiceName
	} else if detected, err := detectActiveDarwinNetworkService(); err == nil {
		service = detected
	}
	status.ServiceName = service
	if service == "" {
		return status
	}

	cur, err := getDarwinProxyState(service)
	if err != nil {
		return status
	}
	if cur.WebEnabled && cur.WebHost != "" && cur.WebPort > 0 {
		status.CurrentProxy = fmt.Sprintf("%s:%d", cur.WebHost, cur.WebPort)
	} else if cur.SecureEnabled && cur.SecureHost != "" && cur.SecurePort > 0 {
		status.CurrentProxy = fmt.Sprintf("%s:%d", cur.SecureHost, cur.SecurePort)
	}
	webMatch := cur.WebEnabled && isLocalProxyMatch(cur.WebHost, cur.WebPort, expectedPort)
	secureMatch := cur.SecureEnabled && isLocalProxyMatch(cur.SecureHost, cur.SecurePort, expectedPort)
	status.Enabled = webMatch && secureMatch
	return status
}

func (m *SystemProxyManager) Enable(host string, port int) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	service, err := detectActiveDarwinNetworkService()
	if err != nil {
		return err
	}

	cur, err := getDarwinProxyState(service)
	if err != nil {
		return err
	}

	// Only take a backup snapshot when not already managed by us, so we preserve
	// the original user config (e.g. off, or Clash/company proxy).
	if m.loadBackupLocked() == nil {
		m.saveBackupLocked(&cur)
	}

	portStr := strconv.Itoa(port)
	if out, err := exec.Command("networksetup", "-setwebproxy", service, host, portStr).CombinedOutput(); err != nil {
		return fmt.Errorf("set HTTP proxy on %q: %w (%s)", service, err, strings.TrimSpace(string(out)))
	}
	if out, err := exec.Command("networksetup", "-setsecurewebproxy", service, host, portStr).CombinedOutput(); err != nil {
		return fmt.Errorf("set HTTPS proxy on %q: %w (%s)", service, err, strings.TrimSpace(string(out)))
	}
	_, _ = exec.Command("networksetup", "-setwebproxystate", service, "on").CombinedOutput()
	_, _ = exec.Command("networksetup", "-setsecurewebproxystate", service, "on").CombinedOutput()

	bypass := mergeBypassDomains(cur.BypassDomains, darwinRequiredBypass)
	args := append([]string{"-setproxybypassdomains", service}, bypass...)
	_, _ = exec.Command("networksetup", args...).CombinedOutput()
	return nil
}

func (m *SystemProxyManager) Disable(expectedPort int) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	backup := m.loadBackupLocked()
	service := ""
	if backup != nil && backup.ServiceName != "" {
		service = backup.ServiceName
	} else {
		detected, err := detectActiveDarwinNetworkService()
		if err != nil {
			return err
		}
		service = detected
	}

	if backup != nil {
		// Restore HTTP proxy
		if backup.WebEnabled && backup.WebHost != "" && backup.WebPort > 0 && !isLocalProxyMatch(backup.WebHost, backup.WebPort, expectedPort) {
			_, _ = exec.Command("networksetup", "-setwebproxy", service, backup.WebHost, strconv.Itoa(backup.WebPort)).CombinedOutput()
			_, _ = exec.Command("networksetup", "-setwebproxystate", service, "on").CombinedOutput()
		} else {
			_, _ = exec.Command("networksetup", "-setwebproxystate", service, "off").CombinedOutput()
		}
		// Restore HTTPS proxy
		if backup.SecureEnabled && backup.SecureHost != "" && backup.SecurePort > 0 && !isLocalProxyMatch(backup.SecureHost, backup.SecurePort, expectedPort) {
			_, _ = exec.Command("networksetup", "-setsecurewebproxy", service, backup.SecureHost, strconv.Itoa(backup.SecurePort)).CombinedOutput()
			_, _ = exec.Command("networksetup", "-setsecurewebproxystate", service, "on").CombinedOutput()
		} else {
			_, _ = exec.Command("networksetup", "-setsecurewebproxystate", service, "off").CombinedOutput()
		}
		// Restore bypass domains
		if len(backup.BypassDomains) > 0 {
			args := append([]string{"-setproxybypassdomains", service}, backup.BypassDomains...)
			_, _ = exec.Command("networksetup", args...).CombinedOutput()
		}
		m.clearBackupLocked()
		return nil
	}

	// No backup snapshot: only disable if currently pointing to our proxy
	cur, err := getDarwinProxyState(service)
	if err != nil {
		return err
	}
	if cur.WebEnabled && isLocalProxyMatch(cur.WebHost, cur.WebPort, expectedPort) {
		_, _ = exec.Command("networksetup", "-setwebproxystate", service, "off").CombinedOutput()
	}
	if cur.SecureEnabled && isLocalProxyMatch(cur.SecureHost, cur.SecurePort, expectedPort) {
		_, _ = exec.Command("networksetup", "-setsecurewebproxystate", service, "off").CombinedOutput()
	}
	return nil
}

func isLocalCATrusted(ca *CA) bool {
	if ca == nil {
		return false
	}
	pemData := ca.GetCACertPEM()
	if len(pemData) == 0 {
		return false
	}
	tmpDir, err := os.MkdirTemp("", "adb_tool_ca_check_*")
	if err != nil {
		return false
	}
	defer os.RemoveAll(tmpDir)

	certPath := filepath.Join(tmpDir, "ca.crt")
	if err := os.WriteFile(certPath, pemData, 0600); err != nil {
		return false
	}
	// Check whether the cert is installed and trusted in user/system keychains.
	cmd := exec.Command("security", "verify-cert", "-c", certPath)
	return cmd.Run() == nil
}

func installLocalCACertFile(certPath string) error {
	home, err := os.UserHomeDir()
	if err != nil {
		return fmt.Errorf("resolve user home dir: %w", err)
	}
	loginKeychain := filepath.Join(home, "Library", "Keychains", "login.keychain-db")
	// Omitting -d installs into the current user's login keychain & trust settings
	// (prompts via native macOS Touch ID / password dialog, no sudo required).
	out, err := exec.Command(
		"security", "add-trusted-cert",
		"-r", "trustRoot",
		"-k", loginKeychain,
		certPath,
	).CombinedOutput()
	if err != nil {
		return fmt.Errorf("trust CA in macOS Keychain failed: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func removeLocalCACert(certPath string, sha1Hex string) error {
	home, err := os.UserHomeDir()
	if err != nil {
		return fmt.Errorf("resolve user home dir: %w", err)
	}
	loginKeychain := filepath.Join(home, "Library", "Keychains", "login.keychain-db")

	// 1. Remove user trust setting for this cert (prompts via Touch ID / password if present).
	trustOut, trustErr := exec.Command(
		"security", "remove-trusted-cert",
		certPath,
	).CombinedOutput()

	// 2. Delete the certificate itself from the user's login keychain by exact SHA-1 hash.
	delOut, delErr := exec.Command(
		"security", "delete-certificate",
		"-Z", sha1Hex,
		loginKeychain,
	).CombinedOutput()

	// If deletion failed and certificate wasn't simply missing, surface a clear error.
	if delErr != nil {
		delMsg := strings.TrimSpace(string(delOut))
		notFound := strings.Contains(strings.ToLower(delMsg), "could not be found")
		if !notFound {
			return fmt.Errorf("delete CA from macOS Keychain failed: %w (%s)", delErr, delMsg)
		}
		if trustErr != nil {
			trustMsg := strings.TrimSpace(string(trustOut))
			if !strings.Contains(strings.ToLower(trustMsg), "not found") {
				return fmt.Errorf("remove CA trust failed: %w (%s)", trustErr, trustMsg)
			}
		}
	}
	return nil
}
