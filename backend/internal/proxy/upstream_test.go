package proxy

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestUpstreamConfigNormalizeValidateAndSelfLoopGuard(t *testing.T) {
	// Pasting full URL into Host normalizes cleanly
	norm := (UpstreamConfig{
		Enabled: true,
		Host:    "socks5://user:pass@127.0.0.1:7891",
	}).Normalize()
	if norm.Scheme != "socks5" || norm.Host != "127.0.0.1" || norm.Port != 7891 || norm.Username != "user" || norm.Password != "pass" {
		t.Fatalf("unexpected normalized config: %+v", norm)
	}
	if got := norm.Address(); got != "socks5://127.0.0.1:7891" {
		t.Fatalf("Address() must omit credentials, got %q", got)
	}

	lanIPs := []string{"192.168.1.25"}
	// Self-loop guards
	for _, badHost := range []string{"127.0.0.1", "localhost", "::1", "0.0.0.0", "192.168.1.25"} {
		cfg := UpstreamConfig{Enabled: true, Scheme: "http", Host: badHost, Port: 8899}
		if err := cfg.Validate(8899, lanIPs); err == nil {
			t.Fatalf("expected self-loop validation error for %s:8899", badHost)
		}
	}

	// Valid external port passes
	okCfg := UpstreamConfig{
		Enabled:     true,
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        7890,
		BypassLocal: true,
		BypassHosts: "*.corp.internal, 172.20.0.0/16, <local>",
	}
	if err := okCfg.Validate(8899, lanIPs); err != nil {
		t.Fatalf("expected valid upstream config, got err: %v", err)
	}

	// Bypass checks
	for _, host := range []string{
		"mitm.it",
		"adb.tool",
		"localhost:8080",
		"127.0.0.1:9876",
		"192.168.1.50:80",
		"10.0.0.8",
		"printer.local",
		"api.corp.internal:443",
		"172.20.5.9:8443",
		"intranet",
	} {
		if !okCfg.ShouldBypass(host) {
			t.Fatalf("expected %q to bypass upstream", host)
		}
	}
	for _, host := range []string{"api.github.com:443", "8.8.8.8:443", "www.google.com"} {
		if okCfg.ShouldBypass(host) {
			t.Fatalf("expected public host %q NOT to bypass upstream", host)
		}
	}
}

func TestUpstreamStorePersistenceAndAutoChainRevert(t *testing.T) {
	dir := t.TempDir()
	store := NewUpstreamStore(dir)

	// 1. Save manual config
	manual := UpstreamConfig{
		Enabled:     false,
		Scheme:      "http",
		Host:        "10.1.1.2",
		Port:        3128,
		BypassLocal: true,
	}
	if _, err := store.Set(manual, 8899, nil); err != nil {
		t.Fatalf("Set manual failed: %v", err)
	}

	// 2. Auto-chain from OS proxy (e.g. Clash 7890)
	chained, err := store.ActivateAutoChain(UpstreamConfig{
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        7890,
		BypassLocal: true,
	}, 8899, nil)
	if err != nil {
		t.Fatalf("ActivateAutoChain failed: %v", err)
	}
	if !chained.Enabled || !chained.AutoChained || chained.Port != 7890 {
		t.Fatalf("unexpected auto-chained config: %+v", chained)
	}

	// Reload from disk preserves both active chain and backup of prior manual config
	reloaded := NewUpstreamStore(dir)
	if got := reloaded.Get(); !got.Enabled || !got.AutoChained || got.Port != 7890 {
		t.Fatalf("unexpected reloaded auto-chained config: %+v", got)
	}

	// 3. RevertAutoChain restores original manual config
	reverted, err := reloaded.RevertAutoChain()
	if err != nil {
		t.Fatalf("RevertAutoChain failed: %v", err)
	}
	if reverted.Enabled || reverted.AutoChained || reverted.Host != "10.1.1.2" || reverted.Port != 3128 {
		t.Fatalf("expected RevertAutoChain to restore prior manual config, got %+v", reverted)
	}

	// 4. If user manually edits upstream while auto-chained, RevertAutoChain must NOT clobber it
	if _, err := reloaded.ActivateAutoChain(UpstreamConfig{Scheme: "http", Host: "127.0.0.1", Port: 7890}, 8899, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := reloaded.Set(UpstreamConfig{Enabled: true, Scheme: "socks5", Host: "127.0.0.1", Port: 10808, BypassLocal: true}, 8899, nil); err != nil {
		t.Fatal(err)
	}
	afterRevert, err := reloaded.RevertAutoChain()
	if err != nil {
		t.Fatalf("RevertAutoChain failed: %v", err)
	}
	if !afterRevert.Enabled || afterRevert.AutoChained || afterRevert.Port != 10808 || afterRevert.Scheme != "socks5" {
		t.Fatalf("expected manual upstream to survive RevertAutoChain, got %+v", afterRevert)
	}
}

func TestExtractSnapshotUpstreamMacAndWindows(t *testing.T) {
	macSnap := &sysProxySnapshot{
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
	}
	gotMac := extractSnapshotUpstreams(macSnap, 8899, "system_proxy")
	if gotMac.Unified == nil || gotMac.Unified.Scheme != "http" || gotMac.Unified.Host != "127.0.0.1" || gotMac.Unified.Port != 7890 {
		t.Fatalf("expected macOS unified HTTP 7890 preferred over SOCKS5, got %+v", gotMac)
	}

	// Split HTTP vs HTTPS endpoints on macOS are preserved instead of collapsing to HTTPS only
	macSplit := &sysProxySnapshot{
		ServiceName:   "Wi-Fi",
		WebEnabled:    true,
		WebHost:       "127.0.0.1",
		WebPort:       8080,
		SecureEnabled: true,
		SecureHost:    "127.0.0.1",
		SecurePort:    8443,
	}
	gotSplit := extractSnapshotUpstreams(macSplit, 8899, "system_proxy")
	if gotSplit.Unified != nil || gotSplit.HTTP == nil || gotSplit.HTTPS == nil {
		t.Fatalf("expected split HTTP/HTTPS endpoints, got %+v", gotSplit)
	}
	if gotSplit.HTTP.Port != 8080 || gotSplit.HTTPS.Port != 8443 {
		t.Fatalf("expected HTTP=8080 and HTTPS=8443, got HTTP=%+v HTTPS=%+v", gotSplit.HTTP, gotSplit.HTTPS)
	}
	if len(gotSplit.Candidates) != 2 {
		t.Fatalf("expected both split candidates exposed, got %+v", gotSplit.Candidates)
	}
	splitCfg := gotSplit.toAutoChainConfig(nil)
	if splitCfg == nil || !splitCfg.HasProtocolRoutes() || splitCfg.HTTPEndpoint.Port != 8080 || splitCfg.HTTPSEndpoint.Port != 8443 {
		t.Fatalf("unexpected split auto-chain config: %+v", splitCfg)
	}

	// SOCKS5-only macOS config
	macSocksOnly := &sysProxySnapshot{
		ServiceName:  "Wi-Fi",
		SocksEnabled: true,
		SocksHost:    "127.0.0.1",
		SocksPort:    1080,
	}
	gotSocks := extractSnapshotUpstreams(macSocksOnly, 8899, "system_proxy")
	if gotSocks.Unified == nil || gotSocks.Unified.Scheme != "socks5" || gotSocks.Unified.Port != 1080 {
		t.Fatalf("expected macOS SOCKS5 1080 fallback, got %+v", gotSocks)
	}

	// Excludes ADB Tool's own port
	selfSnap := &sysProxySnapshot{
		WebEnabled:    true,
		WebHost:       "127.0.0.1",
		WebPort:       8899,
		SecureEnabled: true,
		SecureHost:    "127.0.0.1",
		SecurePort:    8899,
	}
	if got := extractSnapshotUpstreams(selfSnap, 8899, "system_proxy"); !got.isEmpty() {
		t.Fatalf("expected own proxy port 8899 to be excluded, got %+v", got)
	}

	// Windows per-protocol ProxyServer (unified)
	winSnap := &sysProxySnapshot{
		WinProxyEnable: 1,
		WinProxyServer: "http=127.0.0.1:10809;https=127.0.0.1:10809;socks=127.0.0.1:10808",
	}
	gotWin := extractSnapshotUpstreams(winSnap, 8899, "system_proxy_backup")
	if gotWin.Unified == nil || gotWin.Unified.Scheme != "http" || gotWin.Unified.Host != "127.0.0.1" || gotWin.Unified.Port != 10809 {
		t.Fatalf("expected Windows unified HTTP 10809 candidate, got %+v", gotWin)
	}

	// Windows per-protocol ProxyServer (split HTTP vs HTTPS)
	winSplit := &sysProxySnapshot{
		WinProxyEnable: 1,
		WinProxyServer: "http=127.0.0.1:8081;https=127.0.0.1:8444",
	}
	gotWinSplit := extractSnapshotUpstreams(winSplit, 8899, "system_proxy")
	if gotWinSplit.Unified != nil || gotWinSplit.HTTP == nil || gotWinSplit.HTTPS == nil || gotWinSplit.HTTP.Port != 8081 || gotWinSplit.HTTPS.Port != 8444 {
		t.Fatalf("expected Windows split HTTP=8081 / HTTPS=8444, got %+v", gotWinSplit)
	}
}

func TestProxyChainsRequestsThroughLiveUpstreamProxyAndHotSwitches(t *testing.T) {
	for _, k := range []string{"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(k, "")
	}
	// 1. Target origin server
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Origin", "reached")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("hello-origin"))
	}))
	defer origin.Close()

	// 2. Mock external HTTP upstream proxy (simulating Clash/Surge VPN)
	var upstreamHits atomic.Int32
	mockUpstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		upstreamHits.Add(1)
		outReq, err := http.NewRequestWithContext(r.Context(), r.Method, r.URL.String(), r.Body)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		outReq.Header = r.Header.Clone()
		resp, err := http.DefaultTransport.RoundTrip(outReq)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		for k, vals := range resp.Header {
			for _, v := range vals {
				w.Header().Add(k, v)
			}
		}
		w.Header().Set("X-Via-Upstream", "mock-vpn")
		w.WriteHeader(resp.StatusCode)
		_, _ = io.Copy(w, resp.Body)
	}))
	defer mockUpstream.Close()
	upURL, _ := url.Parse(mockUpstream.URL)
	upPort, _ := strconv.Atoi(upURL.Port())

	// 3. Start ADB Tool proxy on an ephemeral port
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxyPort := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()

	srv, err := NewServer(Config{Port: proxyPort, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	if err := srv.Start(proxyPort); err != nil {
		t.Fatalf("start proxy: %v", err)
	}
	defer func() { _ = srv.Close() }()

	transport := &http.Transport{
		Proxy: http.ProxyURL(&url.URL{Scheme: "http", Host: "127.0.0.1:" + strconv.Itoa(proxyPort)}),
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{Transport: transport, Timeout: 5 * time.Second}

	doReq := func() (string, string) {
		t.Helper()
		resp, err := client.Get(origin.URL + "/ping")
		if err != nil {
			t.Fatalf("request through proxy failed: %v", err)
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(resp.Body)
		return resp.Header.Get("X-Via-Upstream"), strings.TrimSpace(string(body))
	}

	// Step A: Upstream disabled -> direct to origin
	via, body := doReq()
	if via != "" || body != "hello-origin" {
		t.Fatalf("expected direct response without upstream header, got via=%q body=%q", via, body)
	}
	if upstreamHits.Load() != 0 {
		t.Fatalf("expected 0 upstream hits while disabled, got %d", upstreamHits.Load())
	}

	// Step B: Hot-enable upstream (without restarting proxy) with BypassLocal=false so 127.0.0.1 origin is chained
	if _, err := srv.SetUpstream(UpstreamConfig{
		Enabled:     true,
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        upPort,
		BypassLocal: false,
	}); err != nil {
		t.Fatalf("SetUpstream failed: %v", err)
	}

	via, body = doReq()
	if via != "mock-vpn" || body != "hello-origin" {
		t.Fatalf("expected chained response via mock-vpn, got via=%q body=%q", via, body)
	}
	if upstreamHits.Load() != 1 {
		t.Fatalf("expected 1 upstream hit after enabling upstream, got %d", upstreamHits.Load())
	}

	// Step C: Enable BypassLocal=true -> 127.0.0.1 origin bypasses upstream directly
	if _, err := srv.SetUpstream(UpstreamConfig{
		Enabled:     true,
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        upPort,
		BypassLocal: true,
	}); err != nil {
		t.Fatalf("SetUpstream bypassLocal failed: %v", err)
	}
	via, body = doReq()
	if via != "" || body != "hello-origin" {
		t.Fatalf("expected local origin to bypass upstream when BypassLocal=true, got via=%q body=%q", via, body)
	}
	if upstreamHits.Load() != 1 {
		t.Fatalf("expected upstream hit count to remain 1 on bypassed request, got %d", upstreamHits.Load())
	}

	// Step D: Connectivity test helper succeeds against running mock upstream
	res := srv.TestUpstream(context.Background(), UpstreamConfig{
		Enabled: true,
		Scheme:  "http",
		Host:    "127.0.0.1",
		Port:    upPort,
	})
	if !res.Reachable {
		t.Fatalf("expected TestUpstream to report reachable, got %+v", res)
	}

	// Step E: Hot-disable upstream -> direct again
	if _, err := srv.SetUpstream(UpstreamConfig{Enabled: false, BypassLocal: true}); err != nil {
		t.Fatalf("disable upstream failed: %v", err)
	}
	via, body = doReq()
	if via != "" || body != "hello-origin" {
		t.Fatalf("expected direct response after disabling upstream, got via=%q body=%q", via, body)
	}
}

// newMockForwardProxyHandler creates a test HTTP/CONNECT proxy handler that optionally
// verifies an exact expected Proxy-Authorization header and counts HTTP vs CONNECT hits.
func newMockForwardProxyHandler(
	expectedAuth string,
	tag string,
	httpHits *atomic.Int32,
	connectHits *atomic.Int32,
	capturedAuthMu *sync.Mutex,
	capturedAuths *[]string,
) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth := r.Header.Get("Proxy-Authorization")
		if capturedAuthMu != nil && capturedAuths != nil {
			capturedAuthMu.Lock()
			*capturedAuths = append(*capturedAuths, r.Method+":"+gotAuth)
			capturedAuthMu.Unlock()
		}
		if expectedAuth != "" && gotAuth != expectedAuth {
			w.Header().Set("Proxy-Authenticate", `Basic realm="mock-upstream"`)
			http.Error(w, "invalid proxy auth: "+gotAuth, http.StatusProxyAuthRequired)
			return
		}
		if r.Method == http.MethodConnect {
			if connectHits != nil {
				connectHits.Add(1)
			}
			targetConn, err := net.DialTimeout("tcp", r.Host, 3*time.Second)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadGateway)
				return
			}
			hj, ok := w.(http.Hijacker)
			if !ok {
				_ = targetConn.Close()
				http.Error(w, "no hijack", http.StatusInternalServerError)
				return
			}
			clientConn, _, err := hj.Hijack()
			if err != nil {
				_ = targetConn.Close()
				return
			}
			_, _ = io.WriteString(clientConn, "HTTP/1.1 200 Connection Established\r\n\r\n")
			var wg sync.WaitGroup
			wg.Add(2)
			go func() {
				defer wg.Done()
				_, _ = io.Copy(targetConn, clientConn)
				closeWriteOrConn(targetConn)
			}()
			go func() {
				defer wg.Done()
				_, _ = io.Copy(clientConn, targetConn)
				closeWriteOrConn(clientConn)
			}()
			wg.Wait()
			_ = clientConn.Close()
			_ = targetConn.Close()
			return
		}
		if httpHits != nil {
			httpHits.Add(1)
		}
		outReq, err := http.NewRequestWithContext(r.Context(), r.Method, r.URL.String(), r.Body)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		outReq.Header = r.Header.Clone()
		outReq.Header.Del("Proxy-Authorization")
		resp, err := http.DefaultTransport.RoundTrip(outReq)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		defer resp.Body.Close()
		for k, vals := range resp.Header {
			for _, v := range vals {
				w.Header().Add(k, v)
			}
		}
		if tag != "" {
			w.Header().Set("X-Via-Upstream", tag)
		}
		w.WriteHeader(resp.StatusCode)
		_, _ = io.Copy(w, resp.Body)
	})
}

func startTestProxyServer(t *testing.T, upstreamRoots *x509.CertPool) (*Server, int, *http.Client) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	proxyPort := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()

	srv, err := NewServer(Config{Port: proxyPort, StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	srv.upstreamRootCAs = upstreamRoots
	if err := srv.Start(proxyPort); err != nil {
		t.Fatalf("start proxy: %v", err)
	}
	t.Cleanup(func() { _ = srv.Close() })

	// The released library issues the client-facing certificate from SNI,
	// which clients omit for IP literals. The passthrough assertions below
	// instead verify the target certificate with an explicit trust pool.
	tr := &http.Transport{
		Proxy:             http.ProxyURL(&url.URL{Scheme: "http", Host: "127.0.0.1:" + strconv.Itoa(proxyPort)}),
		TLSClientConfig:   &tls.Config{InsecureSkipVerify: true},
		ForceAttemptHTTP2: true,
	}
	t.Cleanup(tr.CloseIdleConnections)
	client := &http.Client{Transport: tr, Timeout: 5 * time.Second}
	return srv, proxyPort, client
}

func TestHTTPSCaptureVerifiesTargetCertificateAfterRestart(t *testing.T) {
	var received atomic.Int32
	origin := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		received.Add(1)
		_, _ = io.WriteString(w, "captured over HTTPS")
	}))
	defer origin.Close()
	endpoint := strings.Replace(origin.URL, "127.0.0.1", "localhost", 1)

	srv, port, client := startTestProxyServer(t, nil)
	if !srv.mitmProxy.Opts.SslInsecure {
		t.Fatal("certificate verification should default to off")
	}
	if _, err := srv.SetVerifyTargetCertificate(true); err != ErrTargetVerificationProxyRunning {
		t.Fatalf("expected a running proxy to reject setting changes, got %v", err)
	}

	resp, err := client.Get(endpoint)
	if err != nil {
		t.Fatalf("compatibility mode could not capture HTTPS: %v", err)
	}
	body, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil || resp.StatusCode != http.StatusOK || string(body) != "captured over HTTPS" || received.Load() != 1 {
		t.Fatalf("unexpected compatibility response: status=%d body=%q received=%d err=%v", resp.StatusCode, body, received.Load(), err)
	}

	client.CloseIdleConnections()
	if err := srv.Stop(); err != nil {
		t.Fatal(err)
	}
	if _, err := srv.SetVerifyTargetCertificate(true); err != nil {
		t.Fatal(err)
	}
	if err := srv.Start(port); err != nil {
		t.Fatal(err)
	}
	if srv.mitmProxy.Opts.SslInsecure {
		t.Fatal("the restarted proxy must verify target certificates")
	}
	if _, err := srv.SetVerifyTargetCertificate(false); err != ErrTargetVerificationProxyRunning {
		t.Fatalf("expected a running proxy to reject disabling verification, got %v", err)
	}

	if resp, err = client.Get(endpoint); err == nil {
		resp.Body.Close()
		t.Fatal("expected the restarted proxy to reject the untrusted target certificate")
	}
	if received.Load() != 1 {
		t.Fatal("an HTTP request reached the target with an invalid certificate in verification mode")
	}
}

func TestHTTPSUpstreamVerifiesCertificateAndHostnameIndependentlyOfTargetMITM(t *testing.T) {
	for _, k := range []string{"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(k, "")
	}

	tlsOrigin := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("secret-target-ok"))
	}))
	defer tlsOrigin.Close()

	// HTTPS upstream proxy using httptest's self-signed cert (valid for 127.0.0.1, NOT for localhost).
	var httpHits, connectHits atomic.Int32
	expectedAuth := "Basic " + base64.StdEncoding.EncodeToString([]byte("u1:p@ss"))
	httpsUpstream := httptest.NewTLSServer(newMockForwardProxyHandler(
		expectedAuth, "https-up", &httpHits, &connectHits, nil, nil,
	))
	defer httpsUpstream.Close()

	upURL, _ := url.Parse(httpsUpstream.URL)
	upPort, _ := strconv.Atoi(upURL.Port())

	// 1. Without trusting the HTTPS upstream's CA, requests MUST fail TLS verification
	//    and NEVER send credentials to the untrusted HTTPS upstream.
	untrustedRoots := x509.NewCertPool()
	srvUntrusted, _, clientUntrusted := startTestProxyServer(t, untrustedRoots)
	if _, err := srvUntrusted.SetUpstream(UpstreamConfig{
		Enabled:     true,
		Scheme:      "https",
		Host:        "127.0.0.1",
		Port:        upPort,
		Username:    "u1",
		Password:    "p@ss",
		BypassLocal: false,
	}); err != nil {
		t.Fatalf("SetUpstream failed: %v", err)
	}

	if res := srvUntrusted.TestUpstream(context.Background(), UpstreamConfig{
		Enabled: true, Scheme: "https", Host: "127.0.0.1", Port: upPort,
	}); res.Reachable {
		t.Fatalf("expected TestUpstream to reject untrusted HTTPS upstream cert, got %+v", res)
	}

	resp, err := clientUntrusted.Get(tlsOrigin.URL + "/check")
	if err == nil {
		defer resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			t.Fatalf("expected untrusted HTTPS upstream to fail, but got 200 OK")
		}
	}
	if connectHits.Load() != 0 || httpHits.Load() != 0 {
		t.Fatalf("untrusted HTTPS upstream must never receive CONNECT/HTTP requests or credentials, got connect=%d http=%d", connectHits.Load(), httpHits.Load())
	}

	// 2. Trusting the HTTPS upstream's CA, hostname mismatch ("localhost" vs cert SAN 127.0.0.1) MUST still fail.
	trustedRoots := x509.NewCertPool()
	trustedRoots.AddCert(httpsUpstream.Certificate())
	srvTrusted, _, clientTrusted := startTestProxyServer(t, trustedRoots)

	if _, err := srvTrusted.SetUpstream(UpstreamConfig{
		Enabled:     true,
		Scheme:      "https",
		Host:        "localhost",
		Port:        upPort,
		Username:    "u1",
		Password:    "p@ss",
		BypassLocal: false,
	}); err != nil {
		t.Fatalf("SetUpstream localhost failed: %v", err)
	}
	if resp, err := clientTrusted.Get(tlsOrigin.URL + "/mismatch"); err == nil {
		_ = resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			t.Fatalf("expected hostname-mismatched HTTPS upstream to fail, got 200 OK")
		}
	}
	if connectHits.Load() != 0 {
		t.Fatalf("hostname-mismatched HTTPS upstream must not receive requests, got %d", connectHits.Load())
	}

	// 3. A trusted upstream works with a self-signed target in compatibility mode.
	if _, err := srvTrusted.SetUpstream(UpstreamConfig{
		Enabled:     true,
		Scheme:      "https",
		Host:        "127.0.0.1",
		Port:        upPort,
		Username:    "u1",
		Password:    "p@ss",
		BypassLocal: false,
	}); err != nil {
		t.Fatalf("SetUpstream 127.0.0.1 failed: %v", err)
	}
	if res := srvTrusted.TestUpstream(context.Background(), UpstreamConfig{
		Enabled: true, Scheme: "https", Host: "127.0.0.1", Port: upPort,
	}); !res.Reachable {
		t.Fatalf("expected TestUpstream to succeed with trusted HTTPS upstream CA, got %+v", res)
	}

	resp, err = clientTrusted.Get(tlsOrigin.URL + "/ok")
	if err != nil {
		t.Fatalf("request through trusted HTTPS upstream failed: %v", err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK || string(body) != "secret-target-ok" {
		t.Fatalf("unexpected response via trusted HTTPS upstream: status=%d body=%q", resp.StatusCode, string(body))
	}
	if connectHits.Load() < 1 {
		t.Fatalf("expected trusted HTTPS upstream to handle CONNECT tunnel, got %d", connectHits.Load())
	}
}

func TestUpstreamConnectAuthPreservesSpecialCharactersInPassword(t *testing.T) {
	for _, k := range []string{"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(k, "")
	}

	rawUser := "alice@corp.local"
	rawPass := "p@ss:w/rd%20+!#?"
	expectedAuth := "Basic " + base64.StdEncoding.EncodeToString([]byte(rawUser+":"+rawPass))

	tlsOrigin := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("https-ok"))
	}))
	defer tlsOrigin.Close()
	targetRoots := x509.NewCertPool()
	targetRoots.AddCert(tlsOrigin.Certificate())

	httpOrigin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("http-ok"))
	}))
	defer httpOrigin.Close()

	var httpHits, connectHits atomic.Int32
	var authMu sync.Mutex
	var captured []string
	mockUpstream := httptest.NewServer(newMockForwardProxyHandler(
		expectedAuth, "auth-up", &httpHits, &connectHits, &authMu, &captured,
	))
	defer mockUpstream.Close()

	upURL, _ := url.Parse(mockUpstream.URL)
	upPort, _ := strconv.Atoi(upURL.Port())

	srv, _, client := startTestProxyServer(t, nil)
	if _, err := srv.SetUpstream(UpstreamConfig{
		Enabled:     true,
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        upPort,
		Username:    rawUser,
		Password:    rawPass,
		BypassLocal: false,
	}); err != nil {
		t.Fatalf("SetUpstream failed: %v", err)
	}

	// 1. HTTPS CONNECT through MITM path
	resp, err := client.Get(tlsOrigin.URL + "/mitm")
	if err != nil {
		t.Fatalf("HTTPS request failed: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusOK || string(body) != "https-ok" {
		t.Fatalf("expected 200 https-ok, got %d %q (captured=%v)", resp.StatusCode, string(body), captured)
	}

	// 2. Plain HTTP forward path
	resp2, err := client.Get(httpOrigin.URL + "/plain")
	if err != nil {
		t.Fatalf("HTTP request failed: %v", err)
	}
	body2, _ := io.ReadAll(resp2.Body)
	_ = resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK || string(body2) != "http-ok" {
		t.Fatalf("expected 200 http-ok, got %d %q (captured=%v)", resp2.StatusCode, string(body2), captured)
	}

	// 3. HTTPS Passthrough (directTransfer -> go-mitmproxy GetProxyConn -> UpstreamBridge)
	originURL, _ := url.Parse(tlsOrigin.URL)
	if _, err := srv.Passthrough().Add(originURL.Hostname()); err != nil {
		t.Fatal(err)
	}
	passClient := &http.Client{
		Transport: &http.Transport{
			Proxy:           http.ProxyURL(&url.URL{Scheme: "http", Host: "127.0.0.1:" + strconv.Itoa(srv.Port())}),
			TLSClientConfig: &tls.Config{RootCAs: targetRoots},
		},
		Timeout: 5 * time.Second,
	}
	resp3, err := passClient.Get(tlsOrigin.URL + "/passthrough")
	if err != nil {
		t.Fatalf("HTTPS passthrough request failed: %v", err)
	}
	body3, _ := io.ReadAll(resp3.Body)
	_ = resp3.Body.Close()
	if resp3.StatusCode != http.StatusOK || string(body3) != "https-ok" {
		t.Fatalf("expected 200 https-ok on passthrough, got %d %q", resp3.StatusCode, string(body3))
	}

	// In selective mode the empty list must also pass the origin certificate
	// through the configured upstream for a fresh connection.
	if _, err := srv.Passthrough().SetDecryptSelected(true); err != nil {
		t.Fatal(err)
	}
	passClient.CloseIdleConnections()
	resp4, err := passClient.Get(tlsOrigin.URL + "/selective")
	if err != nil {
		t.Fatalf("HTTPS selective passthrough request failed: %v", err)
	}
	body4, _ := io.ReadAll(resp4.Body)
	_ = resp4.Body.Close()
	if resp4.StatusCode != http.StatusOK || string(body4) != "https-ok" {
		t.Fatalf("expected 200 https-ok in selective mode, got %d %q", resp4.StatusCode, body4)
	}

	if connectHits.Load() < 3 || httpHits.Load() < 1 {
		t.Fatalf("expected >=3 CONNECT hits and >=1 HTTP hit, got connect=%d http=%d", connectHits.Load(), httpHits.Load())
	}
}

func TestSplitProtocolAutoChainRoutesHTTPAndHTTPSIndependently(t *testing.T) {
	for _, k := range []string{"HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy", "NO_PROXY", "no_proxy"} {
		t.Setenv(k, "")
	}

	httpOrigin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("plain-http"))
	}))
	defer httpOrigin.Close()

	httpsOrigin := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte("secure-https"))
	}))
	defer httpsOrigin.Close()

	var httpProxyHTTP, httpProxyConnect atomic.Int32
	httpOnlyUpstream := httptest.NewServer(newMockForwardProxyHandler("", "http-only-up", &httpProxyHTTP, &httpProxyConnect, nil, nil))
	defer httpOnlyUpstream.Close()
	httpUpURL, _ := url.Parse(httpOnlyUpstream.URL)
	httpUpPort, _ := strconv.Atoi(httpUpURL.Port())

	var httpsProxyHTTP, httpsProxyConnect atomic.Int32
	httpsOnlyUpstream := httptest.NewServer(newMockForwardProxyHandler("", "https-only-up", &httpsProxyHTTP, &httpsProxyConnect, nil, nil))
	defer httpsOnlyUpstream.Close()
	httpsUpURL, _ := url.Parse(httpsOnlyUpstream.URL)
	httpsUpPort, _ := strconv.Atoi(httpsUpURL.Port())

	srv, _, client := startTestProxyServer(t, nil)
	if _, err := srv.Upstream().ActivateAutoChain(UpstreamConfig{
		Enabled: true,
		Scheme:  "http",
		Host:    "127.0.0.1",
		Port:    httpsUpPort,
		HTTPEndpoint: &UpstreamEndpoint{
			Scheme: "http",
			Host:   "127.0.0.1",
			Port:   httpUpPort,
		},
		HTTPSEndpoint: &UpstreamEndpoint{
			Scheme: "http",
			Host:   "127.0.0.1",
			Port:   httpsUpPort,
		},
		BypassLocal: false,
	}, srv.Port(), nil); err != nil {
		t.Fatalf("ActivateAutoChain split failed: %v", err)
	}

	// Plain HTTP must route to httpOnlyUpstream
	r1, err := client.Get(httpOrigin.URL + "/a")
	if err != nil {
		t.Fatalf("HTTP request failed: %v", err)
	}
	_ = r1.Body.Close()
	if got := r1.Header.Get("X-Via-Upstream"); got != "http-only-up" {
		t.Fatalf("expected HTTP traffic to go through http-only-up, got %q", got)
	}
	if httpProxyHTTP.Load() != 1 || httpsProxyHTTP.Load() != 0 {
		t.Fatalf("expected HTTP proxy hits=1, HTTPS proxy HTTP hits=0; got %d / %d", httpProxyHTTP.Load(), httpsProxyHTTP.Load())
	}

	// HTTPS must route to httpsOnlyUpstream
	r2, err := client.Get(httpsOrigin.URL + "/b")
	if err != nil {
		t.Fatalf("HTTPS request failed: %v", err)
	}
	body2, _ := io.ReadAll(r2.Body)
	_ = r2.Body.Close()
	if r2.StatusCode != http.StatusOK || string(body2) != "secure-https" {
		t.Fatalf("expected 200 secure-https, got %d %q", r2.StatusCode, string(body2))
	}
	if httpsProxyConnect.Load() < 1 || httpProxyConnect.Load() != 0 {
		t.Fatalf("expected HTTPS proxy CONNECT>=1, HTTP proxy CONNECT=0; got https=%d http=%d", httpsProxyConnect.Load(), httpProxyConnect.Load())
	}
}

func TestUnconfiguredUpstreamPreservesEnvProxyWhileExplicitDisableForcesDirect(t *testing.T) {
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:7890")
	t.Setenv("HTTP_PROXY", "http://127.0.0.1:7891")
	t.Setenv("NO_PROXY", "bypass.example.com")

	store := NewUpstreamStore(t.TempDir())
	if store.IsExplicitlyConfigured() {
		t.Fatalf("fresh store without upstream.json must not be marked explicitly configured")
	}
	proxyFn := store.ProxyFunc(func() int { return 8899 }, nil)

	// 1. Unconfigured -> preserves HTTPS_PROXY, HTTP_PROXY, and NO_PROXY
	httpsReq, _ := http.NewRequest(http.MethodConnect, "https://api.github.com:443", nil)
	httpsReq.Host = "api.github.com:443"
	u, err := proxyFn(httpsReq)
	if err != nil || u == nil || u.String() != "http://127.0.0.1:7890" {
		t.Fatalf("expected unconfigured store to honor HTTPS_PROXY, got url=%v err=%v", u, err)
	}

	httpReq, _ := http.NewRequest(http.MethodGet, "http://example.org/test", nil)
	uHTTP, err := proxyFn(httpReq)
	if err != nil || uHTTP == nil || uHTTP.String() != "http://127.0.0.1:7891" {
		t.Fatalf("expected unconfigured store to honor HTTP_PROXY, got url=%v err=%v", uHTTP, err)
	}

	noProxyReq, _ := http.NewRequest(http.MethodConnect, "https://bypass.example.com:443", nil)
	noProxyReq.Host = "bypass.example.com:443"
	if uSkip, err := proxyFn(noProxyReq); err != nil || uSkip != nil {
		t.Fatalf("expected NO_PROXY host to bypass env proxy, got url=%v err=%v", uSkip, err)
	}

	// 2. Auto-chain then revert restores unconfigured state (env proxy still works)
	if _, err := store.ActivateAutoChain(UpstreamConfig{Scheme: "http", Host: "127.0.0.1", Port: 9000}, 8899, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := store.RevertAutoChain(); err != nil {
		t.Fatal(err)
	}
	if store.IsExplicitlyConfigured() {
		t.Fatalf("expected RevertAutoChain to restore unconfigured state")
	}
	if uAfterRevert, err := proxyFn(httpsReq); err != nil || uAfterRevert == nil || uAfterRevert.String() != "http://127.0.0.1:7890" {
		t.Fatalf("expected env proxy to resume after reverting auto-chain, got url=%v err=%v", uAfterRevert, err)
	}

	// 3. Explicit disable -> forces direct (does NOT fall back to HTTPS_PROXY)
	if _, err := store.Set(UpstreamConfig{Enabled: false, BypassLocal: true}, 8899, nil); err != nil {
		t.Fatal(err)
	}
	if !store.IsExplicitlyConfigured() {
		t.Fatalf("expected explicit Set(Enabled:false) to mark store configured")
	}
	if uDirect, err := proxyFn(httpsReq); err != nil || uDirect != nil {
		t.Fatalf("expected explicitly disabled store to connect direct, got url=%v err=%v", uDirect, err)
	}
}

func TestUpstreamStoreSaveFailureReturnsErrorAndProtectsExistingFile(t *testing.T) {
	dir := t.TempDir()
	store := NewUpstreamStore(dir)

	initial := UpstreamConfig{
		Enabled:     true,
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        7890,
		BypassLocal: true,
	}
	if _, err := store.Set(initial, 8899, nil); err != nil {
		t.Fatalf("initial Set failed: %v", err)
	}

	cfgPath := filepath.Join(dir, "upstream.json")
	beforeBytes, err := os.ReadFile(cfgPath)
	if err != nil {
		t.Fatalf("read initial upstream.json: %v", err)
	}

	// Make storage dir read-only so creating temp file / replacing upstream.json fails.
	if err := os.Chmod(dir, 0500); err != nil {
		t.Skipf("cannot chmod dir read-only: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0700) })

	if _, err := store.Set(UpstreamConfig{
		Enabled:     true,
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        9999,
		BypassLocal: true,
	}, 8899, nil); err == nil {
		t.Fatalf("expected Set to return persistence error on read-only directory")
	}

	// In-memory state must roll back to the previous persisted config.
	if got := store.Get(); got.Port != 7890 {
		t.Fatalf("expected in-memory state rolled back to port 7890, got %+v", got)
	}

	// Existing on-disk file must remain completely intact.
	afterBytes, err := os.ReadFile(cfgPath)
	if err != nil {
		t.Fatalf("read upstream.json after failed save: %v", err)
	}
	if string(afterBytes) != string(beforeBytes) {
		t.Fatalf("existing upstream.json was modified on failed save")
	}
}

func TestUnconfiguredUpstreamWithOnlyHTTPSProxyAlsoRoutesPlainHTTP(t *testing.T) {
	t.Setenv("HTTP_PROXY", "")
	t.Setenv("http_proxy", "")
	t.Setenv("ALL_PROXY", "")
	t.Setenv("all_proxy", "")
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:7890")
	t.Setenv("NO_PROXY", "direct.example.com")

	store := NewUpstreamStore(t.TempDir())
	proxyFn := store.ProxyFunc(func() int { return 8899 }, nil)

	httpReq, _ := http.NewRequest(http.MethodGet, "http://example.org/hello", nil)
	if u, err := proxyFn(httpReq); err != nil || u == nil || u.String() != "http://127.0.0.1:7890" {
		t.Fatalf("expected plain HTTP to fall back to HTTPS_PROXY when HTTP_PROXY is unset, got url=%v err=%v", u, err)
	}

	httpsReq, _ := http.NewRequest(http.MethodConnect, "https://example.org:443", nil)
	httpsReq.Host = "example.org:443"
	if u, err := proxyFn(httpsReq); err != nil || u == nil || u.String() != "http://127.0.0.1:7890" {
		t.Fatalf("expected HTTPS to use HTTPS_PROXY, got url=%v err=%v", u, err)
	}

	bypassHTTPReq, _ := http.NewRequest(http.MethodGet, "http://direct.example.com/hello", nil)
	if u, err := proxyFn(bypassHTTPReq); err != nil || u != nil {
		t.Fatalf("expected NO_PROXY host to stay direct on plain HTTP, got url=%v err=%v", u, err)
	}
}

func TestAutoChainBypassEditPreservesSplitRoutesAndRevertSnapshot(t *testing.T) {
	dir := t.TempDir()
	store := NewUpstreamStore(dir)

	// 1. Start with a prior manual config
	if _, err := store.Set(UpstreamConfig{
		Enabled:     false,
		Scheme:      "http",
		Host:        "10.1.1.2",
		Port:        3128,
		BypassLocal: true,
	}, 8899, nil); err != nil {
		t.Fatal(err)
	}

	// 2. Auto-chain with split HTTP/HTTPS routes
	split := UpstreamConfig{
		Enabled: true,
		Scheme:  "http",
		Host:    "127.0.0.1",
		Port:    8443,
		HTTPEndpoint: &UpstreamEndpoint{
			Scheme: "http",
			Host:   "127.0.0.1",
			Port:   8080,
		},
		HTTPSEndpoint: &UpstreamEndpoint{
			Scheme: "http",
			Host:   "127.0.0.1",
			Port:   8443,
		},
		BypassLocal: true,
		AutoChained: true,
	}
	if _, err := store.ActivateAutoChain(split, 8899, nil); err != nil {
		t.Fatal(err)
	}

	// 3. Edit only bypassHosts while keeping autoChained + split endpoints intact
	edited := split
	edited.BypassHosts = "*.corp.internal"
	saved, err := store.Set(edited, 8899, nil)
	if err != nil {
		t.Fatalf("Set bypass edit failed: %v", err)
	}
	if !saved.AutoChained || saved.HTTPEndpoint == nil || saved.HTTPEndpoint.Port != 8080 || saved.HTTPSEndpoint == nil || saved.HTTPSEndpoint.Port != 8443 || saved.BypassHosts != "*.corp.internal" {
		t.Fatalf("expected auto-chain split routes preserved on bypass edit, got %+v", saved)
	}

	// 4. RevertAutoChain still restores prior manual config 10.1.1.2:3128
	reverted, err := store.RevertAutoChain()
	if err != nil {
		t.Fatalf("RevertAutoChain failed: %v", err)
	}
	if reverted.AutoChained || reverted.Enabled || reverted.Host != "10.1.1.2" || reverted.Port != 3128 {
		t.Fatalf("expected prior manual config restored after RevertAutoChain, got %+v", reverted)
	}
}

func TestRevertAutoChainPersistFailureRollsBackAndAllowsRetry(t *testing.T) {
	dir := t.TempDir()
	store := NewUpstreamStore(dir)

	if _, err := store.Set(UpstreamConfig{
		Enabled:     false,
		Scheme:      "http",
		Host:        "10.1.1.2",
		Port:        3128,
		BypassLocal: true,
	}, 8899, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := store.ActivateAutoChain(UpstreamConfig{
		Scheme:      "http",
		Host:        "127.0.0.1",
		Port:        7890,
		BypassLocal: true,
	}, 8899, nil); err != nil {
		t.Fatal(err)
	}

	// Make dir read-only so RevertAutoChain cannot persist to disk
	if err := os.Chmod(dir, 0500); err != nil {
		t.Skipf("cannot chmod dir read-only: %v", err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0700) })

	if _, err := store.RevertAutoChain(); err == nil {
		t.Fatalf("expected RevertAutoChain to return error when persistence fails")
	}
	// In-memory state must remain auto-chained so retry works once writable
	if got := store.Get(); !got.AutoChained || !got.Enabled || got.Port != 7890 {
		t.Fatalf("expected in-memory auto-chain preserved for retry, got %+v", got)
	}

	// Restore permissions and retry -> succeeds and restores prior manual config
	if err := os.Chmod(dir, 0700); err != nil {
		t.Fatal(err)
	}
	reverted, err := store.RevertAutoChain()
	if err != nil {
		t.Fatalf("expected retry RevertAutoChain to succeed, got: %v", err)
	}
	if reverted.AutoChained || reverted.Enabled || reverted.Host != "10.1.1.2" || reverted.Port != 3128 {
		t.Fatalf("expected prior manual config restored on retry, got %+v", reverted)
	}
}

func TestSplitProtocolCredentialsAreEndpointScopedAndRejectSharedAuth(t *testing.T) {
	// 1. Shared top-level credentials with split routes must be rejected by Validate.
	bad := UpstreamConfig{
		Enabled:  true,
		Scheme:   "http",
		Host:     "127.0.0.1",
		Port:     8443,
		Username: "shared-user",
		Password: "shared-password",
		HTTPEndpoint: &UpstreamEndpoint{
			Scheme: "http",
			Host:   "127.0.0.1",
			Port:   8080,
		},
		HTTPSEndpoint: &UpstreamEndpoint{
			Scheme: "http",
			Host:   "127.0.0.1",
			Port:   8443,
		},
	}
	if err := bad.Validate(8899, nil); err == nil {
		t.Fatalf("expected Validate to reject shared credentials on split HTTP/HTTPS routes")
	}

	// 2. Per-endpoint credentials only apply to their own route and never cross over.
	store := NewUpstreamStore(t.TempDir())
	split := UpstreamConfig{
		Enabled: true,
		Scheme:  "http",
		Host:    "127.0.0.1",
		Port:    8443,
		HTTPEndpoint: &UpstreamEndpoint{
			Scheme:   "http",
			Host:     "127.0.0.1",
			Port:     8080,
			Username: "http-only-user",
			Password: "http-only-pass",
		},
		HTTPSEndpoint: &UpstreamEndpoint{
			Scheme: "http",
			Host:   "127.0.0.1",
			Port:   8443,
			// Intentionally no credentials on HTTPS proxy
		},
		BypassLocal: false,
	}
	if _, err := store.Set(split, 8899, nil); err != nil {
		t.Fatalf("Set per-endpoint split config failed: %v", err)
	}
	proxyFn := store.ProxyFunc(func() int { return 8899 }, nil)

	httpReq, _ := http.NewRequest(http.MethodGet, "http://example.org/a", nil)
	httpURL, err := proxyFn(httpReq)
	if err != nil || httpURL == nil {
		t.Fatalf("expected HTTP route, got url=%v err=%v", httpURL, err)
	}
	if httpURL.User == nil || httpURL.User.Username() != "http-only-user" {
		t.Fatalf("expected HTTP route to carry http-only-user, got %v", httpURL)
	}
	if pass, _ := httpURL.User.Password(); pass != "http-only-pass" {
		t.Fatalf("expected HTTP route to carry http-only-pass, got %q", pass)
	}

	httpsReq, _ := http.NewRequest(http.MethodConnect, "https://example.org:443", nil)
	httpsReq.Host = "example.org:443"
	httpsURL, err := proxyFn(httpsReq)
	if err != nil || httpsURL == nil {
		t.Fatalf("expected HTTPS route, got url=%v err=%v", httpsURL, err)
	}
	if httpsURL.User != nil {
		t.Fatalf("HTTPS proxy must NOT receive HTTP proxy credentials, got %v", httpsURL.User)
	}
}

func TestEnvProxyRespectsPortScopedNoProxyWithoutFalseHTTPSFallback(t *testing.T) {
	// Case A: Both HTTP_PROXY and HTTPS_PROXY set + port-scoped NO_PROXY=intranet.example:80
	t.Setenv("HTTP_PROXY", "http://127.0.0.1:7891")
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:7890")
	t.Setenv("NO_PROXY", "intranet.example:80")

	store := NewUpstreamStore(t.TempDir())
	proxyFn := store.ProxyFunc(func() int { return 8899 }, nil)

	httpIntra, _ := http.NewRequest(http.MethodGet, "http://intranet.example/internal", nil)
	if u, err := proxyFn(httpIntra); err != nil || u != nil {
		t.Fatalf("NO_PROXY=intranet.example:80 must bypass plain HTTP even when HTTPS_PROXY is set, got url=%v err=%v", u, err)
	}

	// Case B: ONLY HTTPS_PROXY set (HTTP_PROXY empty) + port-scoped NO_PROXY=intranet.example:80
	t.Setenv("HTTP_PROXY", "")
	t.Setenv("http_proxy", "")
	if u, err := proxyFn(httpIntra); err != nil || u != nil {
		t.Fatalf("NO_PROXY=intranet.example:80 must still bypass plain HTTP when falling back to HTTPS_PROXY, got url=%v err=%v", u, err)
	}

	httpPublic, _ := http.NewRequest(http.MethodGet, "http://public.example/ok", nil)
	if u, err := proxyFn(httpPublic); err != nil || u == nil || u.String() != "http://127.0.0.1:7890" {
		t.Fatalf("plain HTTP to non-bypassed host should fall back to HTTPS_PROXY when HTTP_PROXY is unset, got url=%v err=%v", u, err)
	}

	httpsIntra, _ := http.NewRequest(http.MethodConnect, "https://intranet.example:443", nil)
	httpsIntra.Host = "intranet.example:443"
	if u, err := proxyFn(httpsIntra); err != nil || u == nil || u.String() != "http://127.0.0.1:7890" {
		t.Fatalf("HTTPS to port 443 should still use HTTPS_PROXY when only port 80 is in NO_PROXY, got url=%v err=%v", u, err)
	}
}
