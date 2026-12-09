package proxy

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/url"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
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

func TestThrottleHostPatternEdgeCases(t *testing.T) {
	// Comma/space-only HostPattern should NOT silently block all hosts
	blankComma := ThrottleProfile{
		Enabled:     true,
		MinDelayMs:  100,
		MaxDelayMs:  100,
		HostPattern: " , ， ; ",
	}
	if !blankComma.Matches("local", "any.example.org:443") {
		t.Fatalf("expected separator-only HostPattern to match all hosts")
	}

	// Chinese comma, semicolon, URL scheme/path pasted by QA, and IPv6 host:port
	multi := ThrottleProfile{
		Enabled:     true,
		MinDelayMs:  100,
		MaxDelayMs:  100,
		HostPattern: "*.a.com，https://api.b.com/v1/users; ::1",
	}
	if !multi.Matches("local", "sub.a.com:443") {
		t.Fatalf("expected Chinese-comma wildcard host to match")
	}
	if !multi.Matches("local", "api.b.com:8443") {
		t.Fatalf("expected URL-normalized host pattern to match")
	}
	if !multi.Matches("local", "[::1]:8443") {
		t.Fatalf("expected IPv6 host with port to match")
	}
	if multi.Matches("local", "other.org") {
		t.Fatalf("expected unrelated host not to match")
	}
}

func TestThrottleLiveDisableUnblocksSleepAndReader(t *testing.T) {
	store := NewThrottleStore(t.TempDir())
	store.Set(ThrottleProfile{
		Enabled:      true,
		Preset:       "2g",
		MinDelayMs:   5000,
		MaxDelayMs:   5000,
		DownloadKbps: 2, // very slow: 2 KB/s
	})

	_, abortCh := store.GetWithSignal()
	go func() {
		time.Sleep(60 * time.Millisecond)
		store.Set(ThrottleProfile{Enabled: false, Preset: "off"})
	}()

	// 1. Sleep wakes up promptly and returns true (NOT client canceled)
	start := time.Now()
	if ok := sleepWithContextOrAbort(context.Background(), abortCh, 5000); !ok {
		t.Fatalf("expected live disable to wake sleepWithContextOrAbort with true")
	}
	if elapsed := time.Since(start); elapsed > 600*time.Millisecond {
		t.Fatalf("expected prompt wakeup on live disable, took %v", elapsed)
	}

	// 2. Active throttledReader switches to full speed immediately on disable
	store.Set(ThrottleProfile{Enabled: true, Preset: "2g", DownloadKbps: 2})
	_, abortCh2 := store.GetWithSignal()
	payload := bytes.Repeat([]byte("z"), 32*1024) // would take 16s at 2 KB/s
	doneCalled := false
	r := newThrottledReaderWithOptions(
		bytes.NewReader(payload),
		2*1024,
		context.Background(),
		abortCh2,
		nil,
		func() { doneCalled = true },
	)
	go func() {
		time.Sleep(60 * time.Millisecond)
		store.Set(ThrottleProfile{Enabled: false, Preset: "off"})
	}()
	readStart := time.Now()
	out, err := io.ReadAll(r)
	readElapsed := time.Since(readStart)
	if err != nil {
		t.Fatalf("unexpected read err on live disable: %v", err)
	}
	if len(out) != len(payload) {
		t.Fatalf("expected full %d bytes, got %d", len(payload), len(out))
	}
	if readElapsed > 1000*time.Millisecond {
		t.Fatalf("expected unthrottled fast completion after disable, took %v", readElapsed)
	}
	if !doneCalled {
		t.Fatalf("expected onDone callback to fire on EOF")
	}
}

func TestThrottleAddonTimeoutCancelLargeUploadMockPrecedenceAndResponseDuration(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}
	u, _ := url.Parse("https://api.example.com/v1/items")

	// 1. DropMode=timeout returns 504 + Throttle (Timeout)
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "offline",
		DropRatePct: 100,
		DropMode:    "timeout",
	})
	fTimeout := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Request:   &mitmproxy.Request{Method: http.MethodGet, URL: u, Header: make(http.Header)},
	}
	addon.Request(fTimeout)
	if fTimeout.Response == nil || fTimeout.Response.StatusCode != http.StatusGatewayTimeout {
		t.Fatalf("expected 504 timeout response, got %+v", fTimeout.Response)
	}

	// 2. Per-URL Mock rule takes precedence over global 100% drop
	srv.Rules().Save(&MockRule{
		Name:       "Items Mock",
		Enabled:    true,
		Method:     http.MethodGet,
		URLPattern: "/v1/items",
		Action:     "mock",
		MockStatus: http.StatusCreated,
		MockBody:   `{"mocked":true}`,
	})
	fMock := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Request:   &mitmproxy.Request{Method: http.MethodGet, URL: u, Header: make(http.Header)},
	}
	addon.Request(fMock)
	if fMock.Response == nil || fMock.Response.StatusCode != http.StatusCreated {
		t.Fatalf("expected per-URL mock rule (201) to take precedence over throttle, got %+v", fMock.Response)
	}

	// 3. Streaming chunked large upload (f.Stream=true) is dropped in StreamRequestModifier
	largeURL, _ := url.Parse("https://upload.example.com/v1/video")
	fChunked := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Stream:    true,
		Request:   &mitmproxy.Request{Method: http.MethodPost, URL: largeURL, Header: make(http.Header)},
	}
	dropReader := addon.StreamRequestModifier(fChunked, bytes.NewReader([]byte("big chunked payload")))
	if _, rerr := io.ReadAll(dropReader); rerr == nil {
		t.Fatalf("expected chunked streaming upload under 100%% drop to return failing reader error")
	}

	// 4. Context cancel during delay short-circuits with 499
	srv.Throttle().Set(ThrottleProfile{
		Enabled:    true,
		Preset:     "slow_fixed",
		MinDelayMs: 3000,
		MaxDelayMs: 3000,
	})
	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(50 * time.Millisecond)
		cancel()
	}()
	rawCancelReq, _ := http.NewRequestWithContext(ctx, http.MethodGet, largeURL.String(), nil)
	// Manually test sleepWithContextOrAbort + 499 path using flowContext fallback check
	if sleepWithContextOrAbort(rawCancelReq.Context(), nil, 3000) {
		t.Fatalf("expected canceled request context to abort sleep with false")
	}

	// 5. Response() tags session with Throttle label, streams via BodyReader, and updates DurationMs on EOF
	srv.Throttle().Set(ThrottleProfile{
		Enabled:      true,
		Preset:       "3g",
		DownloadKbps: 32,
	})
	body := bytes.Repeat([]byte("r"), 8*1024) // ~250ms at 32 KB/s
	fResp := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Request:   &mitmproxy.Request{Method: http.MethodGet, URL: largeURL, Header: make(http.Header)},
		Response: &mitmproxy.Response{
			StatusCode: http.StatusOK,
			Header:     http.Header{"Content-Type": []string{"application/octet-stream"}},
			Body:       body,
		},
	}
	addon.Response(fResp)
	if fResp.Response.Body != nil || fResp.Response.BodyReader == nil {
		t.Fatalf("expected buffered Response to switch Body into throttled BodyReader")
	}
	sessBefore := srv.Sessions().GetByID(fResp.Id.String())
	if sessBefore == nil || sessBefore.MatchedRule != "Throttle (3G)" || sessBefore.IsMocked {
		t.Fatalf("expected session tagged with Throttle (3G) and IsMocked=false, got %+v", sessBefore)
	}
	readOut, rerr := io.ReadAll(fResp.Response.BodyReader)
	if rerr != nil || len(readOut) != len(body) {
		t.Fatalf("unexpected throttled response read: len=%d err=%v", len(readOut), rerr)
	}
	sessAfter := srv.Sessions().GetByID(fResp.Id.String())
	if sessAfter == nil || sessAfter.DurationMs < 150 {
		t.Fatalf("expected session DurationMs to update after throttled download, got %+v", sessAfter)
	}

	// 6. StreamResponseModifier skips X-Mocked-By responses and wraps normal streaming responses
	rawStream := bytes.NewReader([]byte("stream"))
	fMockedStream := &mitmproxy.Flow{
		Stream:   true,
		Request:  &mitmproxy.Request{Method: http.MethodGet, URL: largeURL, Header: make(http.Header)},
		Response: &mitmproxy.Response{Header: http.Header{"X-Mocked-By": []string{"ADB-Tool-Proxy"}}},
	}
	if got := addon.StreamResponseModifier(fMockedStream, rawStream); got != rawStream {
		t.Fatalf("expected StreamResponseModifier to skip X-Mocked-By responses")
	}
	fRealStream := &mitmproxy.Flow{
		Stream:   true,
		Request:  &mitmproxy.Request{Method: http.MethodGet, URL: largeURL, Header: make(http.Header)},
		Response: &mitmproxy.Response{Header: make(http.Header)},
	}
	if got := addon.StreamResponseModifier(fRealStream, rawStream); got == rawStream {
		t.Fatalf("expected StreamResponseModifier to wrap streaming response with throttledReader")
	}
}

func TestThrottleBlackholeStatsWebSocketSharedBucketAndExcludeMode(t *testing.T) {
	// 1. HostMode=exclude skips matching hosts and throttles everything else
	excl := (ThrottleProfile{
		Enabled:     true,
		MinDelayMs:  200,
		MaxDelayMs:  200,
		HostPattern: "*.analytics.test, login.example.com",
		HostMode:    "exclude",
	}).Normalize()
	if excl.HostMode != "exclude" {
		t.Fatalf("expected hostMode=exclude, got %q", excl.HostMode)
	}
	if excl.Matches("local", "v1.analytics.test:443") {
		t.Fatalf("expected excluded wildcard host not to match")
	}
	if excl.Matches("local", "login.example.com") {
		t.Fatalf("expected excluded host not to match")
	}
	if !excl.Matches("local", "api.shop.com") {
		t.Fatalf("expected non-excluded host to match")
	}

	// 2. Blackhole hang respects ctx cancel (returns false) and live disable (returns true)
	store := NewThrottleStore(t.TempDir())
	store.Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "custom",
		DropRatePct: 100,
		DropMode:    "blackhole",
	})
	if store.Get().DropMode != "blackhole" {
		t.Fatalf("expected normalized DropMode=blackhole, got %q", store.Get().DropMode)
	}
	ctxCancel, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(50 * time.Millisecond)
		cancel()
	}()
	_, abortCh := store.GetWithSignal()
	if hangUntilCancelOrAbort(ctxCancel, abortCh) {
		t.Fatalf("expected blackhole hang to return false on client context cancel")
	}

	go func() {
		time.Sleep(50 * time.Millisecond)
		store.Set(ThrottleProfile{Enabled: false, Preset: "off"})
	}()
	if !hangUntilCancelOrAbort(context.Background(), abortCh) {
		t.Fatalf("expected blackhole hang to return true when user disables throttle")
	}

	// 3. WebSocket upgrade handshake in Requestheaders honors offline 100% drop + updates stats
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "offline",
		DropRatePct: 100,
		DropMode:    "drop",
	})
	wsURL, _ := url.Parse("https://ws.example.com/socket")
	wsHeader := make(http.Header)
	wsHeader.Set("Connection", "Upgrade")
	wsHeader.Set("Upgrade", "websocket")
	fWS := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Request:   &mitmproxy.Request{Method: http.MethodGet, URL: wsURL, Header: wsHeader},
	}
	addon.Requestheaders(fWS)
	if fWS.Response == nil || fWS.Response.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected WebSocket upgrade under offline throttle to be dropped with 502, got %+v", fWS.Response)
	}
	stats := srv.Throttle().Stats()
	if stats.Matched != 1 || stats.Dropped != 1 {
		t.Fatalf("expected matched=1 dropped=1, got %+v", stats)
	}
	// Updating profile resets counters
	srv.Throttle().Set(ThrottleProfile{Enabled: false, Preset: "off"})
	resetStats := srv.Throttle().Stats()
	if resetStats.Matched != 0 || resetStats.Dropped != 0 {
		t.Fatalf("expected stats reset after Set(), got %+v", resetStats)
	}

	// 4. Shared bandwidth bucket caps aggregate rate across concurrent readers
	srv.Throttle().Set(ThrottleProfile{
		Enabled:         true,
		Preset:          "custom",
		DownloadKbps:    32,
		SharedBandwidth: true,
	})
	bucket := srv.Throttle().GetBucket("down", "usb:SER_1", 32*1024)
	payload := bytes.Repeat([]byte("s"), 8*1024) // 8KB each * 2 = 16KB -> ~500ms at 32KB/s aggregate
	var wg sync.WaitGroup
	start := time.Now()
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			r := newThrottledReaderWithOptions(bytes.NewReader(payload), 32*1024, context.Background(), nil, bucket, nil)
			_, _ = io.ReadAll(r)
		}()
	}
	wg.Wait()
	elapsed := time.Since(start)
	if elapsed < 320*time.Millisecond {
		t.Fatalf("expected 2 concurrent readers sharing 32KB/s bucket for 16KB total to take >=320ms, took %v", elapsed)
	}
}
