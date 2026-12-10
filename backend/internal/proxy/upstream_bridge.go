package proxy

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

type upstreamBridgeRoute struct {
	id            string
	target        *url.URL
	httpTransport *http.Transport
}

// UpstreamBridge is a loopback-only HTTP proxy shim between go-mitmproxy and
// external HTTP/HTTPS upstream proxies. It serves two critical security and
// correctness purposes that go-mitmproxy v1.9.5 cannot handle on its own:
//
//  1. Decouples HTTPS upstream proxy TLS verification (strict certificate and
//     hostname verification via InsecureSkipVerify=false) from go-mitmproxy's
//     target-site SslInsecure=true MITM setting.
//  2. Encodes Proxy-Authorization for CONNECT tunnels from raw username and
//     password instead of url.Userinfo.String(), avoiding URL-encoding
//     corruption of special characters such as '@', ':', '/', or '%'.
type UpstreamBridge struct {
	mu      sync.Mutex
	rootCAs *x509.CertPool // nil uses system roots; overridden in unit tests

	secret   string
	addr     string
	listener net.Listener
	server   *http.Server
	closed   bool

	nextID     int
	routesByID map[string]*upstreamBridgeRoute
	idByKey    map[string]string
}

func newUpstreamBridge(rootCAs *x509.CertPool) *UpstreamBridge {
	var raw [16]byte
	if _, err := rand.Read(raw[:]); err != nil {
		// Fallback to timestamp entropy only if crypto/rand ever fails.
		copy(raw[:], []byte(strconv.FormatInt(time.Now().UnixNano(), 16)))
	}
	return &UpstreamBridge{
		rootCAs:    rootCAs,
		secret:     hex.EncodeToString(raw[:]),
		routesByID: make(map[string]*upstreamBridgeRoute),
		idByKey:    make(map[string]string),
	}
}

func needsUpstreamBridge(u *url.URL) bool {
	if u == nil {
		return false
	}
	scheme := strings.ToLower(strings.TrimSpace(u.Scheme))
	if scheme == "https" {
		return true
	}
	if scheme == "http" && u.User != nil {
		return true
	}
	return false
}

func cloneURL(u *url.URL) *url.URL {
	if u == nil {
		return nil
	}
	cp := *u
	if u.User != nil {
		user := u.User.Username()
		if pass, ok := u.User.Password(); ok {
			cp.User = url.UserPassword(user, pass)
		} else {
			cp.User = url.User(user)
		}
	}
	return &cp
}

func canonicalRouteKey(u *url.URL) string {
	var user, pass string
	var hasPass bool
	if u.User != nil {
		user = u.User.Username()
		pass, hasPass = u.User.Password()
	}
	return strings.ToLower(u.Scheme) + "|" + strings.ToLower(u.Host) + "|" + user + "|" + strconv.FormatBool(hasPass) + "|" + pass
}

func rawBasicAuthHeader(user *url.Userinfo) string {
	if user == nil {
		return ""
	}
	username := user.Username()
	password, _ := user.Password()
	raw := username + ":" + password
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(raw))
}

// RouteURL returns a loopback bridge URL for targets requiring strict HTTPS
// proxy verification or raw CONNECT auth encoding, or returns target unchanged
// when no bridge is needed (e.g. SOCKS5 or unauthenticated HTTP proxies).
func (b *UpstreamBridge) RouteURL(target *url.URL) (*url.URL, error) {
	if target == nil || !needsUpstreamBridge(target) {
		return target, nil
	}

	b.mu.Lock()
	defer b.mu.Unlock()

	if b.closed {
		return nil, errors.New("upstream proxy bridge is closed")
	}
	if b.listener == nil {
		ln, err := net.Listen("tcp", "127.0.0.1:0")
		if err != nil {
			return nil, fmt.Errorf("listen upstream bridge: %w", err)
		}
		srv := &http.Server{
			Handler:           b,
			ReadHeaderTimeout: 30 * time.Second,
		}
		b.listener = ln
		b.addr = ln.Addr().String()
		b.server = srv
		go func() {
			_ = srv.Serve(ln)
		}()
	}

	key := canonicalRouteKey(target)
	routeID, ok := b.idByKey[key]
	if !ok {
		b.nextID++
		routeID = fmt.Sprintf("r%d", b.nextID)
		cloned := cloneURL(target)
		tr := &http.Transport{
			Proxy: func(*http.Request) (*url.URL, error) {
				return cloneURL(cloned), nil
			},
			DialContext: (&net.Dialer{
				Timeout:   30 * time.Second,
				KeepAlive: 30 * time.Second,
			}).DialContext,
			TLSClientConfig: &tls.Config{
				RootCAs:            b.rootCAs,
				InsecureSkipVerify: false,
			},
			DisableCompression:    true,
			IdleConnTimeout:       60 * time.Second,
			TLSHandshakeTimeout:   15 * time.Second,
			ExpectContinueTimeout: 1 * time.Second,
		}
		b.routesByID[routeID] = &upstreamBridgeRoute{
			id:            routeID,
			target:        cloned,
			httpTransport: tr,
		}
		b.idByKey[key] = routeID
	}

	return &url.URL{
		Scheme: "http",
		Host:   b.addr,
		User:   url.UserPassword(routeID, b.secret),
	}, nil
}

// Close shuts down the loopback listener and closes idle upstream connections.
func (b *UpstreamBridge) Close() error {
	if b == nil {
		return nil
	}
	b.mu.Lock()
	b.closed = true
	srv := b.server
	ln := b.listener
	b.server = nil
	b.listener = nil
	routes := make([]*upstreamBridgeRoute, 0, len(b.routesByID))
	for _, r := range b.routesByID {
		routes = append(routes, r)
	}
	b.routesByID = make(map[string]*upstreamBridgeRoute)
	b.idByKey = make(map[string]string)
	b.mu.Unlock()

	for _, r := range routes {
		if r.httpTransport != nil {
			r.httpTransport.CloseIdleConnections()
		}
	}
	if srv != nil {
		return srv.Close()
	}
	if ln != nil {
		return ln.Close()
	}
	return nil
}

func (b *UpstreamBridge) authenticate(r *http.Request) (*upstreamBridgeRoute, bool) {
	auth := strings.TrimSpace(r.Header.Get("Proxy-Authorization"))
	if !strings.HasPrefix(auth, "Basic ") {
		return nil, false
	}
	decoded, err := base64.StdEncoding.DecodeString(strings.TrimSpace(auth[len("Basic "):]))
	if err != nil {
		return nil, false
	}
	routeID, secret, ok := strings.Cut(string(decoded), ":")
	if !ok || subtle.ConstantTimeCompare([]byte(secret), []byte(b.secret)) != 1 {
		return nil, false
	}
	b.mu.Lock()
	route := b.routesByID[routeID]
	b.mu.Unlock()
	if route == nil {
		return nil, false
	}
	return route, true
}

func (b *UpstreamBridge) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	route, ok := b.authenticate(r)
	if !ok {
		w.Header().Set("Proxy-Authenticate", `Basic realm="adb-tool-upstream-bridge"`)
		http.Error(w, "Proxy Authentication Required", http.StatusProxyAuthRequired)
		return
	}
	if r.Method == http.MethodConnect {
		b.handleConnect(w, r, route)
		return
	}
	b.handleHTTP(w, r, route)
}

func (b *UpstreamBridge) handleConnect(w http.ResponseWriter, r *http.Request, route *upstreamBridgeRoute) {
	targetAddr := strings.TrimSpace(r.Host)
	if targetAddr == "" && r.URL != nil {
		targetAddr = strings.TrimSpace(r.URL.Host)
	}
	if targetAddr == "" {
		http.Error(w, "missing CONNECT target host", http.StatusBadRequest)
		return
	}

	ctx := r.Context()
	dialer := &net.Dialer{
		Timeout:   30 * time.Second,
		KeepAlive: 30 * time.Second,
	}
	upConn, err := dialer.DialContext(ctx, "tcp", route.target.Host)
	if err != nil {
		http.Error(w, fmt.Sprintf("dial upstream proxy: %v", err), http.StatusBadGateway)
		return
	}

	if strings.EqualFold(route.target.Scheme, "https") {
		tlsConn := tls.Client(upConn, &tls.Config{
			ServerName:         route.target.Hostname(),
			RootCAs:            b.rootCAs,
			InsecureSkipVerify: false,
		})
		if err := tlsConn.HandshakeContext(ctx); err != nil {
			_ = upConn.Close()
			http.Error(w, fmt.Sprintf("upstream proxy TLS verification failed: %v", err), http.StatusBadGateway)
			return
		}
		upConn = tlsConn
	}

	var reqBuf strings.Builder
	reqBuf.WriteString("CONNECT ")
	reqBuf.WriteString(targetAddr)
	reqBuf.WriteString(" HTTP/1.1\r\nHost: ")
	reqBuf.WriteString(targetAddr)
	reqBuf.WriteString("\r\n")
	if authHeader := rawBasicAuthHeader(route.target.User); authHeader != "" {
		reqBuf.WriteString("Proxy-Authorization: ")
		reqBuf.WriteString(authHeader)
		reqBuf.WriteString("\r\n")
	}
	reqBuf.WriteString("\r\n")

	connectCtx, cancel := context.WithTimeout(ctx, 1*time.Minute)
	defer cancel()

	// Ensure context cancellation interrupts blocked handshake/read.
	stopCancel := context.AfterFunc(connectCtx, func() {
		_ = upConn.SetDeadline(time.Now())
	})

	br := bufio.NewReader(upConn)
	var resp *http.Response
	if _, err = io.WriteString(upConn, reqBuf.String()); err == nil {
		resp, err = http.ReadResponse(br, &http.Request{Method: http.MethodConnect})
	}
	stopCancel()
	if err != nil {
		_ = upConn.Close()
		http.Error(w, fmt.Sprintf("upstream CONNECT failed: %v", err), http.StatusBadGateway)
		return
	}
	// Clear any deadline if AfterFunc raced right as ReadResponse returned.
	_ = upConn.SetDeadline(time.Time{})

	if resp.StatusCode != http.StatusOK {
		if resp.Body != nil {
			_ = resp.Body.Close()
		}
		_ = upConn.Close()
		if resp.StatusCode == http.StatusProxyAuthRequired {
			if pa := resp.Header.Get("Proxy-Authenticate"); pa != "" {
				w.Header().Set("Proxy-Authenticate", pa)
			}
			http.Error(w, "Proxy Authentication Required", http.StatusProxyAuthRequired)
			return
		}
		http.Error(w, fmt.Sprintf("upstream proxy CONNECT rejected: %s", resp.Status), http.StatusBadGateway)
		return
	}
	if resp.Body != nil {
		_ = resp.Body.Close()
	}

	hj, ok := w.(http.Hijacker)
	if !ok {
		_ = upConn.Close()
		http.Error(w, "hijacking not supported", http.StatusInternalServerError)
		return
	}
	clientConn, clientRW, err := hj.Hijack()
	if err != nil {
		_ = upConn.Close()
		return
	}
	if _, err := io.WriteString(clientConn, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
		_ = clientConn.Close()
		_ = upConn.Close()
		return
	}

	// Preserve any bytes already buffered by clientRW or upstream br.
	var clientReader io.Reader = clientConn
	if clientRW != nil && clientRW.Reader.Buffered() > 0 {
		clientReader = clientRW.Reader
	}

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_, _ = io.Copy(upConn, clientReader)
		closeWriteOrConn(upConn)
	}()
	go func() {
		defer wg.Done()
		_, _ = io.Copy(clientConn, br)
		closeWriteOrConn(clientConn)
	}()
	wg.Wait()
	_ = clientConn.Close()
	_ = upConn.Close()
}

func closeWriteOrConn(c net.Conn) {
	if cw, ok := c.(interface{ CloseWrite() error }); ok {
		_ = cw.CloseWrite()
		return
	}
	_ = c.Close()
}

func (b *UpstreamBridge) handleHTTP(w http.ResponseWriter, r *http.Request, route *upstreamBridgeRoute) {
	outReq := r.Clone(r.Context())
	outReq.RequestURI = ""
	outReq.Header.Del("Proxy-Authorization")
	outReq.Header.Del("Proxy-Connection")

	resp, err := route.httpTransport.RoundTrip(outReq)
	if err != nil {
		http.Error(w, fmt.Sprintf("upstream HTTP request failed: %v", err), http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	for k, vals := range resp.Header {
		for _, v := range vals {
			w.Header().Add(k, v)
		}
	}
	w.WriteHeader(resp.StatusCode)

	flusher, canFlush := w.(http.Flusher)
	buf := make([]byte, 32*1024)
	for {
		n, readErr := resp.Body.Read(buf)
		if n > 0 {
			if _, writeErr := w.Write(buf[:n]); writeErr != nil {
				return
			}
			if canFlush {
				flusher.Flush()
			}
		}
		if readErr != nil {
			return
		}
	}
}
