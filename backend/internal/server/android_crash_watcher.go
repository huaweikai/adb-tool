package server

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
)

// AndroidCrashKind classifies the type of detected Android crash.
type AndroidCrashKind string

const (
	AndroidCrashKindCrash  AndroidCrashKind = "crash"  // Java/Kotlin FATAL EXCEPTION
	AndroidCrashKindAnr    AndroidCrashKind = "anr"    // ANR / Input dispatching timed out
	AndroidCrashKindNative AndroidCrashKind = "native" // Native signal / tombstone
)

// AndroidCrashRecord describes a detected and persisted Android crash event.
type AndroidCrashRecord struct {
	ID         string           `json:"id"`
	Serial     string           `json:"serial"`
	AdbSerial  string           `json:"adbSerial,omitempty"`
	Type       AndroidCrashKind `json:"type"`
	Package    string           `json:"package"`
	Summary    string           `json:"summary"`
	StackTrace string           `json:"stackTrace"`
	LogFile    string           `json:"logFile"`
	DetectedAt time.Time        `json:"detectedAt"`
}

// CrashWatcherStatus summarizes the live state of AndroidCrashWatcher.
type CrashWatcherStatus struct {
	Enabled    bool     `json:"enabled"`
	Watching   []string `json:"watching"`
	Count      int      `json:"count"`
	StorageDir string   `json:"storageDir,omitempty"`
}

// CrashEvent is pushed to WebSocket subscribers on newly detected crashes
// ("crash") or when async context enrichment finishes ("crash_updated").
type CrashEvent struct {
	Type  string             `json:"type"`
	Crash AndroidCrashRecord `json:"crash"`
}

var (
	// Supports both `-v year -v usec` ("2026-12-06 19:20:01.123456") and standard
	// threadtime ("12-06 19:20:01.123") logcat headers.
	// Groups: 1=PID, 2=Priority, 3=Tag.
	androidLogcatHeaderRe = regexp.MustCompile(`^(?:\d{4}-)?\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2}\.\d{3,6}\s+(\d+)\s+\d+\s+([VDIWEF])\s+(\S+?)\s*:`)

	androidCrashPatterns = []struct {
		re   *regexp.Regexp
		kind AndroidCrashKind
	}{
		{regexp.MustCompile(`FATAL EXCEPTION`), AndroidCrashKindCrash},
		{regexp.MustCompile(`AndroidRuntime\s*:\s*FATAL`), AndroidCrashKindCrash},
		{regexp.MustCompile(`ANR in [a-zA-Z0-9_.:-]+`), AndroidCrashKindAnr},
		{regexp.MustCompile(`Input dispatching timed out`), AndroidCrashKindAnr},
		{regexp.MustCompile(`Fatal signal \d+ \(SIG[A-Z0-9]+\)`), AndroidCrashKindNative},
		{regexp.MustCompile(`signal \d+ \(SIG(SEGV|ABRT|BUS|ILL|FPE|TRAP)\)`), AndroidCrashKindNative},
		{regexp.MustCompile(`tombstone written to:`), AndroidCrashKindNative},
	}

	androidCrashPackageExtractors = []*regexp.Regexp{
		regexp.MustCompile(`Process:\s*([a-zA-Z0-9_.-]+)`),
		regexp.MustCompile(`ANR in\s+([a-zA-Z0-9_.-]+)`),
		regexp.MustCompile(`>>>\s*([a-zA-Z0-9_.:-]+)\s*<<<`),
		regexp.MustCompile(`\bat\s+([a-zA-Z0-9_.$]+?)\.[A-Z][a-zA-Z0-9_$]*`),
	}

	androidContinuationLineRe = regexp.MustCompile(`(?i)(\bat\s+\S+|Caused by:|Process:|PID:|#\d{2}\s+pc\s+|backtrace:|Reason:|Cmd line:|Build fingerprint:|ABI:)`)

	androidJavaExceptionLineRe = regexp.MustCompile(`^(?:Caused by:\s*)?[a-zA-Z0-9_$.]+(?:Exception|Error|Throwable)(?::.*)?$`)

	errCrashNotFound = errors.New("crash record not found")
)

// crashLogcatSpawnFn launches a lightweight crash-focused logcat process.
// Caller owns wait() to reap the process after stdout closes or kill() runs.
type crashLogcatSpawnFn func(ctx context.Context, serial string) (stdout io.ReadCloser, wait func() error, err error)

// crashContextFetchFn fetches recent logcat context lines for an auto-saved
// crash log file (best-effort; returns "" on error).
type crashContextFetchFn func(ctx context.Context, serial string) string

// crashHardwareSerialFn resolves an adb serial (e.g. ip:port) to its stable
// hardware serial (ro.serialno). Falls back to adb serial if unavailable.
type crashHardwareSerialFn func(serial string) string

const (
	crashWatcherMaxRecords       = 200
	crashWatcherMaxStackBytes    = 200 * 1024
	crashWatcherSettleWindow     = 1500 * time.Millisecond
	crashWatcherMaxBurstDuration = 8 * time.Second
	crashWatcherDedupWindow      = 10 * time.Second
	crashWatcherContextLines     = 200
	crashWatcherContextTimeout   = 3 * time.Second
	crashWatcherMaxRetries       = 5
)

var crashWatcherBackoffs = []time.Duration{
	0,
	1 * time.Second,
	2 * time.Second,
	4 * time.Second,
	8 * time.Second,
	16 * time.Second,
}

type androidCrashDeviceWatcher struct {
	adbSerial string
	cancel    context.CancelFunc
	done      chan struct{}
}

type pendingAndroidCrash struct {
	kind        AndroidCrashKind
	tag         string
	pid         string
	packageName string
	summary     string
	lines       []string
	seenLines   map[string]struct{}
	bytes       int
	startedAt   time.Time
}

// AndroidCrashWatcher runs one ultra-lightweight crash-only `adb logcat`
// stream per online Android device (`-b crash -b main *:E ActivityManager:I
// DEBUG:I libc:F *:S`), automatically persists detected crashes/ANRs/native
// faults to disk under storageDir, and broadcasts CrashRecords to WebSocket
// subscribers without interfering with normal Logcat streaming or recordings.
type AndroidCrashWatcher struct {
	storageDir string
	indexPath  string

	spawn          crashLogcatSpawnFn
	fetchContext   crashContextFetchFn
	resolveHwID    crashHardwareSerialFn
	settleWindow   time.Duration
	maxBurstWindow time.Duration

	mu       sync.Mutex
	enabled  bool
	closed   bool
	watchers map[string]*androidCrashDeviceWatcher
	records  []AndroidCrashRecord
	lastSeen map[string]time.Time // dedup key -> timestamp

	subMu sync.Mutex
	subs  map[chan CrashEvent]struct{}
}

// NewAndroidCrashWatcher creates a watcher backed by storageDir (typically
// ~/.adb-tool/crashes). Loads existing persisted crash records from index.json.
func NewAndroidCrashWatcher(adb *AdbManager, storageDir string) *AndroidCrashWatcher {
	w := &AndroidCrashWatcher{
		storageDir:     storageDir,
		indexPath:      filepath.Join(storageDir, "index.json"),
		enabled:        true,
		watchers:       make(map[string]*androidCrashDeviceWatcher),
		lastSeen:       make(map[string]time.Time),
		subs:           make(map[chan CrashEvent]struct{}),
		settleWindow:   crashWatcherSettleWindow,
		maxBurstWindow: crashWatcherMaxBurstDuration,
	}

	if adb != nil {
		w.spawn = func(ctx context.Context, serial string) (io.ReadCloser, func() error, error) {
			// Lightweight crash-focused filter:
			// - `-T 1` starts at current time so old crashes aren't re-emitted on launch.
			// - `-b crash -b main` captures the dedicated crash ring + main ANR/error lines.
			// - `*:E ActivityManager:I DEBUG:I libc:F *:S` avoids Verbose/Debug flood.
			args := []string{
				"-s", serial,
				"logcat",
				"-v", "threadtime",
				"-v", "year",
				"-v", "usec",
				"-T", "1",
				"-b", "crash",
				"-b", "main",
				"*:E",
				"ActivityManager:I",
				"DEBUG:I",
				"libc:F",
			}
			cmd := exec.CommandContext(ctx, adb.adbPath, args...)
			stdout, err := cmd.StdoutPipe()
			if err != nil {
				return nil, nil, err
			}
			cmd.Stderr = cmd.Stdout
			if err := cmd.Start(); err != nil {
				return nil, nil, err
			}
			return stdout, cmd.Wait, nil
		}
		w.fetchContext = func(ctx context.Context, serial string) string {
			cctx, cancel := context.WithTimeout(ctx, crashWatcherContextTimeout)
			defer cancel()
			out, err := adb.runRawContext(cctx, "-s", serial, "logcat", "-d", "-v", "threadtime", "-t", fmt.Sprintf("%d", crashWatcherContextLines))
			if err != nil {
				return ""
			}
			return strings.TrimSpace(out)
		}
		w.resolveHwID = func(serial string) string {
			cctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			out, err := adb.runRawContext(cctx, "-s", serial, "shell", "getprop", "ro.serialno")
			if err != nil {
				return serial
			}
			hw := strings.TrimSpace(out)
			if hw == "" {
				return serial
			}
			return hw
		}
	}

	_ = os.MkdirAll(storageDir, 0755)
	w.loadIndex()
	return w
}

// Subscribe registers a subscriber for live CrashEvent notifications.
// Returns the read-only channel and an idempotent cancel function.
func (w *AndroidCrashWatcher) Subscribe() (<-chan CrashEvent, func()) {
	ch := make(chan CrashEvent, 64)
	w.subMu.Lock()
	w.subs[ch] = struct{}{}
	w.subMu.Unlock()

	var once sync.Once
	cancel := func() {
		once.Do(func() {
			w.subMu.Lock()
			if _, ok := w.subs[ch]; ok {
				delete(w.subs, ch)
				close(ch)
			}
			w.subMu.Unlock()
		})
	}
	return ch, cancel
}

// broadcast sends event to all active subscribers while holding subMu so
// concurrent unsubscribe/CloseAll can never panic with send-on-closed-channel.
func (w *AndroidCrashWatcher) broadcast(ev CrashEvent) {
	w.subMu.Lock()
	defer w.subMu.Unlock()
	for ch := range w.subs {
		select {
		case ch <- ev:
		default:
			// Slow consumer: crash is already persisted on disk and queryable via REST.
		}
	}
}

// IsEnabled reports whether auto crash watching is currently enabled.
func (w *AndroidCrashWatcher) IsEnabled() bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.enabled
}

// SetEnabled enables or disables automatic crash watching. When disabled, all
// active device watchers are stopped; when re-enabled, callers can pass
// current online serials via SyncDevices or Ensure.
func (w *AndroidCrashWatcher) SetEnabled(enabled bool, onlineSerials []string) {
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return
	}
	w.enabled = enabled
	if !enabled {
		toStop := make([]*androidCrashDeviceWatcher, 0, len(w.watchers))
		for k, dw := range w.watchers {
			toStop = append(toStop, dw)
			delete(w.watchers, k)
		}
		w.mu.Unlock()
		for _, dw := range toStop {
			dw.cancel()
			<-dw.done
		}
		return
	}
	w.mu.Unlock()

	for _, serial := range onlineSerials {
		w.Ensure(serial)
	}
}

// Status returns the current watcher state and active device list.
func (w *AndroidCrashWatcher) Status() CrashWatcherStatus {
	w.mu.Lock()
	defer w.mu.Unlock()
	watching := make([]string, 0, len(w.watchers))
	for serial := range w.watchers {
		watching = append(watching, serial)
	}
	slices.Sort(watching)
	return CrashWatcherStatus{
		Enabled:    w.enabled,
		Watching:   watching,
		Count:      len(w.records),
		StorageDir: w.storageDir,
	}
}

// SyncDevices reconciles active watchers with the current adb track-devices
// snapshot: starts watchers for online Android devices (`state == "device"`)
// and stops watchers for disconnected or offline devices.
func (w *AndroidCrashWatcher) SyncDevices(current []Device) {
	online := make(map[string]struct{}, len(current))
	for _, d := range current {
		if d.State == "device" && d.Serial != "" && !strings.HasPrefix(d.Serial, "ios:") {
			online[d.Serial] = struct{}{}
		}
	}

	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return
	}
	var toStop []*androidCrashDeviceWatcher
	for serial, dw := range w.watchers {
		if _, ok := online[serial]; !ok || !w.enabled {
			toStop = append(toStop, dw)
			delete(w.watchers, serial)
		}
	}
	enabled := w.enabled
	w.mu.Unlock()

	for _, dw := range toStop {
		dw.cancel()
		<-dw.done
	}

	if !enabled {
		return
	}
	for serial := range online {
		w.Ensure(serial)
	}
}

// Ensure starts a crash watcher for serial if enabled and not already running.
func (w *AndroidCrashWatcher) Ensure(serial string) {
	if serial == "" || strings.HasPrefix(serial, "ios:") {
		return
	}
	w.mu.Lock()
	if w.closed || !w.enabled || w.spawn == nil {
		w.mu.Unlock()
		return
	}
	if _, exists := w.watchers[serial]; exists {
		w.mu.Unlock()
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	dw := &androidCrashDeviceWatcher{
		adbSerial: serial,
		cancel:    cancel,
		done:      make(chan struct{}),
	}
	w.watchers[serial] = dw
	w.mu.Unlock()

	go w.runDeviceWatcher(ctx, dw)
}

// Stop terminates the watcher for serial and waits for it to exit.
func (w *AndroidCrashWatcher) Stop(serial string) {
	w.mu.Lock()
	dw, ok := w.watchers[serial]
	if ok {
		delete(w.watchers, serial)
	}
	w.mu.Unlock()

	if ok {
		dw.cancel()
		<-dw.done
	}
}

// CloseAll shuts down all device watchers and closes all subscriber channels.
func (w *AndroidCrashWatcher) CloseAll() {
	w.mu.Lock()
	if w.closed {
		w.mu.Unlock()
		return
	}
	w.closed = true
	toStop := make([]*androidCrashDeviceWatcher, 0, len(w.watchers))
	for k, dw := range w.watchers {
		toStop = append(toStop, dw)
		delete(w.watchers, k)
	}
	w.mu.Unlock()

	for _, dw := range toStop {
		dw.cancel()
		<-dw.done
	}

	w.subMu.Lock()
	for ch := range w.subs {
		delete(w.subs, ch)
		close(ch)
	}
	w.subMu.Unlock()
}

func (w *AndroidCrashWatcher) runDeviceWatcher(ctx context.Context, dw *androidCrashDeviceWatcher) {
	defer close(dw.done)
	defer func() {
		w.mu.Lock()
		if cur, ok := w.watchers[dw.adbSerial]; ok && cur == dw {
			delete(w.watchers, dw.adbSerial)
		}
		w.mu.Unlock()
	}()

	stableSerial := dw.adbSerial
	if w.resolveHwID != nil {
		if resolved := w.resolveHwID(dw.adbSerial); resolved != "" {
			stableSerial = resolved
		}
	}

	retries := 0
	for {
		if ctx.Err() != nil {
			return
		}

		stdout, wait, err := w.spawn(ctx, dw.adbSerial)
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			retries++
			if retries > crashWatcherMaxRetries {
				Log.Add("crash-watcher", fmt.Sprintf("[%s] spawn retry budget exhausted: %v", dw.adbSerial, err), err, 0)
				return
			}
			select {
			case <-time.After(crashWatcherBackoffs[retries]):
			case <-ctx.Done():
				return
			}
			continue
		}

		retries = 0
		w.consumeStream(ctx, dw.adbSerial, stableSerial, stdout)
		_ = stdout.Close()
		if wait != nil {
			// Always reap child process to avoid zombie/handle leaks.
			_ = wait()
		}

		if ctx.Err() != nil {
			return
		}

		retries++
		if retries > crashWatcherMaxRetries {
			Log.Add("crash-watcher", fmt.Sprintf("[%s] stream exited repeatedly, stopping until reconnect", dw.adbSerial), nil, 0)
			return
		}
		select {
		case <-time.After(crashWatcherBackoffs[retries]):
		case <-ctx.Done():
			return
		}
	}
}

func (w *AndroidCrashWatcher) consumeStream(ctx context.Context, adbSerial, stableSerial string, r io.Reader) {
	lineCh := make(chan string, 256)
	go func() {
		defer close(lineCh)
		scanner := bufio.NewScanner(r)
		scanner.Buffer(make([]byte, 64*1024), 1024*1024)
		for scanner.Scan() {
			select {
			case lineCh <- scanner.Text():
			case <-ctx.Done():
				return
			}
		}
	}()

	var (
		pending     *pendingAndroidCrash
		settleTimer *time.Timer
		settleCh    <-chan time.Time
	)

	stopTimer := func() {
		if settleTimer != nil {
			settleTimer.Stop()
			settleTimer = nil
		}
		settleCh = nil
	}

	resetTimer := func() {
		if settleTimer == nil {
			settleTimer = time.NewTimer(w.settleWindow)
			settleCh = settleTimer.C
			return
		}
		if !settleTimer.Stop() {
			select {
			case <-settleTimer.C:
			default:
			}
		}
		settleTimer.Reset(w.settleWindow)
	}

	flush := func() {
		stopTimer()
		if pending == nil {
			return
		}
		p := pending
		pending = nil
		w.emitCrash(ctx, adbSerial, stableSerial, p)
	}

	defer flush()

	for {
		select {
		case <-ctx.Done():
			return
		case <-settleCh:
			flush()
		case line, ok := <-lineCh:
			if !ok {
				return
			}
			line = strings.TrimRight(line, "\r\n")
			if line == "" {
				continue
			}

			pid, _, tag := parseAndroidLogcatHeader(line)

			if pending != nil {
				sameTag := tag != "" && pending.tag != "" && tag == pending.tag
				samePid := pid != "" && pending.pid != "" && pid == pending.pid
				isContinuation := (sameTag && (samePid || pending.pid == "")) ||
					(tag == "" && androidContinuationLineRe.MatchString(line)) ||
					(sameTag && androidContinuationLineRe.MatchString(line))

				if isContinuation && pending.bytes < crashWatcherMaxStackBytes {
					// Android often mirrors AndroidRuntime fatal stacks into both
					// `-b crash` and `-b main` with identical timestamp+PID+text.
					// Skip exact duplicates so the stack trace isn't doubled.
					if _, dup := pending.seenLines[line]; !dup {
						pending.seenLines[line] = struct{}{}
						pending.lines = append(pending.lines, line)
						pending.bytes += len(line) + 1
					}
					if pending.packageName == "" {
						if pkg := extractAndroidCrashPackage(line); pkg != "" {
							pending.packageName = pkg
						}
					}
					if time.Since(pending.startedAt) >= w.maxBurstWindow {
						flush()
					} else {
						resetTimer()
					}
					continue
				}
			}

			kind, matched := matchAndroidCrashLine(line)
			if !matched {
				continue
			}

			if pending != nil {
				flush()
			}

			pending = &pendingAndroidCrash{
				kind:        kind,
				tag:         tag,
				pid:         pid,
				packageName: extractAndroidCrashPackage(line),
				summary:     trimCrashSummary(line),
				lines:       []string{line},
				seenLines:   map[string]struct{}{line: {}},
				bytes:       len(line) + 1,
				startedAt:   time.Now(),
			}
			resetTimer()
		}
	}
}

func (w *AndroidCrashWatcher) emitCrash(ctx context.Context, adbSerial, stableSerial string, p *pendingAndroidCrash) {
	now := time.Now()
	if smart := extractCrashSummary(p.kind, p.lines); smart != "" {
		p.summary = smart
	}
	dedupKey := stableSerial + "|" + string(p.kind) + "|" + p.packageName + "|" + p.summary

	w.mu.Lock()
	if prev, ok := w.lastSeen[dedupKey]; ok && now.Sub(prev) < crashWatcherDedupWindow {
		w.mu.Unlock()
		return
	}
	w.lastSeen[dedupKey] = now
	// Prune stale dedup entries periodically.
	if len(w.lastSeen) > 128 {
		for k, ts := range w.lastSeen {
			if now.Sub(ts) > crashWatcherDedupWindow*2 {
				delete(w.lastSeen, k)
			}
		}
	}
	w.mu.Unlock()

	stack := strings.Join(p.lines, "\n")
	if len(stack) > crashWatcherMaxStackBytes {
		stack = stack[:crashWatcherMaxStackBytes] + "\n... [truncated]"
	}

	id := uuid.NewString()
	fileName := buildCrashLogFileName(now, stableSerial, p.kind, p.packageName, id)
	rec := AndroidCrashRecord{
		ID:         id,
		Serial:     stableSerial,
		AdbSerial:  adbSerial,
		Type:       p.kind,
		Package:    p.packageName,
		Summary:    p.summary,
		StackTrace: stack,
		LogFile:    fileName,
		DetectedAt: now,
	}

	// Write crash stack immediately so the log file exists before notifying clients.
	w.writeCrashLogFile(rec, "")

	w.mu.Lock()
	w.records = append([]AndroidCrashRecord{rec}, w.records...)
	if len(w.records) > crashWatcherMaxRecords {
		evicted := w.records[crashWatcherMaxRecords:]
		w.records = w.records[:crashWatcherMaxRecords]
		for _, old := range evicted {
			if old.LogFile != "" {
				_ = os.Remove(filepath.Join(w.storageDir, filepath.Base(old.LogFile)))
			}
		}
	}
	w.saveIndexLocked()
	w.mu.Unlock()

	Log.Add("crash-watcher", fmt.Sprintf("[%s] detected %s pkg=%s file=%s", stableSerial, rec.Type, rec.Package, rec.LogFile), nil, 0)
	w.broadcast(CrashEvent{Type: "crash", Crash: rec})

	// Best-effort async context capture: enrich the persisted .log file with
	// recent logcat lines without delaying the real-time notification.
	if w.fetchContext != nil && ctx.Err() == nil {
		go func(record AndroidCrashRecord) {
			recentCtx := w.fetchContext(context.Background(), adbSerial)
			if recentCtx == "" {
				return
			}
			// Guard against resurrecting a record that was already deleted/cleared.
			if !w.hasRecord(record.ID) {
				return
			}
			w.writeCrashLogFile(record, recentCtx)
			w.broadcast(CrashEvent{Type: "crash_updated", Crash: record})
		}(rec)
	}
}

func (w *AndroidCrashWatcher) hasRecord(id string) bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	for i := range w.records {
		if w.records[i].ID == id {
			return true
		}
	}
	return false
}

func (w *AndroidCrashWatcher) writeCrashLogFile(rec AndroidCrashRecord, recentContext string) {
	if w.storageDir == "" || rec.LogFile == "" {
		return
	}
	_ = os.MkdirAll(w.storageDir, 0755)
	var b strings.Builder
	b.WriteString("=== ADB Tool Android Crash Report ===\n")
	b.WriteString("ID:          " + rec.ID + "\n")
	b.WriteString("Detected At: " + rec.DetectedAt.Format(time.RFC3339) + "\n")
	b.WriteString("Device:      " + rec.Serial + "\n")
	if rec.AdbSerial != "" && rec.AdbSerial != rec.Serial {
		b.WriteString("ADB Serial:  " + rec.AdbSerial + "\n")
	}
	b.WriteString("Type:        " + string(rec.Type) + "\n")
	if rec.Package != "" {
		b.WriteString("Package:     " + rec.Package + "\n")
	}
	b.WriteString("Summary:     " + rec.Summary + "\n")
	b.WriteString("\n--- Crash Stack Trace ---\n")
	b.WriteString(rec.StackTrace)
	b.WriteString("\n")
	if recentContext != "" {
		b.WriteString("\n--- Recent Logcat Context ---\n")
		b.WriteString(recentContext)
		b.WriteString("\n")
	}

	target := filepath.Join(w.storageDir, filepath.Base(rec.LogFile))
	data := []byte(b.String())
	tmp := target + ".tmp"
	if err := os.WriteFile(tmp, data, 0644); err == nil {
		if err := os.Rename(tmp, target); err != nil {
			_ = os.WriteFile(target, data, 0644)
			_ = os.Remove(tmp)
		}
	}
}

// List returns crash records newest-first. If serialFilter is non-empty,
// matches against either Serial (hardware serial) or AdbSerial.
func (w *AndroidCrashWatcher) List(serialFilter string) []AndroidCrashRecord {
	w.mu.Lock()
	defer w.mu.Unlock()
	if serialFilter == "" {
		out := make([]AndroidCrashRecord, len(w.records))
		copy(out, w.records)
		return out
	}
	out := make([]AndroidCrashRecord, 0)
	for _, r := range w.records {
		if r.Serial == serialFilter || r.AdbSerial == serialFilter {
			out = append(out, r)
		}
	}
	return out
}

// Get returns a single crash record and its full persisted .log content.
func (w *AndroidCrashWatcher) Get(id string) (AndroidCrashRecord, string, error) {
	w.mu.Lock()
	var found *AndroidCrashRecord
	for i := range w.records {
		if w.records[i].ID == id {
			rec := w.records[i]
			found = &rec
			break
		}
	}
	w.mu.Unlock()

	if found == nil {
		return AndroidCrashRecord{}, "", errCrashNotFound
	}

	content := found.StackTrace
	if found.LogFile != "" {
		fullPath := filepath.Join(w.storageDir, filepath.Base(found.LogFile))
		if data, err := os.ReadFile(fullPath); err == nil {
			content = string(data)
		}
	}
	return *found, content, nil
}

// GetLogFilePath returns the validated absolute path and filename for download.
func (w *AndroidCrashWatcher) GetLogFilePath(id string) (string, string, error) {
	w.mu.Lock()
	var fileName string
	for _, r := range w.records {
		if r.ID == id {
			fileName = filepath.Base(r.LogFile)
			break
		}
	}
	w.mu.Unlock()

	if fileName == "" || fileName == "." {
		return "", "", errCrashNotFound
	}
	fullPath := filepath.Join(w.storageDir, fileName)
	if _, err := os.Stat(fullPath); err != nil {
		return "", "", errCrashNotFound
	}
	return fullPath, fileName, nil
}

// Delete removes one crash record and its .log file.
func (w *AndroidCrashWatcher) Delete(id string) error {
	w.mu.Lock()
	defer w.mu.Unlock()
	for i, r := range w.records {
		if r.ID == id {
			if r.LogFile != "" {
				_ = os.Remove(filepath.Join(w.storageDir, filepath.Base(r.LogFile)))
			}
			w.records = append(w.records[:i], w.records[i+1:]...)
			w.saveIndexLocked()
			return nil
		}
	}
	return errCrashNotFound
}

// Clear removes all crash records (or only those matching serialFilter) and
// deletes their .log files. Returns the number of deleted records.
func (w *AndroidCrashWatcher) Clear(serialFilter string) int {
	w.mu.Lock()
	defer w.mu.Unlock()

	kept := make([]AndroidCrashRecord, 0, len(w.records))
	removed := 0
	for _, r := range w.records {
		if serialFilter == "" || r.Serial == serialFilter || r.AdbSerial == serialFilter {
			if r.LogFile != "" {
				_ = os.Remove(filepath.Join(w.storageDir, filepath.Base(r.LogFile)))
			}
			removed++
		} else {
			kept = append(kept, r)
		}
	}
	if removed > 0 {
		w.records = kept
		w.saveIndexLocked()
	}
	return removed
}

func (w *AndroidCrashWatcher) loadIndex() {
	if w.indexPath == "" {
		return
	}
	data, err := os.ReadFile(w.indexPath)
	if err != nil {
		return
	}
	var records []AndroidCrashRecord
	if err := json.Unmarshal(data, &records); err != nil {
		return
	}
	w.mu.Lock()
	w.records = records
	w.mu.Unlock()
}

func (w *AndroidCrashWatcher) saveIndexLocked() {
	if w.indexPath == "" {
		return
	}
	_ = os.MkdirAll(w.storageDir, 0755)
	data, err := json.MarshalIndent(w.records, "", "  ")
	if err != nil {
		return
	}
	tmp := w.indexPath + ".tmp"
	if err := os.WriteFile(tmp, data, 0644); err == nil {
		if err := os.Rename(tmp, w.indexPath); err != nil {
			_ = os.WriteFile(w.indexPath, data, 0644)
			_ = os.Remove(tmp)
		}
	}
}

// --- Parsing helpers ---

func parseAndroidLogcatHeader(line string) (pid string, prio byte, tag string) {
	m := androidLogcatHeaderRe.FindStringSubmatch(line)
	if len(m) < 4 {
		return "", 0, ""
	}
	if len(m[2]) == 1 {
		prio = m[2][0]
	}
	return m[1], prio, m[3]
}

func matchAndroidCrashLine(line string) (AndroidCrashKind, bool) {
	for _, p := range androidCrashPatterns {
		if p.re.MatchString(line) {
			return p.kind, true
		}
	}
	return "", false
}

func extractAndroidCrashPackage(line string) string {
	for _, re := range androidCrashPackageExtractors {
		m := re.FindStringSubmatch(line)
		if len(m) >= 2 {
			return strings.TrimSpace(m[1])
		}
	}
	return ""
}

func stripLogcatHeader(line string) string {
	s := strings.TrimSpace(line)
	if loc := androidLogcatHeaderRe.FindStringIndex(s); loc != nil && loc[1] < len(s) {
		return strings.TrimSpace(s[loc[1]:])
	}
	return s
}

func trimCrashSummary(line string) string {
	s := stripLogcatHeader(line)
	if len(s) > 180 {
		return s[:180] + "..."
	}
	return s
}

// extractCrashSummary picks the most diagnostic one-line summary from a
// multi-line crash block (e.g. `java.lang.NullPointerException: ...` instead of
// generic `FATAL EXCEPTION: main`).
func extractCrashSummary(kind AndroidCrashKind, lines []string) string {
	if len(lines) == 0 {
		return ""
	}
	switch kind {
	case AndroidCrashKindCrash:
		var causedBy string
		for _, raw := range lines {
			msg := stripLogcatHeader(raw)
			if msg == "" {
				continue
			}
			if strings.HasPrefix(msg, "Caused by:") && causedBy == "" {
				causedBy = msg
				continue
			}
			if androidJavaExceptionLineRe.MatchString(msg) {
				return trimCrashSummary(msg)
			}
		}
		if causedBy != "" {
			return trimCrashSummary(causedBy)
		}
	case AndroidCrashKindAnr:
		for _, raw := range lines {
			msg := stripLogcatHeader(raw)
			if strings.HasPrefix(msg, "Reason:") || strings.Contains(msg, "Input dispatching timed out") {
				return trimCrashSummary(msg)
			}
		}
	case AndroidCrashKindNative:
		var fatalSignal string
		for _, raw := range lines {
			msg := stripLogcatHeader(raw)
			if strings.HasPrefix(msg, "Abort message:") {
				return trimCrashSummary(msg)
			}
			if fatalSignal == "" && strings.Contains(msg, "Fatal signal ") {
				fatalSignal = msg
			}
		}
		if fatalSignal != "" {
			return trimCrashSummary(fatalSignal)
		}
	}
	return trimCrashSummary(lines[0])
}

func sanitizeFileToken(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '-' || r == '_' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	out := strings.Trim(b.String(), "._-")
	if len(out) > 40 {
		out = out[:40]
	}
	if out == "" {
		return "unknown"
	}
	return out
}

func buildCrashLogFileName(ts time.Time, serial string, kind AndroidCrashKind, pkg, id string) string {
	shortID := id
	if len(shortID) > 8 {
		shortID = shortID[:8]
	}
	parts := []string{
		ts.Format("20060102_150405"),
		sanitizeFileToken(serial),
		string(kind),
	}
	if pkg != "" {
		parts = append(parts, sanitizeFileToken(pkg))
	}
	parts = append(parts, shortID)
	return strings.Join(parts, "_") + ".log"
}
