package proxy

import (
	"os"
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

	hosts := store.GetAll()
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
