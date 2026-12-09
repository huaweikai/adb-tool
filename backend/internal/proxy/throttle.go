package proxy

import (
	"context"
	"encoding/json"
	"io"
	"math/rand"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// ThrottleProfile configures global weak-network simulation across proxied traffic.
type ThrottleProfile struct {
	Enabled        bool   `json:"enabled"`
	Preset         string `json:"preset"`         // "off" | "slow_fixed" | "3g" | "2g" | "elevator" | "offline" | "custom"
	MinDelayMs     int    `json:"minDelayMs"`     // Minimum artificial delay in ms (0..120000)
	MaxDelayMs     int    `json:"maxDelayMs"`     // Maximum artificial delay in ms (>= MinDelayMs, 0..120000)
	DownloadKbps   int    `json:"downloadKbps"`   // Downstream speed cap in KB/s (0 = unlimited)
	UploadKbps     int    `json:"uploadKbps"`     // Upstream speed cap in KB/s (0 = unlimited)
	DropRatePct    int    `json:"dropRatePct"`    // 0..100 probability of fault injection
	DropMode       string `json:"dropMode"`       // "drop" (502 + close conn) | "timeout" (504)
	TargetClientID string `json:"targetClientId"` // "" = all devices; otherwise specific clientId (e.g. "usb:SER_1")
	HostPattern    string `json:"hostPattern"`    // "" = all hosts; optional comma-separated host/wildcard patterns
}

func defaultThrottleProfile() ThrottleProfile {
	return ThrottleProfile{
		Enabled:  false,
		Preset:   "off",
		DropMode: "drop",
	}
}

// Normalize clamps out-of-range fields and enforces invariants.
func (p ThrottleProfile) Normalize() ThrottleProfile {
	p.Preset = strings.TrimSpace(p.Preset)
	if p.Preset == "" {
		if p.Enabled {
			p.Preset = "custom"
		} else {
			p.Preset = "off"
		}
	}
	if p.MinDelayMs < 0 {
		p.MinDelayMs = 0
	}
	if p.MinDelayMs > 120000 {
		p.MinDelayMs = 120000
	}
	if p.MaxDelayMs < 0 {
		p.MaxDelayMs = 0
	}
	if p.MaxDelayMs > 120000 {
		p.MaxDelayMs = 120000
	}
	if p.MaxDelayMs < p.MinDelayMs {
		p.MaxDelayMs = p.MinDelayMs
	}
	if p.DownloadKbps < 0 {
		p.DownloadKbps = 0
	}
	if p.DownloadKbps > 1024000 {
		p.DownloadKbps = 1024000
	}
	if p.UploadKbps < 0 {
		p.UploadKbps = 0
	}
	if p.UploadKbps > 1024000 {
		p.UploadKbps = 1024000
	}
	if p.DropRatePct < 0 {
		p.DropRatePct = 0
	}
	if p.DropRatePct > 100 {
		p.DropRatePct = 100
	}
	mode := strings.ToLower(strings.TrimSpace(p.DropMode))
	if mode != "timeout" {
		mode = "drop"
	}
	p.DropMode = mode
	p.TargetClientID = strings.TrimSpace(p.TargetClientID)
	p.HostPattern = strings.TrimSpace(p.HostPattern)
	return p
}

// Matches reports whether this throttle profile applies to a request from [clientID] to [host].
func (p ThrottleProfile) Matches(clientID, host string) bool {
	if !p.Enabled {
		return false
	}
	normHost := strings.ToLower(strings.TrimSpace(host))
	if idx := strings.LastIndex(normHost, ":"); idx > 0 && !strings.Contains(normHost, "]") {
		normHost = normHost[:idx]
	}
	// Never throttle certificate download magic domains.
	if normHost == "mitm.it" || normHost == "adb.tool" {
		return false
	}
	if p.TargetClientID != "" && clientID != p.TargetClientID {
		return false
	}
	if p.HostPattern != "" {
		matched := false
		for _, part := range strings.Split(p.HostPattern, ",") {
			pat := strings.ToLower(strings.TrimSpace(part))
			if pat == "" {
				continue
			}
			if strings.HasPrefix(pat, "*.") {
				suffix := pat[1:] // ".example.com"
				bare := pat[2:]   // "example.com"
				if normHost == bare || strings.HasSuffix(normHost, suffix) {
					matched = true
					break
				}
			} else if strings.Contains(normHost, pat) {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	return true
}

// SampleDelayMs draws a delay in [MinDelayMs, MaxDelayMs] using randIntn (defaults to rand.Intn).
func (p ThrottleProfile) SampleDelayMs(randIntn func(int) int) int {
	if p.MaxDelayMs <= 0 {
		return 0
	}
	if p.MinDelayMs >= p.MaxDelayMs {
		return p.MinDelayMs
	}
	if randIntn == nil {
		randIntn = rand.Intn
	}
	span := p.MaxDelayMs - p.MinDelayMs + 1
	return p.MinDelayMs + randIntn(span)
}

// ShouldDrop decides whether the current request should trigger a simulated failure.
func (p ThrottleProfile) ShouldDrop(randIntn func(int) int) bool {
	if p.DropRatePct <= 0 {
		return false
	}
	if p.DropRatePct >= 100 {
		return true
	}
	if randIntn == nil {
		randIntn = rand.Intn
	}
	return randIntn(100) < p.DropRatePct
}

// ThrottleStore manages the active ThrottleProfile with persistence.
// On cold startup, saved parameters are restored with Enabled forced to false
// so stale weak-network settings never silently break traffic on next app launch.
type ThrottleStore struct {
	mu      sync.RWMutex
	profile ThrottleProfile
	file    string
}

func NewThrottleStore(storageDir string) *ThrottleStore {
	s := &ThrottleStore{
		profile: defaultThrottleProfile(),
	}
	if storageDir != "" {
		s.file = filepath.Join(storageDir, "throttle.json")
		s.load()
	}
	return s
}

func (s *ThrottleStore) load() {
	data, err := os.ReadFile(s.file)
	if err != nil {
		return
	}
	var p ThrottleProfile
	if err := json.Unmarshal(data, &p); err != nil {
		return
	}
	p = p.Normalize()
	// Always start disabled on fresh process launch so testers aren't surprised by leftover throttling.
	p.Enabled = false
	s.profile = p
}

func (s *ThrottleStore) saveLocked() {
	if s.file == "" {
		return
	}
	data, err := json.MarshalIndent(s.profile, "", "  ")
	if err != nil {
		return
	}
	_ = os.MkdirAll(filepath.Dir(s.file), 0755)
	_ = os.WriteFile(s.file, data, 0644)
}

func (s *ThrottleStore) Get() ThrottleProfile {
	if s == nil {
		return defaultThrottleProfile()
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.profile
}

func (s *ThrottleStore) Set(p ThrottleProfile) ThrottleProfile {
	norm := p.Normalize()
	if s == nil {
		return norm
	}
	s.mu.Lock()
	s.profile = norm
	s.saveLocked()
	s.mu.Unlock()
	return norm
}

// sleepWithContext sleeps for [ms] milliseconds unless ctx is canceled first.
func sleepWithContext(ctx context.Context, ms int) bool {
	clamped := clampDelayMs(ms)
	if clamped <= 0 {
		return true
	}
	timer := time.NewTimer(time.Duration(clamped) * time.Millisecond)
	defer timer.Stop()
	if ctx == nil {
		<-timer.C
		return true
	}
	select {
	case <-timer.C:
		return true
	case <-ctx.Done():
		return false
	}
}

// throttledReader rate-limits an io.Reader to approximately [bytesPerSec] bytes/sec.
// It paces reads smoothly in ~50ms slices and exits promptly if ctx is canceled.
type throttledReader struct {
	r           io.Reader
	bytesPerSec int64
	chunkSize   int
	ctx         context.Context
	started     bool
	startTime   time.Time
	totalRead   int64
}

func newThrottledReader(r io.Reader, bytesPerSec int64, ctx context.Context) io.Reader {
	if r == nil || bytesPerSec <= 0 {
		return r
	}
	// Aim for ~50ms per chunk so progress bars & image loading animate smoothly.
	chunk := int(bytesPerSec / 20)
	if chunk < 256 {
		chunk = 256
	}
	if chunk > 16*1024 {
		chunk = 16 * 1024
	}
	return &throttledReader{
		r:           r,
		bytesPerSec: bytesPerSec,
		chunkSize:   chunk,
		ctx:         ctx,
	}
}

func (t *throttledReader) Read(p []byte) (int, error) {
	if t.ctx != nil {
		select {
		case <-t.ctx.Done():
			return 0, t.ctx.Err()
		default:
		}
	}
	if !t.started {
		t.started = true
		t.startTime = time.Now()
	}

	slice := p
	if len(slice) > t.chunkSize {
		slice = p[:t.chunkSize]
	}

	n, err := t.r.Read(slice)
	if n > 0 {
		t.totalRead += int64(n)
		expected := time.Duration(float64(t.totalRead) / float64(t.bytesPerSec) * float64(time.Second))
		elapsed := time.Since(t.startTime)
		if wait := expected - elapsed; wait > 0 {
			timer := time.NewTimer(wait)
			if t.ctx != nil {
				select {
				case <-timer.C:
				case <-t.ctx.Done():
					timer.Stop()
					return n, t.ctx.Err()
				}
			} else {
				<-timer.C
			}
		}
	}
	return n, err
}
