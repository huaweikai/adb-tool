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
	"sync/atomic"
	"time"
)

// ThrottleProfile configures global weak-network simulation across proxied traffic.
type ThrottleProfile struct {
	Enabled        bool   `json:"enabled"`
	Preset         string `json:"preset"`         // "off" | "slow_fixed" | "3g" | "2g" | "elevator" | "offline" | "custom"
	MinDelayMs     int    `json:"minDelayMs"`     // Minimum artificial delay in ms (0..120000)
	MaxDelayMs     int    `json:"maxDelayMs"`     // Maximum artificial delay in ms (>= MinDelayMs, 0..120000)
	DownloadKbps    int    `json:"downloadKbps"`    // Downstream speed cap in KB/s (0 = unlimited)
	UploadKbps      int    `json:"uploadKbps"`      // Upstream speed cap in KB/s (0 = unlimited)
	SharedBandwidth bool   `json:"sharedBandwidth"` // When true, concurrent flows from the same client share the bandwidth cap
	DropRatePct     int    `json:"dropRatePct"`     // 0..100 probability of fault injection
	DropMode       string `json:"dropMode"`       // "drop" (502) | "timeout" (504) | "blackhole" (silent hang until client timeout)
	TargetClientID  string `json:"targetClientId"`  // "" = all devices; otherwise specific clientId (e.g. "usb:SER_1")
	HostPattern     string `json:"hostPattern"`     // "" = all hosts; optional comma/semicolon-separated host/wildcard patterns
	HostMode        string `json:"hostMode"`        // "include" (default: throttle matching hosts) | "exclude" (skip matching hosts)
}

// HasEffect reports whether the profile has at least one active network impairment parameter.
func (p ThrottleProfile) HasEffect() bool {
	return p.MaxDelayMs > 0 || p.DownloadKbps > 0 || p.UploadKbps > 0 || p.DropRatePct > 0
}

// SessionLabel returns a concise human-readable badge label for captured ProxySession records.
func (p ThrottleProfile) SessionLabel() string {
	switch strings.ToLower(strings.TrimSpace(p.Preset)) {
	case "slow_fixed":
		return "Throttle (1s Delay)"
	case "3g":
		return "Throttle (3G)"
	case "2g":
		return "Throttle (2G)"
	case "elevator":
		return "Throttle (Jitter)"
	case "offline":
		return "Throttle (Offline)"
	default:
		return "Throttle (Custom)"
	}
}

func defaultThrottleProfile() ThrottleProfile {
	return ThrottleProfile{
		Enabled:  false,
		Preset:   "off",
		DropMode: "drop",
		HostMode: "include",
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
	switch mode {
	case "timeout", "blackhole":
	default:
		mode = "drop"
	}
	p.DropMode = mode
	p.TargetClientID = strings.TrimSpace(p.TargetClientID)
	p.HostPattern = strings.TrimSpace(p.HostPattern)
	hostMode := strings.ToLower(strings.TrimSpace(p.HostMode))
	if hostMode != "exclude" {
		hostMode = "include"
	}
	p.HostMode = hostMode
	return p
}

// Matches reports whether this throttle profile applies to a request from [clientID] to [host].
func (p ThrottleProfile) Matches(clientID, host string) bool {
	if !p.Enabled {
		return false
	}
	normHost := NormalizePassthroughPattern(host)
	// Never throttle certificate download magic domains.
	if normHost == "mitm.it" || normHost == "adb.tool" {
		return false
	}
	if p.TargetClientID != "" && clientID != p.TargetClientID {
		return false
	}
	if p.HostPattern != "" {
		parts := strings.FieldsFunc(p.HostPattern, func(r rune) bool {
			return r == ',' || r == '，' || r == ';' || r == '；' || r == '\n' || r == '\r'
		})
		hasPattern := false
		matched := false
		for _, part := range parts {
			pat := NormalizePassthroughPattern(part)
			if pat == "" {
				continue
			}
			hasPattern = true
			if pat == "*" {
				matched = true
				break
			}
			if strings.HasPrefix(pat, "*.") {
				suffix := pat[1:] // ".example.com"
				bare := pat[2:]   // "example.com"
				if bare != "" && (normHost == bare || strings.HasSuffix(normHost, suffix)) {
					matched = true
					break
				}
			} else if strings.Contains(normHost, pat) {
				matched = true
				break
			}
		}
		if hasPattern {
			if strings.EqualFold(strings.TrimSpace(p.HostMode), "exclude") {
				if matched {
					return false
				}
			} else if !matched {
				return false
			}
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

// ThrottleStats reports hit and drop counters since the current throttle profile was applied.
type ThrottleStats struct {
	Matched int64 `json:"matched"`
	Dropped int64 `json:"dropped"`
}

// bandwidthBucket coordinates an aggregate byte-rate cap across multiple concurrent
// flows from the same client origin (e.g. a phone fetching 8 images + API calls at once).
type bandwidthBucket struct {
	mu          sync.Mutex
	bytesPerSec int64
	nextAllowed time.Time
}

func (b *bandwidthBucket) reserve(n int) time.Duration {
	wait, _, _ := b.reserveWithEnd(n)
	return wait
}

func (b *bandwidthBucket) reserveWithEnd(n int) (wait time.Duration, reservedEnd time.Time, chunkDur time.Duration) {
	if b == nil || b.bytesPerSec <= 0 || n <= 0 {
		return 0, time.Time{}, 0
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	now := time.Now()
	if b.nextAllowed.IsZero() || now.After(b.nextAllowed) {
		b.nextAllowed = now
	}
	chunkDur = time.Duration(float64(n) / float64(b.bytesPerSec) * float64(time.Second))
	b.nextAllowed = b.nextAllowed.Add(chunkDur)
	return b.nextAllowed.Sub(now), b.nextAllowed, chunkDur
}

func (b *bandwidthBucket) refund(unused time.Duration) {
	if b == nil || unused <= 0 {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	now := time.Now()
	if b.nextAllowed.After(now) {
		b.nextAllowed = b.nextAllowed.Add(-unused)
		if b.nextAllowed.Before(now) {
			b.nextAllowed = now
		}
	}
}

// ThrottleStore manages the active ThrottleProfile with persistence.
// On cold startup, saved parameters are restored with Enabled forced to false
// so stale weak-network settings never silently break traffic on next app launch.
type ThrottleStore struct {
	mu           sync.RWMutex
	profile      ThrottleProfile
	file         string
	epochCh      chan struct{}
	buckets      map[string]*bandwidthBucket
	matchedCount atomic.Int64
	droppedCount atomic.Int64
}

func NewThrottleStore(storageDir string) *ThrottleStore {
	s := &ThrottleStore{
		profile: defaultThrottleProfile(),
		epochCh: make(chan struct{}),
		buckets: make(map[string]*bandwidthBucket),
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
	p, _ := s.GetWithSignal()
	return p
}

// GetWithSignal returns the active profile along with a channel that closes as soon
// as the throttle configuration is disabled or modified, allowing in-flight delays
// and bandwidth-limited readers to release immediately.
func (s *ThrottleStore) GetWithSignal() (ThrottleProfile, <-chan struct{}) {
	if s == nil {
		return defaultThrottleProfile(), nil
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.profile, s.epochCh
}

func (s *ThrottleStore) Set(p ThrottleProfile) ThrottleProfile {
	norm := p.Normalize()
	if s == nil {
		return norm
	}
	s.mu.Lock()
	s.profile = norm
	s.saveLocked()
	s.matchedCount.Store(0)
	s.droppedCount.Store(0)
	s.buckets = make(map[string]*bandwidthBucket)
	if s.epochCh != nil {
		close(s.epochCh)
	}
	s.epochCh = make(chan struct{})
	s.mu.Unlock()
	return norm
}

// GetBucket returns a shared bandwidth bucket scoped to [direction] ("down"|"up")
// and [clientID] for the current throttle epoch.
func (s *ThrottleStore) GetBucket(direction, clientID string, bytesPerSec int64) *bandwidthBucket {
	if s == nil || bytesPerSec <= 0 {
		return nil
	}
	key := direction + ":" + clientID
	s.mu.RLock()
	if b, ok := s.buckets[key]; ok && b.bytesPerSec == bytesPerSec {
		s.mu.RUnlock()
		return b
	}
	s.mu.RUnlock()

	s.mu.Lock()
	defer s.mu.Unlock()
	if s.buckets == nil {
		s.buckets = make(map[string]*bandwidthBucket)
	}
	if b, ok := s.buckets[key]; ok && b.bytesPerSec == bytesPerSec {
		return b
	}
	b := &bandwidthBucket{bytesPerSec: bytesPerSec}
	s.buckets[key] = b
	return b
}

func (s *ThrottleStore) RecordMatch() {
	if s != nil {
		s.matchedCount.Add(1)
	}
}

func (s *ThrottleStore) RecordMatchIfCurrent(abortCh <-chan struct{}) {
	if s == nil {
		return
	}
	if abortCh == nil {
		s.matchedCount.Add(1)
		return
	}
	s.mu.RLock()
	if s.epochCh == abortCh {
		s.matchedCount.Add(1)
	}
	s.mu.RUnlock()
}

func (s *ThrottleStore) RecordDrop() {
	if s != nil {
		s.droppedCount.Add(1)
	}
}

func (s *ThrottleStore) RecordDropIfCurrent(abortCh <-chan struct{}) {
	if s == nil {
		return
	}
	if abortCh == nil {
		s.droppedCount.Add(1)
		return
	}
	s.mu.RLock()
	if s.epochCh == abortCh {
		s.droppedCount.Add(1)
	}
	s.mu.RUnlock()
}

func isAbortClosed(abortCh <-chan struct{}) bool {
	if abortCh == nil {
		return false
	}
	select {
	case <-abortCh:
		return true
	default:
		return false
	}
}

func (s *ThrottleStore) Stats() ThrottleStats {
	if s == nil {
		return ThrottleStats{}
	}
	return ThrottleStats{
		Matched: s.matchedCount.Load(),
		Dropped: s.droppedCount.Load(),
	}
}

// hangUntilCancelOrAbort blocks silently until the client cancels/times out (returns false),
// the safety bound elapses (returns false), or abortCh closes because the user disabled
// or updated throttling (returns true so the request can proceed normally).
func hangUntilCancelOrAbort(ctx context.Context, abortCh <-chan struct{}) bool {
	timer := time.NewTimer(time.Duration(maxThrottleSleepMs) * time.Millisecond)
	defer timer.Stop()
	if ctx == nil {
		select {
		case <-abortCh:
			return true
		case <-timer.C:
			return false
		}
	}
	select {
	case <-ctx.Done():
		return false
	case <-abortCh:
		return true
	case <-timer.C:
		return false
	}
}

const maxThrottleSleepMs = 600000 // 10 minutes upper safety bound (includes computed upload pacing)

// sleepWithContext sleeps for [ms] milliseconds unless ctx is canceled first.
func sleepWithContext(ctx context.Context, ms int) bool {
	return sleepWithContextOrAbort(ctx, nil, ms)
}

// sleepWithContextOrAbort sleeps for [ms] milliseconds.
// Returns false ONLY when [ctx] (the client request) is canceled.
// If [abortCh] closes (e.g. user disabled or changed throttling), it wakes up
// immediately and returns true so the request proceeds unblocked.
func sleepWithContextOrAbort(ctx context.Context, abortCh <-chan struct{}, ms int) bool {
	if ms <= 0 {
		return true
	}
	return sleepDurationWithContextOrAbort(ctx, abortCh, time.Duration(ms)*time.Millisecond)
}

// sleepDurationWithContextOrAbort sleeps for [d] unless ctx is canceled (returns false)
// or abortCh closes (returns true immediately).
func sleepDurationWithContextOrAbort(ctx context.Context, abortCh <-chan struct{}, d time.Duration) bool {
	if d <= 0 {
		return true
	}
	maxDur := time.Duration(maxThrottleSleepMs) * time.Millisecond
	if d > maxDur {
		d = maxDur
	}
	if isAbortClosed(abortCh) {
		return true
	}
	timer := time.NewTimer(d)
	defer timer.Stop()
	if ctx == nil && abortCh == nil {
		<-timer.C
		return true
	}
	if ctx == nil {
		select {
		case <-timer.C:
			return true
		case <-abortCh:
			return true
		}
	}
	select {
	case <-timer.C:
		return true
	case <-abortCh:
		return true
	case <-ctx.Done():
		return false
	}
}

// throttledReader rate-limits an io.Reader to approximately [bytesPerSec] bytes/sec.
// It paces reads smoothly in ~50ms slices, caps idle-time burst credit, exits promptly
// if ctx is canceled, and bypasses throttling immediately if abortCh closes.
type throttledReader struct {
	r           io.Reader
	bytesPerSec int64
	chunkSize   int
	ctx         context.Context
	abortCh     <-chan struct{}
	bucket      *bandwidthBucket
	nextAllowed time.Time
	bypassed    bool
	onDone      func()
	doneOnce    sync.Once
}

func newThrottledReader(r io.Reader, bytesPerSec int64, ctx context.Context) io.Reader {
	return newThrottledReaderWithOptions(r, bytesPerSec, ctx, nil, nil, nil)
}

func throttleChunkSize(bytesPerSec int64) int {
	// Aim for ~50ms per chunk so progress bars animate smoothly and canceled
	// requests never pre-reserve large chunks of a shared bandwidth bucket.
	chunk := int(bytesPerSec / 20)
	if chunk < 256 {
		chunk = 256
	}
	if chunk > 16*1024 {
		chunk = 16 * 1024
	}
	return chunk
}

// paceBufferedUpload sleeps incrementally in ~50ms slices for a buffered request body.
// Returns false ONLY when ctx is canceled; unused bucket reservation for the active
// slice is refunded so canceled uploads never stall subsequent sibling requests.
func paceBufferedUpload(
	ctx context.Context,
	abortCh <-chan struct{},
	totalBytes int,
	bytesPerSec int64,
	bucket *bandwidthBucket,
) bool {
	if totalBytes <= 0 || bytesPerSec <= 0 {
		return true
	}
	chunkSize := throttleChunkSize(bytesPerSec)
	remaining := totalBytes
	for remaining > 0 {
		if ctx != nil {
			select {
			case <-ctx.Done():
				return false
			default:
			}
		}
		if isAbortClosed(abortCh) {
			return true
		}
		n := remaining
		if n > chunkSize {
			n = chunkSize
		}
		remaining -= n

		var (
			wait        time.Duration
			reservedEnd time.Time
			chunkDur    time.Duration
		)
		if bucket != nil {
			wait, reservedEnd, chunkDur = bucket.reserveWithEnd(n)
		} else {
			wait = time.Duration(float64(n) / float64(bytesPerSec) * float64(time.Second))
		}
		if wait > 0 {
			if !sleepDurationWithContextOrAbort(ctx, abortCh, wait) {
				if bucket != nil && !reservedEnd.IsZero() {
					unused := time.Until(reservedEnd)
					if unused > chunkDur {
						unused = chunkDur
					}
					bucket.refund(unused)
				}
				return false
			}
			if isAbortClosed(abortCh) {
				return true
			}
		}
	}
	return true
}

func newThrottledReaderWithOptions(
	r io.Reader,
	bytesPerSec int64,
	ctx context.Context,
	abortCh <-chan struct{},
	bucket *bandwidthBucket,
	onDone func(),
) io.Reader {
	if r == nil || bytesPerSec <= 0 {
		return r
	}
	return &throttledReader{
		r:           r,
		bytesPerSec: bytesPerSec,
		chunkSize:   throttleChunkSize(bytesPerSec),
		ctx:         ctx,
		abortCh:     abortCh,
		bucket:      bucket,
		onDone:      onDone,
	}
}

func (t *throttledReader) notifyDone() {
	if t.onDone != nil {
		t.doneOnce.Do(t.onDone)
	}
}

func (t *throttledReader) checkBypassed() bool {
	if t.bypassed {
		return true
	}
	if t.abortCh != nil {
		select {
		case <-t.abortCh:
			t.bypassed = true
			return true
		default:
		}
	}
	return false
}

func (t *throttledReader) Read(p []byte) (int, error) {
	if t.ctx != nil {
		select {
		case <-t.ctx.Done():
			t.notifyDone()
			return 0, t.ctx.Err()
		default:
		}
	}
	if t.checkBypassed() {
		n, err := t.r.Read(p)
		if err != nil {
			t.notifyDone()
		}
		return n, err
	}

	slice := p
	if len(slice) > t.chunkSize {
		slice = p[:t.chunkSize]
	}

	n, err := t.r.Read(slice)
	if n > 0 && !t.checkBypassed() {
		var (
			wait        time.Duration
			reservedEnd time.Time
			chunkDur    time.Duration
		)
		if t.bucket != nil {
			wait, reservedEnd, chunkDur = t.bucket.reserveWithEnd(n)
		} else {
			now := time.Now()
			// Reset schedule when upstream paused so idle periods cannot accumulate burst credit.
			if t.nextAllowed.IsZero() || now.After(t.nextAllowed) {
				t.nextAllowed = now
			}
			chunkDur = time.Duration(float64(n) / float64(t.bytesPerSec) * float64(time.Second))
			t.nextAllowed = t.nextAllowed.Add(chunkDur)
			wait = time.Until(t.nextAllowed)
		}
		if wait > 0 {
			timer := time.NewTimer(wait)
			if t.ctx != nil {
				select {
				case <-timer.C:
				case <-t.abortCh:
					timer.Stop()
					t.bypassed = true
				case <-t.ctx.Done():
					timer.Stop()
					if t.bucket != nil && !reservedEnd.IsZero() {
						unused := time.Until(reservedEnd)
						if unused > chunkDur {
							unused = chunkDur
						}
						t.bucket.refund(unused)
					}
					t.notifyDone()
					return n, t.ctx.Err()
				}
			} else if t.abortCh != nil {
				select {
				case <-timer.C:
				case <-t.abortCh:
					timer.Stop()
					t.bypassed = true
				}
			} else {
				<-timer.C
			}
		}
	}
	if err != nil {
		t.notifyDone()
	}
	return n, err
}

type failingReader struct {
	err error
}

func (f failingReader) Read([]byte) (int, error) {
	return 0, f.err
}
