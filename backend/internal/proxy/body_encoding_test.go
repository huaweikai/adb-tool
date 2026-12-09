package proxy

import (
	"bytes"
	"encoding/base64"
	"net/http"
	"net/url"
	"os"
	"testing"
	"time"

	mitmproxy "github.com/lqqyt2423/go-mitmproxy/proxy"
)

// Minimal valid 1x1 transparent PNG bytes.
var samplePNGBytes = []byte{
	0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
	0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
	0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
	0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
	0x89, 0x00, 0x00, 0x00, 0x0a, 0x49, 0x44, 0x41,
	0x54, 0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00,
	0x05, 0x00, 0x01, 0x0d, 0x0a, 0x2d, 0xb4, 0x00,
	0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae,
	0x42, 0x60, 0x82,
}

func TestEncodeResponseBodyForSessionImagesAndText(t *testing.T) {
	// Standard PNG with image/png header
	body, enc := EncodeResponseBodyForSession(samplePNGBytes, "image/png")
	if enc != "base64" {
		t.Fatalf("expected base64 encoding for image/png, got %q", enc)
	}
	decoded, err := base64.StdEncoding.DecodeString(body)
	if err != nil || !bytes.Equal(decoded, samplePNGBytes) {
		t.Fatalf("expected lossless PNG bytes after base64 round-trip, err=%v", err)
	}

	// PNG returned from an endpoint like qr_code.html with misleading text/html header
	body2, enc2 := EncodeResponseBodyForSession(samplePNGBytes, "text/html; charset=utf-8")
	if enc2 != "base64" {
		t.Fatalf("expected magic-byte PNG detection even with text/html header, got %q", enc2)
	}
	decoded2, err := base64.StdEncoding.DecodeString(body2)
	if err != nil || !bytes.Equal(decoded2, samplePNGBytes) {
		t.Fatalf("expected lossless PNG bytes for mislabeled response")
	}

	// SVG stays readable text
	svg := `<svg xmlns="http://www.w3.org/2000/svg"></svg>`
	body3, enc3 := EncodeResponseBodyForSession([]byte(svg), "image/svg+xml")
	if enc3 != "" || body3 != svg {
		t.Fatalf("expected SVG to stay plain text, got enc=%q body=%q", enc3, body3)
	}

	// Plain JSON stays text
	jsonStr := `{"ok":true}`
	body4, enc4 := EncodeResponseBodyForSession([]byte(jsonStr), "application/json")
	if enc4 != "" || body4 != jsonStr {
		t.Fatalf("expected JSON to stay plain text, got enc=%q body=%q", enc4, body4)
	}
}

func TestProxyAddonFlowToSessionPreservesPNGAsBase64(t *testing.T) {
	dir, err := os.MkdirTemp("", "proxy_img_session_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)

	srv, err := NewServer(Config{Port: 0, StorageDir: dir, MaxHistory: 10})
	if err != nil {
		t.Fatal(err)
	}
	addon := &proxyAddon{server: srv}

	u, _ := url.Parse("https://www.dynadot.com/qr_code.html?chs=200x200&cht=qr")
	flow := &mitmproxy.Flow{
		StartTime: time.Now(),
		Request: &mitmproxy.Request{
			Method: "GET",
			URL:    u,
			Header: make(http.Header),
		},
		Response: &mitmproxy.Response{
			StatusCode: http.StatusOK,
			Header:     http.Header{"Content-Type": []string{"image/png"}},
			Body:       samplePNGBytes,
		},
	}

	addon.Response(flow)

	sessions := srv.Sessions().GetAll("", 10)
	if len(sessions) != 1 {
		t.Fatalf("expected 1 session, got %d", len(sessions))
	}
	if sessions[0].RespBodyEncoding != "base64" {
		t.Fatalf("expected RespBodyEncoding=base64, got %q", sessions[0].RespBodyEncoding)
	}
	decoded, err := base64.StdEncoding.DecodeString(sessions[0].RespBody)
	if err != nil || !bytes.Equal(decoded, samplePNGBytes) {
		t.Fatalf("expected exact PNG bytes in captured session, err=%v", err)
	}
}
