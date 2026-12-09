package proxy

import (
	"bytes"
	"encoding/base64"
	"fmt"
	"strings"
)

const maxInlineImageBytes = 2 * 1024 * 1024 // 2 MB

// DetectImageMIME returns a raster image MIME type when either the payload magic bytes
// or the declared Content-Type indicate a binary image (excluding text-based SVG).
func DetectImageMIME(contentType string, raw []byte) string {
	// 1. Magic-byte detection first so mislabeled responses (e.g. qr_code.html returning PNG)
	// are still recognized accurately.
	if len(raw) >= 8 && bytes.Equal(raw[:8], []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}) {
		return "image/png"
	}
	if len(raw) >= 3 && raw[0] == 0xff && raw[1] == 0xd8 && raw[2] == 0xff {
		return "image/jpeg"
	}
	if len(raw) >= 6 && (bytes.HasPrefix(raw, []byte("GIF87a")) || bytes.HasPrefix(raw, []byte("GIF89a"))) {
		return "image/gif"
	}
	if len(raw) >= 12 && bytes.HasPrefix(raw, []byte("RIFF")) && bytes.Equal(raw[8:12], []byte("WEBP")) {
		return "image/webp"
	}
	if len(raw) >= 2 && raw[0] == 'B' && raw[1] == 'M' {
		// Require BMP header size sanity to avoid matching arbitrary "BM..." text
		if len(raw) >= 54 {
			return "image/bmp"
		}
	}
	if len(raw) >= 4 && raw[0] == 0x00 && raw[1] == 0x00 && raw[2] == 0x01 && raw[3] == 0x00 {
		return "image/x-icon"
	}

	// 2. Fall back to declared Content-Type for other raster image types (e.g. avif/heic/tiff).
	ct := strings.ToLower(strings.TrimSpace(contentType))
	if semi := strings.IndexByte(ct, ';'); semi >= 0 {
		ct = strings.TrimSpace(ct[:semi])
	}
	if strings.HasPrefix(ct, "image/") && ct != "image/svg+xml" {
		return ct
	}
	return ""
}

// EncodeResponseBodyForSession encodes a response payload for transport over JSON/WebSocket.
// Binary images are preserved losslessly as base64 (encoding="base64") instead of being
// corrupted into UTF-8 replacement characters (U+FFFD).
func EncodeResponseBodyForSession(raw []byte, contentType string) (body string, encoding string) {
	if len(raw) == 0 {
		return "", ""
	}
	if mime := DetectImageMIME(contentType, raw); mime != "" {
		if len(raw) > maxInlineImageBytes {
			return fmt.Sprintf("(%s image too large for inline preview: %.2f MB)", mime, float64(len(raw))/(1024*1024)), ""
		}
		return base64.StdEncoding.EncodeToString(raw), "base64"
	}

	text := string(raw)
	if len(text) > maxSessionBodyBytes {
		text = text[:maxSessionBodyBytes] + "\n...(truncated)"
	}
	return text, ""
}
