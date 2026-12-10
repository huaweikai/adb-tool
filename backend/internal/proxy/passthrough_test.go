package proxy

import (
	"os"
	"path/filepath"
	"slices"
	"testing"
)

func TestPassthroughStoreMatchingAndPersistence(t *testing.T) {
	dir, err := os.MkdirTemp("", "proxy_passthrough_test_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)

	store := NewPassthroughStore(dir)
	store.Add("https://API.WeChat.com:443/pay")
	store.Add("*.Alipay.com")
	store.Add("api.wechat.com") // duplicate

	hosts := store.Settings().Hosts
	if len(hosts) != 2 {
		t.Fatalf("expected 2 normalized unique hosts, got %v", hosts)
	}

	if !store.ShouldPassthrough("api.wechat.com:443") {
		t.Errorf("expected exact host with port to match")
	}
	if !store.ShouldPassthrough("pay.sub.alipay.com:443") {
		t.Errorf("expected wildcard subdomain to match")
	}
	if !store.ShouldPassthrough("alipay.com") {
		t.Errorf("expected wildcard apex domain to match")
	}
	if store.ShouldPassthrough("evil-alipay.com") {
		t.Errorf("unexpected suffix false positive for evil-alipay.com")
	}
	if store.ShouldPassthrough("api.example.com") {
		t.Errorf("unexpected match for unrelated host")
	}

	// Reload from disk
	reloaded := NewPassthroughStore(dir)
	if !reloaded.ShouldPassthrough("pay.alipay.com") {
		t.Errorf("expected persisted passthrough rule after reload")
	}

	reloaded.Remove("*.alipay.com")
	if reloaded.ShouldPassthrough("pay.alipay.com") {
		t.Errorf("expected removed host to stop matching")
	}
}

func TestPassthroughSelectiveModeAndLegacyMigration(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "passthrough.json")
	if err := os.WriteFile(path, []byte(`["*.google.com"]`), 0600); err != nil {
		t.Fatal(err)
	}
	store := NewPassthroughStore(dir)
	if store.Settings().DecryptSelected || !store.ShouldPassthrough("www.google.com:443") {
		t.Fatal("legacy file should retain passthrough mode")
	}
	if store.VerifyTargetCertificate() {
		t.Fatal("legacy settings should keep certificate verification off")
	}
	if _, err := store.setVerifyTargetCertificate(true); err != nil {
		t.Fatal(err)
	}

	settings, err := store.SetDecryptSelected(true)
	if err != nil || !settings.DecryptSelected || len(settings.Hosts) != 0 {
		t.Fatalf("switch to empty decryption list: %+v, %v", settings, err)
	}
	if !store.ShouldPassthrough("api.example.com") {
		t.Fatal("empty decryption list should pass through every host")
	}
	settings, err = store.Add("https://API.Example.com:443/v1", "*.svc.example.com", "api.example.com", "::1")
	if err != nil || !slices.Equal(settings.Hosts, []string{"*.svc.example.com", "::1", "api.example.com"}) {
		t.Fatalf("bulk merge: %+v, %v", settings, err)
	}

	store = NewPassthroughStore(dir)
	if !store.Settings().DecryptSelected || !store.VerifyTargetCertificate() ||
		store.ShouldPassthrough("api.example.com:443") ||
		store.ShouldPassthrough("deep.svc.example.com") ||
		store.ShouldPassthrough("[::1]:443") ||
		!store.ShouldPassthrough("www.google.com:443") {
		t.Fatal("reloaded settings should decrypt only exact or wildcard matches")
	}
	settings, err = store.SetDecryptSelected(false)
	if err != nil || settings.DecryptSelected || !settings.VerifyTargetCertificate ||
		!slices.Equal(settings.Hosts, []string{"*.google.com"}) {
		t.Fatalf("switch back to legacy list: %+v, %v", settings, err)
	}
}

func TestPassthroughFailedWriteKeepsActiveMode(t *testing.T) {
	dir := t.TempDir()
	store := NewPassthroughStore(dir)
	if err := os.Mkdir(store.filePath, 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := store.SetDecryptSelected(true); err == nil {
		t.Fatal("expected persistence error")
	}
	if store.Settings().DecryptSelected || store.ShouldPassthrough("api.example.com") {
		t.Fatal("failed write should leave active settings intact")
	}
}
