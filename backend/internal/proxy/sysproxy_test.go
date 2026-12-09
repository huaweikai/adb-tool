package proxy

import (
	"os"
	"reflect"
	"testing"
)

func TestMergeBypassDomainsAndSnapshotPersistence(t *testing.T) {
	merged := mergeBypassDomains(
		[]string{"*.corp.local", "localhost", "10.0.0.0/8"},
		[]string{"localhost", "127.0.0.1", "::1", "*.local"},
	)
	expected := []string{"localhost", "127.0.0.1", "::1", "*.local", "*.corp.local", "10.0.0.0/8"}
	if !reflect.DeepEqual(merged, expected) {
		t.Fatalf("unexpected merged bypass list:\ngot:  %v\nwant: %v", merged, expected)
	}

	if !isLocalProxyMatch("127.0.0.1", 8899, 8899) || !isLocalProxyMatch("localhost", 8899, 8899) {
		t.Errorf("expected loopback match")
	}
	if isLocalProxyMatch("192.168.1.5", 8899, 8899) || isLocalProxyMatch("127.0.0.1", 7890, 8899) {
		t.Errorf("unexpected false positive match")
	}

	dir, err := os.MkdirTemp("", "sysproxy_snap_test_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)

	mgr := NewSystemProxyManager(dir)
	if mgr.HasBackup() {
		t.Fatalf("expected no backup initially")
	}

	snap := &sysProxySnapshot{
		ServiceName:   "Ethernet",
		WebEnabled:    true,
		WebHost:       "127.0.0.1",
		WebPort:       7890,
		SecureEnabled: true,
		SecureHost:    "127.0.0.1",
		SecurePort:    7890,
		BypassDomains: []string{"localhost", "127.0.0.1"},
	}
	mgr.mu.Lock()
	mgr.saveBackupLocked(snap)
	mgr.mu.Unlock()

	if !mgr.HasBackup() {
		t.Fatalf("expected backup after save")
	}
	// Reload in a fresh manager instance
	mgr2 := NewSystemProxyManager(dir)
	mgr2.mu.Lock()
	loaded := mgr2.loadBackupLocked()
	mgr2.mu.Unlock()
	if loaded == nil || loaded.ServiceName != "Ethernet" || loaded.WebPort != 7890 {
		t.Fatalf("unexpected loaded snapshot: %+v", loaded)
	}

	mgr2.mu.Lock()
	mgr2.clearBackupLocked()
	mgr2.mu.Unlock()
	if mgr2.HasBackup() {
		t.Fatalf("expected backup cleared")
	}
}
