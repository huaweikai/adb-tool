package proxy

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/url"
	"testing"
	"time"

	mitmproxy "github.com/lqqyt2423/go-mitmproxy/proxy"
)

func TestThrottleProfileNormalizeAndMatch(t *testing.T) {
	p := (ThrottleProfile{
		Enabled:        true,
		MinDelayMs:     1200,
		MaxDelayMs:     500, // should clamp up to MinDelayMs
		DownloadKbps:   -10,
		UploadKbps:     50,
		DropRatePct:    150,
		DropMode:       "INVALID",
		TargetClientID: " usb:SER_1 ",
		HostPattern:    " *.api.example.com, pay.test.com ",
	}).Normalize()

	if p.MaxDelayMs != 1200 {
		t.Fatalf("expected MaxDelayMs=1200, got %d", p.MaxDelayMs)
	}
	if p.DownloadKbps != 0 || p.UploadKbps != 50 {
		t.Fatalf("unexpected kbps: down=%d up=%d", p.DownloadKbps, p.UploadKbps)
	}
	if p.DropRatePct != 100 || p.DropMode != "drop" {
		t.Fatalf("unexpected drop config: rate=%d mode=%q", p.DropRatePct, p.DropMode)
	}
	if p.TargetClientID != "usb:SER_1" {
		t.Fatalf("unexpected TargetClientID: %q", p.TargetClientID)
	}

	// Never matches cert landing domains
	if p.Matches("usb:SER_1", "mitm.it") || p.Matches("usb:SER_1", "adb.tool") {
		t.Fatalf("expected magic cert domains to be excluded from throttle")
	}
	// Wrong client ID does not match
	if p.Matches("local", "v1.api.example.com") {
		t.Fatalf("expected mismatched clientID not to match")
	}
	// Matching client + wildcard host matches
	if !p.Matches("usb:SER_1", "v1.api.example.com:443") {
		t.Fatalf("expected wildcard host to match")
	}
	// Matching client + second comma host matches
	if !p.Matches("usb:SER_1", "pay.test.com") {
		t.Fatalf("expected comma-separated host to match")
	}
	// Non-matching host does not match
	if p.Matches("usb:SER_1", "cdn.other.org") {
		t.Fatalf("expected unmatched host not to match")
	}
}

func TestThrottleProfileSampleDelayAndDrop(t *testing.T) {
	p := ThrottleProfile{
		Enabled:     true,
		MinDelayMs:  300,
		MaxDelayMs:  1500,
		DropRatePct: 25,
	}
	gotMin := p.SampleDelayMs(func(n int) int { return 0 })
	gotMax := p.SampleDelayMs(func(n int) int { return n - 1 })
	if gotMin != 300 || gotMax != 1500 {
		t.Fatalf("expected [300, 1500], got [%d, %d]", gotMin, gotMax)
	}

	if !p.ShouldDrop(func(int) int { return 24 }) {
		t.Fatalf("expected rand=24 < 25 to drop")
	}
	if p.ShouldDrop(func(int) int { return 25 }) {
		t.Fatalf("expected rand=25 >= 25 not to drop")
	}
}

func TestThrottleStorePersistsParamsButStartsDisabledOnReload(t *testing.T) {
	dir := t.TempDir()
	store := NewThrottleStore(dir)
	saved := store.Set(ThrottleProfile{
		Enabled:      true,
		Preset:       "3g",
		MinDelayMs:   300,
		MaxDelayMs:   800,
		DownloadKbps: 200,
		UploadKbps:   100,
		DropRatePct:  10,
		DropMode:     "timeout",
	})
	if !saved.Enabled || saved.Preset != "3g" {
		t.Fatalf("unexpected saved profile: %+v", saved)
	}

	reloaded := NewThrottleStore(dir).Get()
	if reloaded.Enabled {
		t.Fatalf("expected cold reload to start with Enabled=false")
	}
	if reloaded.MinDelayMs != 300 || reloaded.MaxDelayMs != 800 || reloaded.DownloadKbps != 200 || reloaded.DropMode != "timeout" {
		t.Fatalf("expected saved throttle parameters to persist across reload, got %+v", reloaded)
	}
}

func TestThrottledReaderLimitsRateAndRespectsCancel(t *testing.T) {
	// 8 KB payload at 32 KB/s should take ~250ms
	payload := bytes.Repeat([]byte("a"), 8*1024)
	r := newThrottledReader(bytes.NewReader(payload), 32*1024, context.Background())
	start := time.Now()
	out, err := io.ReadAll(r)
	elapsed := time.Since(start)
	if err != nil {
		t.Fatal(err)
	}
	if len(out) != len(payload) {
		t.Fatalf("expected %d bytes, got %d", len(payload), len(out))
	}
	if elapsed < 150*time.Millisecond {
		t.Fatalf("expected throttled read to take >=150ms, took %v", elapsed)
	}

	// Context cancellation stops reading promptly
	ctx, cancel := context.WithCancel(context.Background())
	slow := newThrottledReader(bytes.NewReader(bytes.Repeat([]byte("b"), 1024*1024)), 4*1024, ctx)
	go func() {
		time.Sleep(80 * time.Millisecond)
		cancel()
	}()
	cancelStart := time.Now()
	_, err = io.ReadAll(slow)
	cancelElapsed := time.Since(cancelStart)
	if err == nil {
		t.Fatalf("expected context cancellation error")
	}
	if cancelElapsed > 500*time.Millisecond {
		t.Fatalf("expected prompt cancellation, took %v", cancelElapsed)
	}
}

func TestThrottleAddonDropPreservesSharedConnAndBufferedPostReader(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}

	// 1. 100% drop must return 502, set UseSeparateClient, and NOT close shared ClientConn.
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "offline",
		DropRatePct: 100,
		DropMode:    "drop",
	})
	c1, c2 := net.Pipe()
	defer c1.Close()
	defer c2.Close()

	u, _ := url.Parse("https://192.168.68.38:8443/app-api/domain-manage-api?command=get_domain_list")
	f := &mitmproxy.Flow{
		StartTime: time.Now(),
		ConnContext: &mitmproxy.ConnContext{
			ClientConn: &mitmproxy.ClientConn{Conn: c1},
		},
		Request: &mitmproxy.Request{
			Method: http.MethodPost,
			URL:    u,
			Header: make(http.Header),
		},
	}
	addon.Requestheaders(f)
	addon.Request(f)

	if f.Response == nil || f.Response.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected 502 throttle drop response, got %+v", f.Response)
	}
	if !f.UseSeparateClient {
		t.Fatalf("expected UseSeparateClient=true when throttle is active")
	}
	// Verify c1 was NOT closed by writing 1 byte from c1 to c2.
	writeDone := make(chan error, 1)
	go func() {
		_, werr := c1.Write([]byte("x"))
		writeDone <- werr
	}()
	buf := make([]byte, 1)
	if _, rerr := c2.Read(buf); rerr != nil {
		t.Fatalf("expected shared ClientConn to stay open after throttle drop, read err: %v", rerr)
	}
	if werr := <-writeDone; werr != nil {
		t.Fatalf("expected shared ClientConn write to succeed, err: %v", werr)
	}

	// 2. Buffered POST (!f.Stream) must NOT wrap reqBody in StreamRequestModifier (preserves Content-Length).
	srv.Throttle().Set(ThrottleProfile{
		Enabled:    true,
		Preset:     "3g",
		UploadKbps: 50,
	})
	rawReader := bytes.NewReader([]byte(`{"hello":"world"}`))
	fBuffered := &mitmproxy.Flow{
		StartTime: time.Now(),
		Stream:    false,
		Request:   &mitmproxy.Request{Method: http.MethodPost, URL: u, Header: make(http.Header)},
	}
	if got := addon.StreamRequestModifier(fBuffered, rawReader); got != rawReader {
		t.Fatalf("expected buffered POST StreamRequestModifier to return original reader untouched")
	}
	fStreaming := &mitmproxy.Flow{
		StartTime: time.Now(),
		Stream:    true,
		Request:   &mitmproxy.Request{Method: http.MethodPost, URL: u, Header: make(http.Header)},
	}
	if got := addon.StreamRequestModifier(fStreaming, rawReader); got == rawReader {
		t.Fatalf("expected streaming POST StreamRequestModifier to wrap reader with throttledReader")
	}
}

func TestSleepWithContextReturnsFalseOnCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(50 * time.Millisecond)
		cancel()
	}()
	start := time.Now()
	if sleepWithContext(ctx, 3000) {
		t.Fatalf("expected sleepWithContext to return false on context cancel")
	}
	if elapsed := time.Since(start); elapsed > 500*time.Millisecond {
		t.Fatalf("expected prompt return on cancel, took %v", elapsed)
	}
}
