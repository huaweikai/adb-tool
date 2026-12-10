package proxy

import (
	"compress/gzip"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
)

func TestReplayVerifiesTargetCertificate(t *testing.T) {
	var received atomic.Int32
	origin := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		received.Add(1)
		w.WriteHeader(http.StatusNoContent)
	}))
	defer origin.Close()
	srv, err := NewServer(Config{StorageDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	req := ReplayRequest{Method: http.MethodPost, URL: origin.URL, Body: "test payload"}
	if _, err := srv.SetVerifyTargetCertificate(true); err != nil {
		t.Fatal(err)
	}
	sess, err := srv.Replay(context.Background(), req)
	if err != nil || sess.StatusCode != http.StatusBadGateway ||
		!strings.Contains(sess.RespBody, "certificate") || received.Load() != 0 {
		t.Fatalf("replay should reject an untrusted certificate before sending the request: %+v, %v", sess, err)
	}

	if _, err := srv.SetVerifyTargetCertificate(false); err != nil {
		t.Fatal(err)
	}
	sess, err = srv.Replay(context.Background(), req)
	if err != nil || sess.StatusCode != http.StatusNoContent || received.Load() != 1 {
		t.Fatalf("compatibility mode should reach the origin: %+v, %v", sess, err)
	}

	if _, err := srv.SetVerifyTargetCertificate(true); err != nil {
		t.Fatal(err)
	}
	sess, err = srv.Replay(context.Background(), req)
	if err != nil || sess.StatusCode != http.StatusBadGateway || received.Load() != 1 {
		t.Fatalf("replay should reject the origin after verification is re-enabled: %+v, %v", sess, err)
	}
}

func TestReplaySendsRequestRecordsSessionAndDecompressesGzip(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if r.Method != http.MethodPost {
			t.Errorf("expected POST, got %s", r.Method)
		}
		if r.Header.Get("X-Custom-Token") != "abc-123" {
			t.Errorf("expected custom header, got %q", r.Header.Get("X-Custom-Token"))
		}
		if string(body) != `{"amount":99}` {
			t.Errorf("unexpected body: %s", string(body))
		}

		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("X-Server-Echo", "ok")
		if strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
			w.Header().Set("Content-Encoding", "gzip")
			w.WriteHeader(http.StatusCreated)
			gz := gzip.NewWriter(w)
			_, _ = gz.Write([]byte(`{"orderId":"ORD-1","ok":true}`))
			_ = gz.Close()
			return
		}
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte(`{"orderId":"ORD-1","ok":true}`))
	}))
	defer ts.Close()

	dir, err := os.MkdirTemp("", "proxy_replay_test_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)

	srv, err := NewServer(Config{Port: 0, StorageDir: dir, MaxHistory: 20})
	if err != nil {
		t.Fatal(err)
	}

	sess, err := srv.Replay(context.Background(), ReplayRequest{
		Method: "post",
		URL:    ts.URL + "/v1/orders?debug=1",
		Headers: map[string]string{
			"Content-Type":    "application/json",
			"X-Custom-Token":  "abc-123",
			"Content-Length":  "9999", // should be stripped
			"Accept-Encoding": "gzip", // should be stripped so Transport auto-decompresses
		},
		Body: `{"amount":99}`,
	})
	if err != nil {
		t.Fatalf("Replay failed: %v", err)
	}
	if sess.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201, got %d", sess.StatusCode)
	}
	if sess.RespBody != `{"orderId":"ORD-1","ok":true}` {
		t.Fatalf("expected decompressed JSON body, got %q", sess.RespBody)
	}
	if sess.ClientIP != "Replay" {
		t.Fatalf("expected ClientIP=Replay, got %q", sess.ClientIP)
	}
	if sess.RespHeaders["X-Server-Echo"] != "ok" {
		t.Fatalf("expected echoed response header, got %v", sess.RespHeaders)
	}
	if srv.Sessions().Count() != 1 {
		t.Fatalf("expected replay session added to SessionStore, got %d", srv.Sessions().Count())
	}
}

func TestReplayRedirectOptionAndValidation(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/redirect" {
			http.Redirect(w, r, "/final", http.StatusFound)
			return
		}
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("arrived"))
	}))
	defer ts.Close()

	dir, err := os.MkdirTemp("", "proxy_replay_redir_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)

	srv, err := NewServer(Config{Port: 0, StorageDir: dir, MaxHistory: 20})
	if err != nil {
		t.Fatal(err)
	}

	// Default: does not follow redirects
	s1, err := srv.Replay(context.Background(), ReplayRequest{
		Method: "GET",
		URL:    ts.URL + "/redirect",
	})
	if err != nil {
		t.Fatal(err)
	}
	if s1.StatusCode != http.StatusFound {
		t.Fatalf("expected 302 when FollowRedirects=false, got %d", s1.StatusCode)
	}

	// FollowRedirects: true
	s2, err := srv.Replay(context.Background(), ReplayRequest{
		Method:          "GET",
		URL:             ts.URL + "/redirect",
		FollowRedirects: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	if s2.StatusCode != http.StatusOK || s2.RespBody != "arrived" {
		t.Fatalf("expected 200 arrived when FollowRedirects=true, got %d %q", s2.StatusCode, s2.RespBody)
	}

	// Validation errors
	if _, err := srv.Replay(context.Background(), ReplayRequest{URL: "file:///etc/passwd"}); err == nil {
		t.Fatalf("expected error for non-http scheme")
	}
	if _, err := srv.Replay(context.Background(), ReplayRequest{Method: "CONNECT", URL: ts.URL}); err == nil {
		t.Fatalf("expected error for CONNECT method")
	}
}
