//go:build windows

package proxy

import (
	"errors"
	"fmt"
	"os/exec"
	"runtime"
	"strconv"
	"strings"
	"syscall"

	"golang.org/x/sys/windows/registry"
)

const (
	winInternetSettingsPath     = `Software\Microsoft\Windows\CurrentVersion\Internet Settings`
	winInternetOptionSettingsCh = 39
	winInternetOptionRefresh    = 37
)

var (
	wininetDLL        = syscall.NewLazyDLL("wininet.dll")
	internetSetOption = wininetDLL.NewProc("InternetSetOptionW")
	winRequiredBypass = []string{"localhost", "127.0.0.1", "::1", "<local>"}
)

func notifyWindowsProxyChange() {
	_, _, _ = internetSetOption.Call(0, uintptr(winInternetOptionSettingsCh), 0, 0)
	_, _, _ = internetSetOption.Call(0, uintptr(winInternetOptionRefresh), 0, 0)
}

func readWindowsProxyState() (sysProxySnapshot, error) {
	var snap sysProxySnapshot
	k, err := registry.OpenKey(registry.CURRENT_USER, winInternetSettingsPath, registry.QUERY_VALUE)
	if err != nil {
		return snap, err
	}
	defer k.Close()

	if v, _, err := k.GetIntegerValue("ProxyEnable"); err == nil {
		snap.WinProxyEnable = uint32(v)
	}
	if v, _, err := k.GetStringValue("ProxyServer"); err == nil {
		snap.WinProxyServer = strings.TrimSpace(v)
	}
	if v, _, err := k.GetStringValue("ProxyOverride"); err == nil {
		snap.WinProxyOverride = strings.TrimSpace(v)
	}
	return snap, nil
}

func parseWinProxyHostPort(server string) (string, int) {
	s := strings.TrimSpace(server)
	if s == "" {
		return "", 0
	}
	// Handle per-protocol format e.g. "http=127.0.0.1:8899;https=127.0.0.1:8899"
	if strings.Contains(s, "=") {
		for _, part := range strings.Split(s, ";") {
			kv := strings.SplitN(strings.TrimSpace(part), "=", 2)
			if len(kv) == 2 && (strings.EqualFold(kv[0], "http") || strings.EqualFold(kv[0], "https")) {
				s = strings.TrimSpace(kv[1])
				break
			}
		}
	}
	idx := strings.LastIndexByte(s, ':')
	if idx <= 0 || idx >= len(s)-1 {
		return s, 0
	}
	p, _ := strconv.Atoi(s[idx+1:])
	return s[:idx], p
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

	cur, err := readWindowsProxyState()
	if err != nil {
		return status
	}
	if cur.WinProxyEnable != 0 && cur.WinProxyServer != "" {
		status.CurrentProxy = cur.WinProxyServer
		h, p := parseWinProxyHostPort(cur.WinProxyServer)
		status.Enabled = isLocalProxyMatch(h, p, expectedPort)
	}
	if backup != nil {
		status.OriginalProxy = extractSnapshotUpstreams(backup, expectedPort, "system_proxy_backup").formatAddress()
	} else {
		status.OriginalProxy = extractSnapshotUpstreams(&cur, expectedPort, "system_proxy").formatAddress()
	}
	return status
}

func (m *SystemProxyManager) DetectOriginalProxies(expectedPort int) (extractedSystemUpstreams, []string) {
	m.mu.Lock()
	backup := m.loadBackupLocked()
	m.mu.Unlock()

	if backup != nil {
		var bypass []string
		if backup.WinProxyOverride != "" {
			bypass = strings.Split(backup.WinProxyOverride, ";")
		}
		return extractSnapshotUpstreams(backup, expectedPort, "system_proxy_backup"), bypass
	}
	cur, err := readWindowsProxyState()
	if err != nil {
		return extractedSystemUpstreams{}, nil
	}
	var bypass []string
	if cur.WinProxyOverride != "" {
		bypass = strings.Split(cur.WinProxyOverride, ";")
	}
	return extractSnapshotUpstreams(&cur, expectedPort, "system_proxy"), bypass
}

func restoreWindowsSnapshot(k registry.Key, snap *sysProxySnapshot, expectedPort int) error {
	if snap == nil {
		return nil
	}
	var restoreErrs []error
	h, p := parseWinProxyHostPort(snap.WinProxyServer)
	if snap.WinProxyEnable != 0 && snap.WinProxyServer != "" && !isLocalProxyMatch(h, p, expectedPort) {
		if err := k.SetDWordValue("ProxyEnable", snap.WinProxyEnable); err != nil {
			restoreErrs = append(restoreErrs, fmt.Errorf("restore ProxyEnable: %w", err))
		}
		if err := k.SetStringValue("ProxyServer", snap.WinProxyServer); err != nil {
			restoreErrs = append(restoreErrs, fmt.Errorf("restore ProxyServer: %w", err))
		}
	} else {
		if err := k.SetDWordValue("ProxyEnable", 0); err != nil {
			restoreErrs = append(restoreErrs, fmt.Errorf("disable ProxyEnable: %w", err))
		}
	}
	if snap.WinProxyOverride != "" {
		if err := k.SetStringValue("ProxyOverride", snap.WinProxyOverride); err != nil {
			restoreErrs = append(restoreErrs, fmt.Errorf("restore ProxyOverride: %w", err))
		}
	}
	if len(restoreErrs) > 0 {
		return fmt.Errorf("restore Windows system proxy failed: %w", errors.Join(restoreErrs...))
	}
	return nil
}

func (m *SystemProxyManager) Enable(host string, port int) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	cur, err := readWindowsProxyState()
	if err != nil {
		return fmt.Errorf("read Windows proxy registry: %w", err)
	}
	createdBackup := false
	if m.loadBackupLocked() == nil {
		if err := m.saveBackupLocked(&cur); err != nil {
			return err
		}
		createdBackup = true
	}

	k, err := registry.OpenKey(registry.CURRENT_USER, winInternetSettingsPath, registry.SET_VALUE)
	if err != nil {
		if createdBackup {
			m.clearBackupLocked()
		}
		return fmt.Errorf("open Windows proxy registry for write: %w", err)
	}
	defer k.Close()

	modified := false
	rollback := func(enableErr error) error {
		if !modified {
			if createdBackup {
				m.clearBackupLocked()
			}
			return enableErr
		}
		if rbErr := restoreWindowsSnapshot(k, &cur, port); rbErr != nil {
			return fmt.Errorf("%w (rollback failed, backup retained for retry: %v)", enableErr, rbErr)
		}
		notifyWindowsProxyChange()
		if createdBackup {
			m.clearBackupLocked()
		}
		return enableErr
	}

	var existingBypass []string
	if cur.WinProxyOverride != "" {
		existingBypass = strings.Split(cur.WinProxyOverride, ";")
	}
	mergedBypass := strings.Join(mergeBypassDomains(existingBypass, winRequiredBypass), ";")

	if err := k.SetDWordValue("ProxyEnable", 1); err != nil {
		return rollback(err)
	}
	modified = true
	if err := k.SetStringValue("ProxyServer", fmt.Sprintf("%s:%d", host, port)); err != nil {
		return rollback(err)
	}
	if err := k.SetStringValue("ProxyOverride", mergedBypass); err != nil {
		return rollback(err)
	}
	notifyWindowsProxyChange()
	return nil
}

func (m *SystemProxyManager) Disable(expectedPort int) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	backup := m.loadBackupLocked()
	k, err := registry.OpenKey(registry.CURRENT_USER, winInternetSettingsPath, registry.QUERY_VALUE|registry.SET_VALUE)
	if err != nil {
		return fmt.Errorf("open Windows proxy registry: %w", err)
	}
	defer k.Close()

	if backup != nil {
		if err := restoreWindowsSnapshot(k, backup, expectedPort); err != nil {
			return err
		}
		m.clearBackupLocked()
		notifyWindowsProxyChange()
		return nil
	}

	cur, err := readWindowsProxyState()
	if err == nil && cur.WinProxyEnable != 0 {
		h, p := parseWinProxyHostPort(cur.WinProxyServer)
		if isLocalProxyMatch(h, p, expectedPort) {
			_ = k.SetDWordValue("ProxyEnable", 0)
			notifyWindowsProxyChange()
		}
	}
	return nil
}

func isLocalCATrusted(ca *CA) bool {
	if ca == nil {
		return false
	}
	fp := caCertSHA256Hex(ca)
	if fp == "" {
		return false
	}
	out, err := exec.Command("certutil", "-user", "-store", "Root").CombinedOutput()
	if err != nil {
		return false
	}
	cleanOut := strings.ToUpper(strings.ReplaceAll(string(out), " ", ""))
	return strings.Contains(cleanOut, fp)
}

func installLocalCACertFile(certPath string) error {
	out, err := exec.Command("certutil", "-user", "-addstore", "Root", certPath).CombinedOutput()
	if err != nil {
		return fmt.Errorf("install CA in Windows Root store failed: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func removeLocalCACert(_ string, sha1Hex string) error {
	out, err := exec.Command("certutil", "-user", "-delstore", "Root", sha1Hex).CombinedOutput()
	if err != nil {
		return fmt.Errorf("remove CA from Windows Root store failed: %w (%s)", err, strings.TrimSpace(string(out)))
	}
	return nil
}
