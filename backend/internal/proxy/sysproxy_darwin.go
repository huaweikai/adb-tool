//go:build darwin

package proxy

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
)

var (
	darwinRequiredBypass = []string{"localhost", "127.0.0.1", "::1", "*.local"}
	runDarwinCmd         = func(name string, args ...string) ([]byte, error) {
		return exec.Command(name, args...).CombinedOutput()
	}
)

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
	routeOut, err := runDarwinCmd("route", "-n", "get", "default")
	if err == nil {
		iface := parseDefaultRouteInterface(string(routeOut))
		if iface != "" {
			orderOut, err2 := runDarwinCmd("networksetup", "-listnetworkserviceorder")
			if err2 == nil {
				if svc := parseNetworkServiceForDevice(string(orderOut), iface); svc != "" {
					return svc, nil
				}
			}
		}
	}

	// Fallback: pick first enabled service, preferring Wi-Fi / Ethernet.
	listOut, err := runDarwinCmd("networksetup", "-listallnetworkservices")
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
	if out, err := runDarwinCmd("networksetup", "-getwebproxy", service); err == nil {
		snap.WebEnabled, snap.WebHost, snap.WebPort = parseNetworksetupProxyOutput(string(out))
	} else {
		return snap, fmt.Errorf("getwebproxy %q: %w (%s)", service, err, strings.TrimSpace(string(out)))
	}
	if out, err := runDarwinCmd("networksetup", "-getsecurewebproxy", service); err == nil {
		snap.SecureEnabled, snap.SecureHost, snap.SecurePort = parseNetworksetupProxyOutput(string(out))
	}
	if out, err := runDarwinCmd("networksetup", "-getsocksfirewallproxy", service); err == nil {
		snap.SocksEnabled, snap.SocksHost, snap.SocksPort = parseNetworksetupProxyOutput(string(out))
	}
	if out, err := runDarwinCmd("networksetup", "-getproxybypassdomains", service); err == nil {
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
	} else if cur.SocksEnabled && cur.SocksHost != "" && cur.SocksPort > 0 {
		status.CurrentProxy = fmt.Sprintf("socks5://%s:%d", cur.SocksHost, cur.SocksPort)
	}
	if backup != nil {
		status.OriginalProxy = extractSnapshotUpstreams(backup, expectedPort, "system_proxy_backup").formatAddress()
	} else {
		status.OriginalProxy = extractSnapshotUpstreams(&cur, expectedPort, "system_proxy").formatAddress()
	}
	webMatch := cur.WebEnabled && isLocalProxyMatch(cur.WebHost, cur.WebPort, expectedPort)
	secureMatch := cur.SecureEnabled && isLocalProxyMatch(cur.SecureHost, cur.SecurePort, expectedPort)
	status.Enabled = webMatch && secureMatch
	return status
}

func (m *SystemProxyManager) DetectOriginalProxies(expectedPort int) (extractedSystemUpstreams, []string) {
	m.mu.Lock()
	backup := m.loadBackupLocked()
	m.mu.Unlock()

	if backup != nil {
		return extractSnapshotUpstreams(backup, expectedPort, "system_proxy_backup"), backup.BypassDomains
	}
	service, err := detectActiveDarwinNetworkService()
	if err != nil || service == "" {
		return extractedSystemUpstreams{}, nil
	}
	cur, err := getDarwinProxyState(service)
	if err != nil {
		return extractedSystemUpstreams{}, nil
	}
	return extractSnapshotUpstreams(&cur, expectedPort, "system_proxy"), cur.BypassDomains
}

func restoreDarwinSnapshot(service string, snap *sysProxySnapshot, expectedPort int) error {
	if snap == nil {
		return nil
	}
	var restoreErrs []error
	runStep := func(desc string, args ...string) {
		if out, err := runDarwinCmd("networksetup", args...); err != nil {
			restoreErrs = append(restoreErrs, fmt.Errorf("%s: %w (%s)", desc, err, strings.TrimSpace(string(out))))
		}
	}

	// Restore HTTP proxy
	if snap.WebEnabled && snap.WebHost != "" && snap.WebPort > 0 && !isLocalProxyMatch(snap.WebHost, snap.WebPort, expectedPort) {
		runStep("restore HTTP proxy", "-setwebproxy", service, snap.WebHost, strconv.Itoa(snap.WebPort))
		runStep("enable HTTP proxy", "-setwebproxystate", service, "on")
	} else {
		runStep("disable HTTP proxy", "-setwebproxystate", service, "off")
	}
	// Restore HTTPS proxy
	if snap.SecureEnabled && snap.SecureHost != "" && snap.SecurePort > 0 && !isLocalProxyMatch(snap.SecureHost, snap.SecurePort, expectedPort) {
		runStep("restore HTTPS proxy", "-setsecurewebproxy", service, snap.SecureHost, strconv.Itoa(snap.SecurePort))
		runStep("enable HTTPS proxy", "-setsecurewebproxystate", service, "on")
	} else {
		runStep("disable HTTPS proxy", "-setsecurewebproxystate", service, "off")
	}
	// Restore SOCKS5 proxy
	if snap.SocksEnabled && snap.SocksHost != "" && snap.SocksPort > 0 && !isLocalProxyMatch(snap.SocksHost, snap.SocksPort, expectedPort) {
		runStep("restore SOCKS proxy", "-setsocksfirewallproxy", service, snap.SocksHost, strconv.Itoa(snap.SocksPort))
		runStep("enable SOCKS proxy", "-setsocksfirewallproxystate", service, "on")
	} else if snap.SocksEnabled {
		runStep("disable SOCKS proxy", "-setsocksfirewallproxystate", service, "off")
	}
	// Restore bypass domains
	if len(snap.BypassDomains) > 0 {
		args := append([]string{"-setproxybypassdomains", service}, snap.BypassDomains...)
		runStep("restore proxy bypass domains", args...)
	}

	if len(restoreErrs) > 0 {
		return fmt.Errorf("restore macOS system proxy on %q failed: %w", service, errors.Join(restoreErrs...))
	}
	return nil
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

	// Save each service's original settings before its first change so even a
	// failed rollback remains recoverable after a restart.
	previousBackup := m.loadBackupLocked()
	addedBackup := false
	if previousBackup == nil {
		if err := m.saveBackupLocked(&cur); err != nil {
			return err
		}
		addedBackup = true
	} else if previousBackup.ServiceName != service && !slices.ContainsFunc(previousBackup.AdditionalServices, func(snap sysProxySnapshot) bool {
		return snap.ServiceName == service
	}) {
		updatedBackup := *previousBackup
		updatedBackup.AdditionalServices = append(updatedBackup.AdditionalServices, cur)
		if err := m.saveBackupLocked(&updatedBackup); err != nil {
			return err
		}
		addedBackup = true
	}

	modified := false
	rollback := func(enableErr error) error {
		if modified {
			if rbErr := restoreDarwinSnapshot(service, &cur, port); rbErr != nil {
				return fmt.Errorf("%w (rollback failed, backup retained for retry: %v)", enableErr, rbErr)
			}
		}
		if addedBackup {
			if previousBackup == nil {
				m.clearBackupLocked()
			} else if err := m.saveBackupLocked(previousBackup); err != nil {
				return errors.Join(enableErr, err)
			}
		}
		return enableErr
	}

	portStr := strconv.Itoa(port)
	if out, err := runDarwinCmd("networksetup", "-setwebproxy", service, host, portStr); err != nil {
		return rollback(fmt.Errorf("set HTTP proxy on %q: %w (%s)", service, err, strings.TrimSpace(string(out))))
	}
	modified = true

	if out, err := runDarwinCmd("networksetup", "-setsecurewebproxy", service, host, portStr); err != nil {
		return rollback(fmt.Errorf("set HTTPS proxy on %q: %w (%s)", service, err, strings.TrimSpace(string(out))))
	}
	if out, err := runDarwinCmd("networksetup", "-setwebproxystate", service, "on"); err != nil {
		return rollback(fmt.Errorf("enable HTTP proxy on %q: %w (%s)", service, err, strings.TrimSpace(string(out))))
	}
	if out, err := runDarwinCmd("networksetup", "-setsecurewebproxystate", service, "on"); err != nil {
		return rollback(fmt.Errorf("enable HTTPS proxy on %q: %w (%s)", service, err, strings.TrimSpace(string(out))))
	}
	// Temporarily turn off any pre-existing SOCKS5 proxy (already backed up) so desktop apps
	// route through our HTTP/HTTPS MITM proxy instead of bypassing directly to SOCKS5.
	if cur.SocksEnabled {
		if out, err := runDarwinCmd("networksetup", "-setsocksfirewallproxystate", service, "off"); err != nil {
			return rollback(fmt.Errorf("disable SOCKS proxy on %q: %w (%s)", service, err, strings.TrimSpace(string(out))))
		}
	}

	bypass := mergeBypassDomains(cur.BypassDomains, darwinRequiredBypass)
	args := append([]string{"-setproxybypassdomains", service}, bypass...)
	if out, err := runDarwinCmd("networksetup", args...); err != nil {
		return rollback(fmt.Errorf("set proxy bypass domains on %q: %w (%s)", service, err, strings.TrimSpace(string(out))))
	}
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
		restoreErr := restoreDarwinSnapshot(service, backup, expectedPort)
		for _, snap := range backup.AdditionalServices {
			if err := restoreDarwinSnapshot(snap.ServiceName, &snap, expectedPort); err != nil {
				restoreErr = errors.Join(restoreErr, err)
			}
		}
		if restoreErr != nil {
			return restoreErr
		}
		m.clearBackupLocked()
		return nil
	}

	// No backup snapshot: only disable if currently pointing to our proxy
	cur, err := getDarwinProxyState(service)
	if err != nil {
		return err
	}
	var disableErrs []error
	if cur.WebEnabled && isLocalProxyMatch(cur.WebHost, cur.WebPort, expectedPort) {
		if out, err := runDarwinCmd("networksetup", "-setwebproxystate", service, "off"); err != nil {
			disableErrs = append(disableErrs, fmt.Errorf("disable HTTP proxy: %w (%s)", err, strings.TrimSpace(string(out))))
		}
	}
	if cur.SecureEnabled && isLocalProxyMatch(cur.SecureHost, cur.SecurePort, expectedPort) {
		if out, err := runDarwinCmd("networksetup", "-setsecurewebproxystate", service, "off"); err != nil {
			disableErrs = append(disableErrs, fmt.Errorf("disable HTTPS proxy: %w (%s)", err, strings.TrimSpace(string(out))))
		}
	}
	if len(disableErrs) > 0 {
		return fmt.Errorf("disable macOS system proxy on %q failed: %w", service, errors.Join(disableErrs...))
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
