//go:build darwin

package proxy

import (
	"errors"
	"os"
	"strings"
	"testing"
)

func TestDarwinRouteAndNetworksetupParsers(t *testing.T) {
	routeOut := `
   route to: default
destination: default
       mask: default
    gateway: 192.168.68.1
  interface: en0
      flags: <UP,GATEWAY,DONE>
`
	if got := parseDefaultRouteInterface(routeOut); got != "en0" {
		t.Fatalf("expected en0, got %q", got)
	}

	orderOut := `
An asterisk (*) denotes that a network service is disabled.
(1) Ethernet
(Hardware Port: Ethernet, Device: en0)

(2) Thunderbolt Bridge
(Hardware Port: Thunderbolt Bridge, Device: bridge0)

(3) Wi-Fi
(Hardware Port: Wi-Fi, Device: en1)

(*) Disabled USB
(Hardware Port: USB LAN, Device: en9)
`
	if got := parseNetworkServiceForDevice(orderOut, "en0"); got != "Ethernet" {
		t.Fatalf("expected Ethernet for en0, got %q", got)
	}
	if got := parseNetworkServiceForDevice(orderOut, "en1"); got != "Wi-Fi" {
		t.Fatalf("expected Wi-Fi for en1, got %q", got)
	}
	if got := parseNetworkServiceForDevice(orderOut, "en9"); got != "" {
		t.Fatalf("expected empty for disabled service en9, got %q", got)
	}

	proxyOut := `
Enabled: Yes
Server: 127.0.0.1
Port: 8899
Authenticated Proxy Enabled: 0
`
	enabled, host, port := parseNetworksetupProxyOutput(proxyOut)
	if !enabled || host != "127.0.0.1" || port != 8899 {
		t.Fatalf("unexpected parsed proxy output: enabled=%v host=%q port=%d", enabled, host, port)
	}
}

func TestDarwinDisablePreservesBackupWhenSocksRestoreFails(t *testing.T) {
	dir := t.TempDir()
	mgr := NewSystemProxyManager(dir)

	snap := &sysProxySnapshot{
		ServiceName:   "Wi-Fi",
		WebEnabled:    true,
		WebHost:       "127.0.0.1",
		WebPort:       7890,
		SecureEnabled: true,
		SecureHost:    "127.0.0.1",
		SecurePort:    7890,
		SocksEnabled:  true,
		SocksHost:     "127.0.0.1",
		SocksPort:     7891,
		BypassDomains: []string{"*.local", "169.254/16"},
	}
	mgr.mu.Lock()
	if err := mgr.saveBackupLocked(snap); err != nil {
		mgr.mu.Unlock()
		t.Fatalf("saveBackupLocked failed: %v", err)
	}
	mgr.mu.Unlock()

	origRunner := runDarwinCmd
	t.Cleanup(func() { runDarwinCmd = origRunner })

	failSocks := true
	var calls []string
	runDarwinCmd = func(name string, args ...string) ([]byte, error) {
		cmdLine := name + " " + strings.Join(args, " ")
		calls = append(calls, cmdLine)
		if failSocks && len(args) > 0 && args[0] == "-setsocksfirewallproxy" {
			return []byte("permission denied"), errors.New("exit status 1")
		}
		return []byte("ok"), nil
	}

	// First Disable fails on SOCKS restore -> MUST return error and KEEP backup intact!
	if err := mgr.Disable(8899); err == nil {
		t.Fatalf("expected Disable to return error when restoring SOCKS proxy fails")
	}
	if !mgr.HasBackup() {
		t.Fatalf("expected backup file to be preserved after failed SOCKS restore")
	}

	// Retry once command succeeds -> restores cleanly and removes backup.
	failSocks = false
	if err := mgr.Disable(8899); err != nil {
		t.Fatalf("expected retry Disable to succeed, got: %v", err)
	}
	if mgr.HasBackup() {
		t.Fatalf("expected backup file to be removed after successful restore")
	}
}

func TestDarwinEnableRollsBackPartialChangesAndRetainsBackupIfRollbackFails(t *testing.T) {
	origRunner := runDarwinCmd
	t.Cleanup(func() { runDarwinCmd = origRunner })

	setupMockBase := func(failCmd string, failRollback bool, calls *[]string) {
		runDarwinCmd = func(name string, args ...string) ([]byte, error) {
			cmd := name + " " + strings.Join(args, " ")
			*calls = append(*calls, cmd)
			if name == "route" {
				return []byte("interface: en1\n"), nil
			}
			if name == "networksetup" && len(args) > 0 {
				switch args[0] {
				case "-listnetworkserviceorder":
					return []byte("(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en1)\n"), nil
				case "-getwebproxy":
					return []byte("Enabled: Yes\nServer: 127.0.0.1\nPort: 7890\n"), nil
				case "-getsecurewebproxy":
					return []byte("Enabled: Yes\nServer: 127.0.0.1\nPort: 7890\n"), nil
				case "-getsocksfirewallproxy":
					return []byte("Enabled: Yes\nServer: 127.0.0.1\nPort: 7891\n"), nil
				case "-getproxybypassdomains":
					return []byte("*.local\n"), nil
				}
				if args[0] == failCmd {
					return []byte("mock failure"), errors.New("exit status 1")
				}
				if failRollback && args[0] == "-setsocksfirewallproxy" {
					return []byte("rollback failed"), errors.New("exit status 1")
				}
			}
			return []byte("ok"), nil
		}
	}

	// Case 1: -setwebproxy succeeds, then -setsocksfirewallproxystate fails ->
	// rollback restores original 7890/7891 settings and removes backup.
	mgr1 := NewSystemProxyManager(t.TempDir())
	var calls1 []string
	setupMockBase("-setsocksfirewallproxystate", false, &calls1)
	// Note: during rollback, -setsocksfirewallproxystate "on" is also called; fail ONLY "off"
	baseFn := runDarwinCmd
	runDarwinCmd = func(name string, args ...string) ([]byte, error) {
		if name == "networksetup" && len(args) >= 3 && args[0] == "-setsocksfirewallproxystate" && args[2] == "off" {
			calls1 = append(calls1, name+" "+strings.Join(args, " "))
			return []byte("socks off failed"), errors.New("exit status 1")
		}
		if name == "networksetup" && len(args) >= 3 && args[0] == "-setsocksfirewallproxystate" && args[2] == "on" {
			calls1 = append(calls1, name+" "+strings.Join(args, " "))
			return []byte("ok"), nil
		}
		return baseFn(name, args...)
	}

	if err := mgr1.Enable("127.0.0.1", 8899); err == nil {
		t.Fatalf("expected Enable to fail when disabling SOCKS fails")
	}
	if mgr1.HasBackup() {
		t.Fatalf("expected backup cleared after clean rollback")
	}
	joined := strings.Join(calls1, "\n")
	if !strings.Contains(joined, "networksetup -setwebproxy Wi-Fi 127.0.0.1 7890") {
		t.Fatalf("expected rollback to restore original HTTP proxy 7890, calls:\n%s", joined)
	}
	if !strings.Contains(joined, "networksetup -setsocksfirewallproxy Wi-Fi 127.0.0.1 7891") {
		t.Fatalf("expected rollback to restore original SOCKS proxy 7891, calls:\n%s", joined)
	}

	// Case 2: Enable fails mid-way AND rollback also fails -> backup MUST be retained for retry.
	mgr2 := NewSystemProxyManager(t.TempDir())
	var calls2 []string
	setupMockBase("-setsecurewebproxy", true, &calls2)
	if err := mgr2.Enable("127.0.0.1", 8899); err == nil {
		t.Fatalf("expected Enable to fail when -setsecurewebproxy fails")
	}
	if !mgr2.HasBackup() {
		t.Fatalf("expected backup retained when rollback fails so user can retry Disable")
	}
}

func TestDisableSystemProxyReturnsErrorWhenRevertAutoChainPersistFails(t *testing.T) {
	origRunner := runDarwinCmd
	t.Cleanup(func() { runDarwinCmd = origRunner })
	runDarwinCmd = func(name string, args ...string) ([]byte, error) {
		if name == "route" {
			return []byte("interface: en1\n"), nil
		}
		if name == "networksetup" && len(args) > 0 && args[0] == "-listnetworkserviceorder" {
			return []byte("(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en1)\n"), nil
		}
		return []byte("ok"), nil
	}

	dir := t.TempDir()
	srv, err := NewServer(Config{Port: 8899, StorageDir: dir})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := srv.Upstream().Set(UpstreamConfig{
		Enabled:     false,
		Scheme:      "http",
		Host:        "10.1.1.2",
		Port:        3128,
		BypassLocal: true,
	}, 8899, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := srv.Upstream().ActivateAutoChain(UpstreamConfig{
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        7890,
		BypassLocal: true,
	}, 8899, nil); err != nil {
		t.Fatal(err)
	}

	// Make storage dir read-only so DisableSystemProxy's RevertAutoChain fails to persist.
	if err := os.Chmod(dir, 0500); err != nil {
		t.Skipf("cannot chmod dir read-only: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0700) })

	if _, err := srv.DisableSystemProxy(); err == nil {
		t.Fatalf("expected DisableSystemProxy to return error when RevertAutoChain fails to write disk")
	}
	if !srv.Upstream().Get().AutoChained {
		t.Fatalf("expected AutoChained state retained for retry after persist failure")
	}

	// Make writable again and retry -> succeeds and restores prior manual config.
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := srv.DisableSystemProxy(); err != nil {
		t.Fatalf("expected retry DisableSystemProxy to succeed, got: %v", err)
	}
	got := srv.Upstream().Get()
	if got.AutoChained || got.Host != "10.1.1.2" || got.Port != 3128 {
		t.Fatalf("expected prior manual config restored after retry, got %+v", got)
	}
}

func TestDarwinEnableFailureOnNewService(t *testing.T) {
	t.Run("rolls back current service", func(t *testing.T) {
		testDarwinEnableFailureOnNewService(t, false)
	})
	t.Run("failed rollback can be retried after restart", func(t *testing.T) {
		testDarwinEnableFailureOnNewService(t, true)
	})
}

func testDarwinEnableFailureOnNewService(t *testing.T, failRollback bool) {
	t.Helper()
	origRunner := runDarwinCmd
	t.Cleanup(func() { runDarwinCmd = origRunner })

	dir := t.TempDir()
	mgr := NewSystemProxyManager(dir)

	// Pre-existing backup on disk for Wi-Fi (127.0.0.1:7890).
	wifiBackup := &sysProxySnapshot{
		ServiceName:   "Wi-Fi",
		WebEnabled:    true,
		WebHost:       "127.0.0.1",
		WebPort:       7890,
		SecureEnabled: true,
		SecureHost:    "127.0.0.1",
		SecurePort:    7890,
	}
	mgr.mu.Lock()
	if err := mgr.saveBackupLocked(wifiBackup); err != nil {
		mgr.mu.Unlock()
		t.Fatal(err)
	}
	mgr.mu.Unlock()

	// Active network service is now Ethernet with its own proxy 10.0.0.2:3128.
	var calls []string
	runDarwinCmd = func(name string, args ...string) ([]byte, error) {
		cmd := name + " " + strings.Join(args, " ")
		calls = append(calls, cmd)
		if name == "route" {
			return []byte("interface: en0\n"), nil
		}
		if name == "networksetup" && len(args) > 0 {
			switch args[0] {
			case "-listnetworkserviceorder":
				return []byte("(1) Ethernet\n(Hardware Port: Ethernet, Device: en0)\n"), nil
			case "-getwebproxy":
				return []byte("Enabled: Yes\nServer: 10.0.0.2\nPort: 3128\n"), nil
			case "-getsecurewebproxy":
				return []byte("Enabled: Yes\nServer: 10.0.0.2\nPort: 3128\n"), nil
			case "-getsocksfirewallproxy":
				return []byte("Enabled: No\nServer: \nPort: 0\n"), nil
			case "-getproxybypassdomains":
				return []byte("*.corp.local\n"), nil
			case "-setwebproxy":
				if failRollback && args[3] == "3128" {
					return []byte("mock rollback failure"), errors.New("exit status 1")
				}
			case "-setsecurewebproxy":
				// Fail setting ADB Tool's 8899 on Ethernet; allow rollback restoring 3128.
				if len(args) >= 4 && args[3] == "8899" {
					return []byte("mock failure"), errors.New("exit status 1")
				}
			}
		}
		return []byte("ok"), nil
	}

	if err := mgr.Enable("127.0.0.1", 8899); err == nil {
		t.Fatalf("expected Enable on Ethernet to fail")
	}

	joined := strings.Join(calls, "\n")
	if !strings.Contains(joined, "networksetup -setwebproxy Ethernet 10.0.0.2 3128") {
		t.Fatalf("expected rollback to restore Ethernet's original 10.0.0.2:3128, calls:\n%s", joined)
	}
	if strings.Contains(joined, "Ethernet 127.0.0.1 7890") {
		t.Fatalf("rollback MUST NOT write Wi-Fi's backup (7890) onto Ethernet, calls:\n%s", joined)
	}

	// Pre-existing Wi-Fi backup on disk must remain intact for restoring Wi-Fi later.
	mgr.mu.Lock()
	afterBackup := mgr.loadBackupLocked()
	mgr.mu.Unlock()
	if afterBackup == nil || afterBackup.ServiceName != "Wi-Fi" || afterBackup.WebPort != 7890 {
		t.Fatalf("expected original Wi-Fi backup preserved on disk, got %+v", afterBackup)
	}

	if !failRollback {
		if len(afterBackup.AdditionalServices) != 0 {
			t.Fatalf("expected no pending Ethernet restore after rollback, got %+v", afterBackup.AdditionalServices)
		}
		return
	}
	if len(afterBackup.AdditionalServices) != 1 || afterBackup.AdditionalServices[0].ServiceName != "Ethernet" {
		t.Fatalf("expected Ethernet snapshot retained for retry, got %+v", afterBackup.AdditionalServices)
	}

	failRollback = false
	calls = nil
	restarted := NewSystemProxyManager(dir)
	if err := restarted.Disable(8899); err != nil {
		t.Fatalf("retry restore: %v", err)
	}
	joined = strings.Join(calls, "\n")
	for _, restoreCall := range []string{
		"networksetup -setwebproxy Wi-Fi 127.0.0.1 7890",
		"networksetup -setwebproxy Ethernet 10.0.0.2 3128",
	} {
		if !strings.Contains(joined, restoreCall) {
			t.Fatalf("expected retry to run %q, calls:\n%s", restoreCall, joined)
		}
	}
	if restarted.HasBackup() {
		t.Fatal("expected backup cleared after both services were restored")
	}

}
