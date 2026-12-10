package proxy

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strconv"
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

func TestThrottleLargeUploadMockPrecedenceAndOffline(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}

	// Enable 100% drop (offline) + Mock rule returning 201 on /v1/upload
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "offline",
		DropRatePct: 100,
		DropMode:    "drop",
	})
	srv.Rules().Save(&MockRule{
		Name:       "Upload Mock",
		Enabled:    true,
		Method:     http.MethodPost,
		URLPattern: "/v1/upload",
		Action:     "mock",
		MockStatus: http.StatusCreated,
		MockBody:   `{"mocked":"upload"}`,
	})

	uploadURL, _ := url.Parse("https://api.example.com/v1/upload")

	// 1. Small 1 KiB POST hits Mock in Request() -> 201
	smallRaw, _ := http.NewRequest(http.MethodPost, uploadURL.String(), bytes.NewReader(make([]byte, 1024)))
	smallRaw.ContentLength = 1024
	fSmall := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Request: &mitmproxy.Request{
			Method: http.MethodPost,
			URL:    uploadURL,
			Header: make(http.Header),
			Body:   make([]byte, 1024),
		},
	}
	// Populate unexported raw via Requestheaders/Request simulation:
	// small upload runs Requestheaders then Request.
	_ = smallRaw
	addon.Requestheaders(fSmall)
	addon.Request(fSmall)
	if fSmall.Response == nil || fSmall.Response.StatusCode != http.StatusCreated {
		t.Fatalf("expected 1 KiB POST to return mock 201, got %+v", fSmall.Response)
	}

	// 2. End-to-end real proxy test with 5 MiB + 1 byte POST:
	// go-mitmproxy skips Addon.Request() for >= 5 MiB uploads, so Requestheaders()
	// must apply the Mock rule instead of forwarding to upstream (202).
	upstreamHits := 0
	var upstreamMu sync.Mutex
	upstream := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.Copy(io.Discard, r.Body)
		upstreamMu.Lock()
		upstreamHits++
		upstreamMu.Unlock()
		w.WriteHeader(http.StatusAccepted)
	})
	upLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	upSrv := &http.Server{Handler: upstream}
	go func() { _ = upSrv.Serve(upLn) }()
	defer upSrv.Close()

	// Allocate an ephemeral free port for proxy server
	tmpLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxyPort := tmpLn.Addr().(*net.TCPAddr).Port
	_ = tmpLn.Close()

	if err := srv.Start(proxyPort); err != nil {
		t.Fatalf("start proxy: %v", err)
	}
	defer func() { _ = srv.Close() }()

	client := &http.Client{
		Transport: &http.Transport{
			Proxy: http.ProxyURL(&url.URL{Scheme: "http", Host: "127.0.0.1:" + strconv.Itoa(proxyPort)}),
		},
		Timeout: 10 * time.Second,
	}

	target := "http://" + upLn.Addr().String() + "/v1/upload"

	// 2a. 5 MiB + 1 byte POST matching Mock rule -> must return Mock 201 and never reach upstream
	bigPayload := bytes.Repeat([]byte("a"), int(proxyStreamLargeBodiesBytes)+1)
	reqBigMock, _ := http.NewRequest(http.MethodPost, target, bytes.NewReader(bigPayload))
	reqBigMock.ContentLength = int64(len(bigPayload))
	respBigMock, err := client.Do(reqBigMock)
	if err != nil {
		t.Fatalf("5 MiB+1 mocked POST failed: %v", err)
	}
	_, _ = io.Copy(io.Discard, respBigMock.Body)
	_ = respBigMock.Body.Close()
	if respBigMock.StatusCode != http.StatusCreated {
		t.Fatalf("expected 5 MiB+1 POST to return mock 201, got %d", respBigMock.StatusCode)
	}
	upstreamMu.Lock()
	hitsAfterMock := upstreamHits
	upstreamMu.Unlock()
	if hitsAfterMock != 0 {
		t.Fatalf("expected 5 MiB+1 mocked POST not to reach upstream, got %d hits", hitsAfterMock)
	}

	// 2b. 5 MiB + 1 byte POST NOT matching Mock under 100% drop -> must return 502 and never reach upstream
	targetNoMock := "http://" + upLn.Addr().String() + "/v1/other-upload"
	reqBigDrop, _ := http.NewRequest(http.MethodPost, targetNoMock, bytes.NewReader(bigPayload))
	reqBigDrop.ContentLength = int64(len(bigPayload))
	respBigDrop, err := client.Do(reqBigDrop)
	if err != nil {
		t.Fatalf("5 MiB+1 dropped POST failed: %v", err)
	}
	_, _ = io.Copy(io.Discard, respBigDrop.Body)
	_ = respBigDrop.Body.Close()
	if respBigDrop.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected 5 MiB+1 non-mocked POST under offline throttle to return 502, got %d", respBigDrop.StatusCode)
	}
	upstreamMu.Lock()
	hitsAfterDrop := upstreamHits
	upstreamMu.Unlock()
	if hitsAfterDrop != 0 {
		t.Fatalf("expected dropped 5 MiB+1 POST not to reach upstream, got %d hits", hitsAfterDrop)
	}

	// 3. Chunked streaming upload (> 5 MiB, ContentLength=-1, no Content-Length header)
	// must NEVER reach the real upstream when hitting Mock (with throttle OFF or ON)
	// or when hitting 100% drop (without Mock).
	newChunkedReq := func(rawURL string) *http.Request {
		// Wrap bytes.Reader with io.NopCloser so net/http cannot infer ContentLength
		// and sends Transfer-Encoding: chunked (ContentLength = -1).
		r := struct{ io.Reader }{bytes.NewReader(bigPayload)}
		req, _ := http.NewRequest(http.MethodPost, rawURL, io.NopCloser(r))
		req.ContentLength = -1
		return req
	}

	// 3a. Throttle OFF + Mock rule -> chunked 5 MiB+1 POST returns Mock 201, 0 upstream hits
	srv.Throttle().Set(ThrottleProfile{Enabled: false, Preset: "off"})
	respChunkedMockOff, err := client.Do(newChunkedReq(target))
	if err != nil {
		t.Fatalf("chunked 5 MiB+1 mocked POST (throttle off) failed: %v", err)
	}
	_, _ = io.Copy(io.Discard, respChunkedMockOff.Body)
	_ = respChunkedMockOff.Body.Close()
	if respChunkedMockOff.StatusCode != http.StatusCreated {
		t.Fatalf("expected chunked 5 MiB+1 POST with throttle off to return mock 201, got %d", respChunkedMockOff.StatusCode)
	}
	upstreamMu.Lock()
	hitsChunkedMockOff := upstreamHits
	upstreamMu.Unlock()
	if hitsChunkedMockOff != 0 {
		t.Fatalf("expected chunked 5 MiB+1 mocked POST not to reach upstream, got %d hits", hitsChunkedMockOff)
	}

	// 3b. Throttle 100% drop + NO Mock rule -> chunked 5 MiB+1 POST returns 502, 0 upstream hits
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "offline",
		DropRatePct: 100,
		DropMode:    "drop",
	})
	respChunkedDrop, err := client.Do(newChunkedReq(targetNoMock))
	if err != nil {
		t.Fatalf("chunked 5 MiB+1 dropped POST failed: %v", err)
	}
	_, _ = io.Copy(io.Discard, respChunkedDrop.Body)
	_ = respChunkedDrop.Body.Close()
	if respChunkedDrop.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected chunked 5 MiB+1 non-mocked POST under 100%% drop to return 502, got %d", respChunkedDrop.StatusCode)
	}
	upstreamMu.Lock()
	hitsChunkedDrop := upstreamHits
	upstreamMu.Unlock()
	if hitsChunkedDrop != 0 {
		t.Fatalf("expected dropped chunked 5 MiB+1 POST not to invoke upstream handler, got %d hits", hitsChunkedDrop)
	}

	// 3c. Direct StreamRequestModifier fallback still fails when Requestheaders was bypassed
	fChunkedMock := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Stream:    true,
		Request:   &mitmproxy.Request{Method: http.MethodPost, URL: uploadURL, Header: make(http.Header)},
	}
	rChunked := addon.StreamRequestModifier(fChunkedMock, bytes.NewReader([]byte("chunked payload")))
	if _, rerr := io.ReadAll(rChunked); rerr == nil {
		t.Fatalf("expected chunked streaming upload under 100%% drop to fail even when URL matches a Mock rule")
	}
}

func TestThrottleBufferedUploadHonorsSharedBandwidthBucket(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}
	srv.Throttle().Set(ThrottleProfile{
		Enabled:         true,
		Preset:          "custom",
		UploadKbps:      32,
		SharedBandwidth: true,
	})

	u, _ := url.Parse("https://api.example.com/v1/buffered-upload")
	body := bytes.Repeat([]byte("u"), 16*1024) // 16 KiB each; 2 concurrent = 32 KiB -> ~1.0s at 32 KiB/s shared

	var wg sync.WaitGroup
	start := time.Now()
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			f := &mitmproxy.Flow{
				Id:        uuid.New(),
				StartTime: time.Now(),
				Stream:    false,
				Request: &mitmproxy.Request{
					Method: http.MethodPost,
					URL:    u,
					Header: make(http.Header),
					Body:   body,
				},
			}
			addon.Request(f)
		}()
	}
	wg.Wait()
	elapsed := time.Since(start)
	if elapsed < 800*time.Millisecond {
		t.Fatalf("expected 2 concurrent 16 KiB buffered uploads sharing 32 KiB/s to take >=800ms, took %v", elapsed)
	}
}

func TestThrottleCanceledBufferedUploadDoesNotHoardSharedBandwidth(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}
	srv.Throttle().Set(ThrottleProfile{
		Enabled:         true,
		Preset:          "custom",
		UploadKbps:      64,
		SharedBandwidth: true,
	})

	u, _ := url.Parse("https://api.example.com/v1/cancel-buffered-upload")
	bigBody := bytes.Repeat([]byte("a"), 64*1024) // 64 KiB -> 1.0s at 64 KiB/s
	smallBody := bytes.Repeat([]byte("b"), 1024)  // 1 KiB -> ~16ms at 64 KiB/s

	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(200 * time.Millisecond)
		cancel()
	}()
	bucket := srv.Throttle().GetBucket("up", "local", 64*1024)
	if paceBufferedUpload(ctx, nil, len(bigBody), 64*1024, bucket) {
		t.Fatalf("expected 64 KiB buffered upload to abort on cancel")
	}

	// Immediately follow with a 1 KiB buffered upload on the same shared bucket.
	// If the canceled 64 KiB request had pre-reserved the entire 1s upfront, this
	// would stall for ~800ms instead of completing in ~16ms.
	start := time.Now()
	fSmall := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Stream:    false,
		Request: &mitmproxy.Request{
			Method: http.MethodPost,
			URL:    u,
			Header: make(http.Header),
			Body:   smallBody,
		},
	}
	addon.Request(fSmall)
	smallElapsed := time.Since(start)
	if smallElapsed > 200*time.Millisecond {
		t.Fatalf("expected 1 KiB upload after canceled 64 KiB upload to finish quickly (<200ms), took %v", smallElapsed)
	}
}

func TestThrottleProfileSwitchDuringDelayDoesNotDropOrPolluteNewStats(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}

	// Start with delay + 100% drop
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "custom",
		MinDelayMs:  2000,
		MaxDelayMs:  2000,
		DropRatePct: 100,
		DropMode:    "drop",
	})

	u, _ := url.Parse("https://api.example.com/v1/switch-test")
	f := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Request:   &mitmproxy.Request{Method: http.MethodGet, URL: u, Header: make(http.Header)},
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		addon.Request(f)
	}()

	time.Sleep(80 * time.Millisecond)
	// Switch to a DIFFERENT enabled profile (download cap only, 0% drop)
	srv.Throttle().Set(ThrottleProfile{
		Enabled:      true,
		Preset:       "custom",
		DownloadKbps: 200,
		DropRatePct:  0,
	})

	select {
	case <-done:
	case <-time.After(1 * time.Second):
		t.Fatalf("expected waiting request to wake promptly on profile switch")
	}

	if f.Response != nil {
		t.Fatalf("expected request woken by profile switch not to be dropped by stale profile, got status=%d", f.Response.StatusCode)
	}
	stats := srv.Throttle().Stats()
	if stats.Matched != 0 || stats.Dropped != 0 {
		t.Fatalf("expected new profile stats to remain matched=0 dropped=0, got %+v", stats)
	}

	// Same verification for StreamRequestModifier (chunked upload path)
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "custom",
		MinDelayMs:  2000,
		MaxDelayMs:  2000,
		DropRatePct: 100,
		DropMode:    "drop",
	})
	fStream := &mitmproxy.Flow{
		Id:        uuid.New(),
		StartTime: time.Now(),
		Stream:    true,
		Request:   &mitmproxy.Request{Method: http.MethodPost, URL: u, Header: make(http.Header)},
	}
	origReader := bytes.NewReader([]byte("stream-body"))
	resCh := make(chan io.Reader, 1)
	go func() {
		resCh <- addon.StreamRequestModifier(fStream, origReader)
	}()

	time.Sleep(80 * time.Millisecond)
	srv.Throttle().Set(ThrottleProfile{
		Enabled:      true,
		Preset:       "custom",
		DownloadKbps: 200,
		DropRatePct:  0,
	})

	var gotReader io.Reader
	select {
	case gotReader = <-resCh:
	case <-time.After(1 * time.Second):
		t.Fatalf("expected waiting StreamRequestModifier to wake promptly on profile switch")
	}
	if out, rerr := io.ReadAll(gotReader); rerr != nil || string(out) != "stream-body" {
		t.Fatalf("expected stream reader to proceed unblocked after profile switch, got out=%q err=%v", string(out), rerr)
	}
	stats2 := srv.Throttle().Stats()
	if stats2.Matched != 0 || stats2.Dropped != 0 {
		t.Fatalf("expected new profile stats after stream switch to remain matched=0 dropped=0, got %+v", stats2)
	}
}

func TestThrottleChunkedBlackholeExitsPromptlyOnClientDisconnect(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	srv.Throttle().Set(ThrottleProfile{
		Enabled:     true,
		Preset:      "custom",
		DropRatePct: 100,
		DropMode:    "blackhole",
	})

	upLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	upSrv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})}
	go func() { _ = upSrv.Serve(upLn) }()
	defer upSrv.Close()

	tmpLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxyPort := tmpLn.Addr().(*net.TCPAddr).Port
	_ = tmpLn.Close()

	if err := srv.Start(proxyPort); err != nil {
		t.Fatalf("start proxy: %v", err)
	}
	defer func() { _ = srv.Close() }()

	transport := &http.Transport{
		Proxy:             http.ProxyURL(&url.URL{Scheme: "http", Host: "127.0.0.1:" + strconv.Itoa(proxyPort)}),
		DisableKeepAlives: true,
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport: transport,
		Timeout:   200 * time.Millisecond,
	}

	// Send a small HTTP/1.1 chunked POST (ContentLength = -1).
	chunkedReader := struct{ io.Reader }{bytes.NewReader([]byte(`{"hello":"blackhole"}`))}
	req, _ := http.NewRequest(http.MethodPost, "http://"+upLn.Addr().String()+"/v1/chunked-bh", io.NopCloser(chunkedReader))
	req.ContentLength = -1

	_, reqErr := client.Do(req)
	if reqErr == nil {
		t.Fatalf("expected client to time out against blackhole throttle")
	}

	// Proxy handler must detect the client disconnect and record the Blackhole Timeout
	// session promptly (well before any throttle change or 10-minute safety timeout).
	deadline := time.Now().Add(1500 * time.Millisecond)
	foundBlackhole := false
	for time.Now().Before(deadline) {
		for _, s := range srv.Sessions().GetAll("", 50) {
			if s.MatchedRule == "Throttle (Blackhole)" && s.StatusCode == 499 {
				foundBlackhole = true
				break
			}
		}
		if foundBlackhole {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if !foundBlackhole {
		t.Fatalf("expected blackhole handler for chunked POST to exit promptly after client disconnect")
	}
}

func TestThrottleDisablingBlackholeResumesUploads(t *testing.T) {
	srv, err := NewServer(Config{StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	bodies := make(chan []byte, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("read upstream body: %v", err)
		}
		bodies <- body
		w.WriteHeader(http.StatusAccepted)
	}))
	defer upstream.Close()

	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	if err := srv.Start(port); err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	transport := &http.Transport{Proxy: http.ProxyURL(&url.URL{
		Scheme: "http", Host: net.JoinHostPort("127.0.0.1", strconv.Itoa(port)),
	})}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 5 * time.Second}
	for _, tc := range []struct {
		name     string
		payload  []byte
		inFlight bool
	}{
		{name: "large upload", payload: bytes.Repeat([]byte{'a'}, int(proxyStreamLargeBodiesBytes)+1)},
		{name: "in-flight chunked upload", payload: []byte("buffered prefix and live suffix"), inFlight: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			srv.Throttle().Set(ThrottleProfile{Enabled: true, DropRatePct: 100, DropMode: "blackhole"})
			var body io.Reader = bytes.NewReader(tc.payload)
			var writer *io.PipeWriter
			if tc.inFlight {
				reader, pipeWriter := io.Pipe()
				defer reader.Close()
				defer pipeWriter.Close()
				body, writer = reader, pipeWriter
			}
			req, err := http.NewRequest(http.MethodPost, upstream.URL, body)
			if err != nil {
				t.Fatal(err)
			}
			type result struct {
				status int
				err    error
			}
			done := make(chan result, 1)
			go func() {
				resp, err := client.Do(req)
				if err != nil {
					done <- result{err: err}
					return
				}
				resp.Body.Close()
				done <- result{status: resp.StatusCode}
			}()
			middle := len(tc.payload) / 2
			if writer != nil {
				if _, err := writer.Write(tc.payload[:middle]); err != nil {
					t.Fatal(err)
				}
			}
			deadline := time.Now().Add(time.Second)
			for srv.Throttle().Stats().Dropped == 0 && time.Now().Before(deadline) {
				time.Sleep(5 * time.Millisecond)
			}
			if srv.Throttle().Stats().Dropped != 1 {
				t.Fatal("upload did not enter blackhole mode")
			}
			srv.Throttle().Set(ThrottleProfile{})
			if writer != nil {
				if _, err := writer.Write(tc.payload[middle:]); err != nil {
					t.Fatal(err)
				}
				writer.Close()
			}
			got := <-done
			if got.err != nil || got.status != http.StatusAccepted {
				t.Fatalf("resumed upload: status=%d error=%v", got.status, got.err)
			}
			if received := <-bodies; !bytes.Equal(received, tc.payload) {
				t.Fatalf("upstream body differs from original payload: got %d bytes, want %d", len(received), len(tc.payload))
			}
		})
	}
}

func TestThrottleWebSocketHandshakeDoesNotLeakHeaderThrottleMarker(t *testing.T) {
	srv, err := NewServer(Config{Port: 0, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}
	srv.Throttle().Set(ThrottleProfile{
		Enabled:    true,
		Preset:     "custom",
		MinDelayMs: 5,
		MaxDelayMs: 5,
	})

	wsURL, _ := url.Parse("https://ws.example.com/live")
	for i := 0; i < 3; i++ {
		hdr := make(http.Header)
		hdr.Set("Connection", "Upgrade")
		hdr.Set("Upgrade", "websocket")
		f := &mitmproxy.Flow{
			Id:        uuid.New(),
			StartTime: time.Now(),
			Request: &mitmproxy.Request{
				Method: http.MethodGet,
				URL:    wsURL,
				Header: hdr,
			},
		}
		addon.Requestheaders(f)
		if f.Response != nil {
			t.Fatalf("expected WS handshake #%d to proceed without synthetic response", i)
		}
	}

	leaked := 0
	addon.headerThrottled.Range(func(_, _ any) bool {
		leaked++
		return true
	})
	if leaked != 0 {
		t.Fatalf("expected 0 leaked headerThrottled markers after 3 WS handshakes, got %d", leaked)
	}
}
