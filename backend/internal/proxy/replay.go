package proxy

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/google/uuid"
)

const (
	maxReplayRespReadBytes = 2 * 1024 * 1024 // 2 MB cap when reading replayed response
	maxSessionBodyBytes    = 256 * 1024      // 256 KB cap stored in ProxySession
	defaultReplayTimeoutMs = 30000
	maxReplayTimeoutMs     = 120000
)

// ReplayRequest describes an HTTP request to be sent (or edited & replayed) by the proxy backend.
type ReplayRequest struct {
	Method          string            `json:"method"`
	URL             string            `json:"url"`
	Headers         map[string]string `json:"headers"`
	Body            string            `json:"body"`
	TimeoutMs       int               `json:"timeoutMs,omitempty"`
	FollowRedirects bool              `json:"followRedirects,omitempty"`
}

// Replay executes the specified HTTP/HTTPS request, records the resulting
// ProxySession into the session store (which also broadcasts over WebSocket),
// and returns the captured session.
func (s *Server) Replay(ctx context.Context, req ReplayRequest) (*ProxySession, error) {
	rawURL := strings.TrimSpace(req.URL)
	if rawURL == "" {
		return nil, errors.New("url is required")
	}
	parsedURL, err := url.Parse(rawURL)
	if err != nil || parsedURL.Host == "" {
		return nil, fmt.Errorf("invalid url: %q", rawURL)
	}
	scheme := strings.ToLower(parsedURL.Scheme)
	if scheme != "http" && scheme != "https" {
		return nil, fmt.Errorf("unsupported url scheme %q (only http/https supported)", parsedURL.Scheme)
	}

	method := strings.ToUpper(strings.TrimSpace(req.Method))
	if method == "" {
		method = http.MethodGet
	}
	if method == http.MethodConnect {
		return nil, errors.New("CONNECT tunnels cannot be replayed")
	}

	timeoutMs := req.TimeoutMs
	if timeoutMs <= 0 {
		timeoutMs = defaultReplayTimeoutMs
	} else if timeoutMs > maxReplayTimeoutMs {
		timeoutMs = maxReplayTimeoutMs
	}

	reqCtx, cancel := context.WithTimeout(ctx, time.Duration(timeoutMs)*time.Millisecond)
	defer cancel()

	var bodyReader io.Reader
	if req.Body != "" {
		bodyReader = strings.NewReader(req.Body)
	}

	httpReq, err := http.NewRequestWithContext(reqCtx, method, parsedURL.String(), bodyReader)
	if err != nil {
		return nil, fmt.Errorf("build request failed: %w", err)
	}

	cleanedReqHeaders := make(map[string]string)
	for k, v := range req.Headers {
		key := strings.TrimSpace(k)
		if key == "" {
			continue
		}
		lower := strings.ToLower(key)
		// Skip hop-by-hop / framing headers and Accept-Encoding (let Transport auto-decompress).
		switch lower {
		case "host", "content-length", "transfer-encoding", "connection", "proxy-connection", "keep-alive", "accept-encoding":
			continue
		}
		httpReq.Header.Set(key, v)
		cleanedReqHeaders[key] = v
	}

	transport := &http.Transport{
		Proxy: nil, // Send directly to upstream without looping back into MITM proxy
		TLSClientConfig: &tls.Config{
			InsecureSkipVerify: true, // Matches proxy SslInsecure=true for staging/self-signed servers
		},
		DisableCompression: false,
	}
	defer transport.CloseIdleConnections()

	client := &http.Client{
		Transport: transport,
		Timeout:   time.Duration(timeoutMs) * time.Millisecond,
	}
	if !req.FollowRedirects {
		client.CheckRedirect = func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		}
	}

	startTime := time.Now()
	resp, err := client.Do(httpReq)
	durationMs := time.Since(startTime).Milliseconds()
	if durationMs < 0 {
		durationMs = 0
	}

	reqBodyDisplay := req.Body
	if len(reqBodyDisplay) > maxSessionBodyBytes {
		reqBodyDisplay = reqBodyDisplay[:maxSessionBodyBytes] + "\n...(truncated)"
	}

	path := parsedURL.Path
	if path == "" {
		path = "/"
	}

	if err != nil {
		sess := &ProxySession{
			ID:          uuid.NewString(),
			Timestamp:   startTime.UnixMilli(),
			Method:      method,
			URL:         parsedURL.String(),
			Host:        parsedURL.Host,
			Path:        path,
			Scheme:      scheme,
			StatusCode:  http.StatusBadGateway,
			StatusText:  "Replay Error",
			DurationMs:  durationMs,
			ReqHeaders:  cleanedReqHeaders,
			ReqBody:     reqBodyDisplay,
			ReqSize:     int64(len(req.Body)),
			RespHeaders: map[string]string{},
			RespBody:    err.Error(),
			RespSize:    int64(len(err.Error())),
			IsMocked:    false,
			ClientIP:    "Replay",
			ClientID:    "replay",
			ClientName:  "Replay",
		}
		s.sessionBuf.Add(sess)
		return sess, nil
	}
	defer resp.Body.Close()

	respBytes, readErr := io.ReadAll(io.LimitReader(resp.Body, maxReplayRespReadBytes))
	if readErr != nil && len(respBytes) == 0 {
		respBytes = []byte(readErr.Error())
	}

	respHeaders := make(map[string]string, len(resp.Header))
	for k, vals := range resp.Header {
		respHeaders[k] = strings.Join(vals, ", ")
	}

	respBodyStr, respBodyEncoding := EncodeResponseBodyForSession(
		respBytes,
		resp.Header.Get("Content-Type"),
	)

	statusText := http.StatusText(resp.StatusCode)
	if statusText == "" {
		statusText = resp.Status
	}

	sess := &ProxySession{
		ID:               uuid.NewString(),
		Timestamp:        startTime.UnixMilli(),
		Method:           method,
		URL:              parsedURL.String(),
		Host:             parsedURL.Host,
		Path:             path,
		Scheme:           scheme,
		StatusCode:       resp.StatusCode,
		StatusText:       statusText,
		DurationMs:       durationMs,
		ReqHeaders:       cleanedReqHeaders,
		ReqBody:          reqBodyDisplay,
		ReqSize:          int64(len(req.Body)),
		RespHeaders:      respHeaders,
		RespBody:         respBodyStr,
		RespBodyEncoding: respBodyEncoding,
		RespSize:         int64(len(respBytes)),
		IsMocked:         false,
		ClientIP:         "Replay",
		ClientID:         "replay",
		ClientName:       "Replay",
	}
	s.sessionBuf.Add(sess)
	return sess, nil
}
