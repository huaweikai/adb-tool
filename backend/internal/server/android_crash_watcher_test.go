package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestAndroidCrashWatcherDetectsAndPersistsYearUsecFatalException(t *testing.T) {
	dir := t.TempDir()
	w := NewAndroidCrashWatcher(nil, dir)
	w.settleWindow = 40 * time.Millisecond
	w.maxBurstWindow = 500 * time.Millisecond
	w.resolveHwID = func(serial string) string { return "HW-PIXEL-1" }
	w.fetchContext = func(ctx context.Context, serial string) string {
		return "2026-12-06 19:20:00.100000  1234  1234 I ActivityTaskManager: START u0 {cmp=com.example.app/.MainActivity}"
	}

	pr, pw := io.Pipe()
	var waited sync.WaitGroup
	waited.Add(1)
	w.spawn = func(ctx context.Context, serial string) (io.ReadCloser, func() error, error) {
		return pr, func() error {
			waited.Done()
			return nil
		}, nil
	}

	events, cancelSub := w.Subscribe()
	defer cancelSub()
	defer w.CloseAll()

	w.Ensure("192.168.1.50:5555")

	// Feed a realistic `-v year -v usec` FATAL EXCEPTION burst, including
	// mirrored duplicate lines (as Android emits when reading `-b crash -b main`).
	lines := []string{
		"2026-12-06 19:20:01.123456  4321  4321 E AndroidRuntime: FATAL EXCEPTION: main",
		"2026-12-06 19:20:01.123500  4321  4321 E AndroidRuntime: Process: com.example.app, PID: 4321",
		"2026-12-06 19:20:01.123550  4321  4321 E AndroidRuntime: java.lang.NullPointerException: boom",
		"2026-12-06 19:20:01.123600  4321  4321 E AndroidRuntime: \tat com.example.app.MainActivity.onCreate(MainActivity.java:42)",
		// Exact duplicate line mirrored from another logcat ring buffer.
		"2026-12-06 19:20:01.123600  4321  4321 E AndroidRuntime: \tat com.example.app.MainActivity.onCreate(MainActivity.java:42)",
	}
	for _, l := range lines {
		_, _ = io.WriteString(pw, l+"\n")
	}

	select {
	case msg := <-events:
		ev := msg.Crash
		if msg.Type != "crash" {
			t.Fatalf("expected event type crash, got %q", msg.Type)
		}
		if ev.Type != AndroidCrashKindCrash {
			t.Fatalf("expected kind crash, got %q", ev.Type)
		}
		if ev.Serial != "HW-PIXEL-1" {
			t.Fatalf("expected stable hardware serial HW-PIXEL-1, got %q", ev.Serial)
		}
		if ev.AdbSerial != "192.168.1.50:5555" {
			t.Fatalf("expected adbSerial 192.168.1.50:5555, got %q", ev.AdbSerial)
		}
		if ev.Package != "com.example.app" {
			t.Fatalf("expected package com.example.app, got %q", ev.Package)
		}
		if ev.Summary != "java.lang.NullPointerException: boom" {
			t.Fatalf("expected smart exception summary, got %q", ev.Summary)
		}
		if strings.Count(ev.StackTrace, "MainActivity.java:42") != 1 {
			t.Fatalf("expected duplicate stack line to be deduplicated, got:\n%s", ev.StackTrace)
		}
		if ev.LogFile == "" {
			t.Fatalf("expected persisted log filename")
		}
		// Expect async crash_updated event once context enrichment completes.
		select {
		case upd := <-events:
			if upd.Type != "crash_updated" || upd.Crash.ID != ev.ID {
				t.Fatalf("expected crash_updated for %s, got %+v", ev.ID, upd)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for crash_updated event")
		}
		_, content, err := w.Get(ev.ID)
		if err != nil {
			t.Fatalf("Get failed: %v", err)
		}
		if !strings.Contains(content, "MainActivity.java:42") || !strings.Contains(content, "ActivityTaskManager") {
			t.Fatalf("persisted log file missing stack or context:\n%s", content)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for crash event")
	}

	// Verify reload from disk index.json.
	reloaded := NewAndroidCrashWatcher(nil, dir)
	list := reloaded.List("HW-PIXEL-1")
	if len(list) != 1 || list[0].Package != "com.example.app" {
		t.Fatalf("expected 1 reloaded crash for HW-PIXEL-1, got %+v", list)
	}

	_ = pw.Close()
	w.CloseAll()
	waited.Wait()
}

func TestAndroidCrashWatcherDetectsANRAndNativeCrash(t *testing.T) {
	dir := t.TempDir()
	w := NewAndroidCrashWatcher(nil, dir)
	w.settleWindow = 30 * time.Millisecond
	w.maxBurstWindow = 500 * time.Millisecond

	pr, pw := io.Pipe()
	w.spawn = func(ctx context.Context, serial string) (io.ReadCloser, func() error, error) {
		return pr, func() error { return nil }, nil
	}

	events, cancel := w.Subscribe()
	defer cancel()
	defer w.CloseAll()

	w.Ensure("emulator-5554")

	// 1) Standard threadtime (no year, 3-digit ms) ANR.
	_, _ = io.WriteString(pw, "12-06 19:21:00.123  1000  1050 E ActivityManager: ANR in com.demo.player (com.demo.player/.MainActivity)\n")
	_, _ = io.WriteString(pw, "12-06 19:21:00.124  1000  1050 E ActivityManager: Reason: Input dispatching timed out\n")

	select {
	case msg := <-events:
		ev := msg.Crash
		if ev.Type != AndroidCrashKindAnr {
			t.Fatalf("expected kind anr, got %q", ev.Type)
		}
		if ev.Package != "com.demo.player" {
			t.Fatalf("expected package com.demo.player, got %q", ev.Package)
		}
		if ev.Summary != "Reason: Input dispatching timed out" {
			t.Fatalf("expected smart ANR reason summary, got %q", ev.Summary)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for ANR event")
	}

	// 2) Native SIGSEGV crash.
	_, _ = io.WriteString(pw, "2026-12-06 19:21:05.000100  9999  9999 F DEBUG   : Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR)\n")
	_, _ = io.WriteString(pw, "2026-12-06 19:21:05.000200  9999  9999 F DEBUG   : >>> com.demo.nativeapp <<<\n")
	_, _ = io.WriteString(pw, "2026-12-06 19:21:05.000300  9999  9999 F DEBUG   : backtrace:\n")
	_, _ = io.WriteString(pw, "2026-12-06 19:21:05.000400  9999  9999 F DEBUG   :       #00 pc 0000000000012340  /data/app/libfoo.so\n")

	select {
	case msg := <-events:
		ev := msg.Crash
		if ev.Type != AndroidCrashKindNative {
			t.Fatalf("expected kind native, got %q", ev.Type)
		}
		if ev.Package != "com.demo.nativeapp" {
			t.Fatalf("expected package com.demo.nativeapp, got %q", ev.Package)
		}
		if !strings.Contains(ev.StackTrace, "#00 pc 0000000000012340") {
			t.Fatalf("expected native backtrace line, got:\n%s", ev.StackTrace)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for native crash event")
	}

	_ = pw.Close()
}

func TestAndroidCrashWatcherConcurrentUnsubscribeDoesNotPanic(t *testing.T) {
	w := NewAndroidCrashWatcher(nil, t.TempDir())
	defer w.CloseAll()

	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, cancel := w.Subscribe()
			time.Sleep(time.Millisecond)
			cancel()
			cancel() // idempotent
		}()
	}
	for i := 0; i < 50; i++ {
		w.broadcast(CrashEvent{
			Type:  "crash",
			Crash: AndroidCrashRecord{ID: "id", Serial: "s1", Type: AndroidCrashKindCrash},
		})
	}
	wg.Wait()
}

func TestAndroidCrashHTTPHandlers(t *testing.T) {
	dir := t.TempDir()
	w := NewAndroidCrashWatcher(nil, dir)
	defer w.CloseAll()

	// Seed one record directly.
	w.emitCrash(context.Background(), "adb-1", "hw-1", &pendingAndroidCrash{
		kind:        AndroidCrashKindCrash,
		packageName: "com.test.app",
		summary:     "FATAL EXCEPTION: main",
		lines:       []string{"FATAL EXCEPTION: main", "java.lang.IllegalStateException"},
		startedAt:   time.Now(),
	})

	srv := &Server{crashWatcher: w}

	// 1) List filtered by hardware serial.
	rec := httptest.NewRecorder()
	srv.handleAndroidCrashesList(rec, httptest.NewRequest(http.MethodGet, "/api/android/crashes?serial=hw-1", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("list status=%d body=%s", rec.Code, rec.Body.String())
	}
	var listResp struct {
		OK   bool `json:"ok"`
		Data struct {
			Crashes []AndroidCrashRecord `json:"crashes"`
			Enabled bool                 `json:"enabled"`
		} `json:"data"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &listResp); err != nil {
		t.Fatalf("decode list: %v", err)
	}
	if !listResp.OK || len(listResp.Data.Crashes) != 1 {
		t.Fatalf("expected 1 crash, got %+v", listResp)
	}
	crashID := listResp.Data.Crashes[0].ID

	// 2) Detail endpoint.
	rec = httptest.NewRecorder()
	srv.handleAndroidCrashDetail(rec, httptest.NewRequest(http.MethodGet, "/api/android/crash?id="+crashID, nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "IllegalStateException") {
		t.Fatalf("detail failed: status=%d body=%s", rec.Code, rec.Body.String())
	}

	// 3) Download endpoint.
	rec = httptest.NewRecorder()
	srv.handleAndroidCrashDownload(rec, httptest.NewRequest(http.MethodGet, "/api/android/crash/download?id="+crashID, nil))
	if rec.Code != http.StatusOK || !strings.Contains(rec.Header().Get("Content-Disposition"), ".log") {
		t.Fatalf("download failed: status=%d headers=%v", rec.Code, rec.Header())
	}

	// 4) Toggle off.
	rec = httptest.NewRecorder()
	srv.handleAndroidCrashWatcherToggle(rec, httptest.NewRequest(http.MethodPost, "/api/android/crash-watcher/toggle", bytes.NewBufferString(`{"enabled":false}`)))
	if rec.Code != http.StatusOK || w.IsEnabled() {
		t.Fatalf("toggle failed: status=%d enabled=%v", rec.Code, w.IsEnabled())
	}

	// 5) Delete record & verify file removed.
	logFile := filepath.Join(dir, listResp.Data.Crashes[0].LogFile)
	rec = httptest.NewRecorder()
	srv.handleAndroidCrashDelete(rec, httptest.NewRequest(http.MethodDelete, "/api/android/crash?id="+crashID, nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("delete failed: status=%d body=%s", rec.Code, rec.Body.String())
	}
	if _, err := os.Stat(logFile); !os.IsNotExist(err) {
		t.Fatalf("expected log file %s to be deleted", logFile)
	}
}
