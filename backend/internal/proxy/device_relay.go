package proxy

import (
	"fmt"
	"io"
	"net"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// DeviceOrigin identifies the source device that initiated a proxied connection.
type DeviceOrigin struct {
	ID   string
	Name string
}

type connOriginEntry struct {
	origin DeviceOrigin
	seq    uint64
}

type deviceRelayEntry struct {
	serial     string
	name       string
	targetPort atomic.Int32
	relayPort  int
	ln         net.Listener
}

// DeviceRelayManager creates lightweight per-device local TCP listeners so that
// multiple USB Android devices (each using `adb reverse tcp:<proxyPort> tcp:<relayPort>`)
// can be distinguished accurately from each other and from local desktop browser traffic.
type DeviceRelayManager struct {
	mu          sync.RWMutex
	relays      map[string]*deviceRelayEntry // serial -> entry
	connOrigins map[string]connOriginEntry   // upstream localAddr ("127.0.0.1:ephemeral") -> origin
	connSeq     uint64
}

func NewDeviceRelayManager() *DeviceRelayManager {
	return &DeviceRelayManager{
		relays:      make(map[string]*deviceRelayEntry),
		connOrigins: make(map[string]connOriginEntry),
	}
}

// EnsureRelay returns an existing or newly created loopback relay port dedicated to [serial].
// The boolean indicates whether a new relay listener was allocated by this call.
func (m *DeviceRelayManager) EnsureRelay(serial, displayName string, targetPort int) (int, bool, error) {
	serial = strings.TrimSpace(serial)
	if serial == "" || targetPort <= 0 {
		return 0, false, fmt.Errorf("serial and valid targetPort required")
	}
	name := strings.TrimSpace(displayName)
	if name == "" {
		name = serial
	}

	m.mu.Lock()
	if existing, ok := m.relays[serial]; ok {
		existing.name = name
		existing.targetPort.Store(int32(targetPort))
		port := existing.relayPort
		m.mu.Unlock()
		return port, false, nil
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		m.mu.Unlock()
		return 0, false, fmt.Errorf("allocate relay port for %s: %w", serial, err)
	}
	relayPort := ln.Addr().(*net.TCPAddr).Port
	entry := &deviceRelayEntry{
		serial:    serial,
		name:      name,
		relayPort: relayPort,
		ln:        ln,
	}
	entry.targetPort.Store(int32(targetPort))
	m.relays[serial] = entry
	m.mu.Unlock()

	go m.serveRelay(entry)
	return relayPort, true, nil
}

// UpdateTargetPort retargets all active device relays to [targetPort] without closing
// their loopback listeners, so existing `adb reverse` tunnels survive proxy restarts and CA switches.
func (m *DeviceRelayManager) UpdateTargetPort(targetPort int) {
	if m == nil || targetPort <= 0 {
		return
	}
	m.mu.RLock()
	for _, entry := range m.relays {
		entry.targetPort.Store(int32(targetPort))
	}
	m.mu.RUnlock()
}

func (m *DeviceRelayManager) serveRelay(entry *deviceRelayEntry) {
	for {
		clientConn, err := entry.ln.Accept()
		if err != nil {
			return
		}
		targetPort := int(entry.targetPort.Load())
		targetAddr := fmt.Sprintf("127.0.0.1:%d", targetPort)
		go m.pipeConn(entry, clientConn, targetAddr)
	}
}

func (m *DeviceRelayManager) pipeConn(entry *deviceRelayEntry, clientConn net.Conn, targetAddr string) {
	defer clientConn.Close()

	upstream, err := net.DialTimeout("tcp", targetAddr, 5*time.Second)
	if err != nil {
		return
	}
	defer upstream.Close()

	localKey := upstream.LocalAddr().String()
	m.mu.Lock()
	m.connSeq++
	seq := m.connSeq
	originName := entry.name
	m.connOrigins[localKey] = connOriginEntry{
		origin: DeviceOrigin{
			ID:   "usb:" + entry.serial,
			Name: originName,
		},
		seq: seq,
	}
	m.mu.Unlock()

	// Keep the origin mapping briefly after socket close so mitmproxy's Response
	// callback (flowToSession) can still resolve the device even on fast close.
	// Guard deletion with seq so ephemeral port reuse cannot erase a newer connection.
	defer time.AfterFunc(2*time.Second, func() {
		m.mu.Lock()
		if cur, ok := m.connOrigins[localKey]; ok && cur.seq == seq {
			delete(m.connOrigins, localKey)
		}
		m.mu.Unlock()
	})

	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(upstream, clientConn)
		if tc, ok := upstream.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(clientConn, upstream)
		if tc, ok := clientConn.(*net.TCPConn); ok {
			_ = tc.CloseWrite()
		}
		done <- struct{}{}
	}()
	<-done
	<-done
}

// LookupOrigin resolves a mitmproxy client remote address back to its USB device origin.
func (m *DeviceRelayManager) LookupOrigin(remoteAddr string) (DeviceOrigin, bool) {
	if m == nil || remoteAddr == "" {
		return DeviceOrigin{}, false
	}
	m.mu.RLock()
	entry, ok := m.connOrigins[remoteAddr]
	m.mu.RUnlock()
	return entry.origin, ok
}

// Release closes the dedicated relay listener for a single device serial.
func (m *DeviceRelayManager) Release(serial string) {
	if m == nil {
		return
	}
	serial = strings.TrimSpace(serial)
	m.mu.Lock()
	if entry, ok := m.relays[serial]; ok {
		_ = entry.ln.Close()
		delete(m.relays, serial)
	}
	m.mu.Unlock()
}

// CloseAll shuts down all active device relays.
func (m *DeviceRelayManager) CloseAll() {
	if m == nil {
		return
	}
	m.mu.Lock()
	for serial, entry := range m.relays {
		_ = entry.ln.Close()
		delete(m.relays, serial)
	}
	m.mu.Unlock()
}

// ClassifyClientOrigin derives a stable ClientID (without ephemeral TCP port) and
// human-readable ClientName for a captured proxy session.
func ClassifyClientOrigin(remoteAddr string, relayMgr *DeviceRelayManager) (clientID, clientName string) {
	addr := strings.TrimSpace(remoteAddr)
	if addr == "" {
		return "", ""
	}
	if origin, ok := relayMgr.LookupOrigin(addr); ok {
		return origin.ID, origin.Name
	}

	host := addr
	if h, _, err := net.SplitHostPort(addr); err == nil {
		host = h
	}
	host = strings.Trim(strings.TrimSpace(host), "[]")
	if host == "" {
		return "", ""
	}

	lower := strings.ToLower(host)
	if lower == "127.0.0.1" || lower == "::1" || lower == "localhost" {
		return "local", "Local"
	}
	return "ip:" + host, host
}
