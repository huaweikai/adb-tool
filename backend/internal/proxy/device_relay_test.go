package proxy

import (
	"fmt"
	"io"
	"net"
	"testing"
)

func TestDeviceRelayDistinguishesMultipleDevicesAndLocalTraffic(t *testing.T) {
	// Echo server acting as the target proxy listener, capturing the peer RemoteAddr it sees.
	targetLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer targetLn.Close()
	targetPort := targetLn.Addr().(*net.TCPAddr).Port

	seenAddrs := make(chan string, 4)
	go func() {
		for {
			c, err := targetLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				seenAddrs <- conn.RemoteAddr().String()
				buf := make([]byte, 16)
				n, _ := conn.Read(buf)
				_, _ = conn.Write(buf[:n])
			}(c)
		}
	}()

	mgr := NewDeviceRelayManager()
	defer mgr.CloseAll()

	portA, createdA, err := mgr.EnsureRelay("SER_A", "Pixel 8", targetPort)
	if err != nil {
		t.Fatal(err)
	}
	if !createdA {
		t.Fatalf("expected createdA=true on initial relay allocation")
	}
	portB, createdB, err := mgr.EnsureRelay("SER_B", "Xiaomi 14", targetPort)
	if err != nil {
		t.Fatal(err)
	}
	if !createdB {
		t.Fatalf("expected createdB=true on initial relay allocation")
	}
	if portA == portB {
		t.Fatalf("expected distinct relay ports for two devices, got %d", portA)
	}
	// Re-calling EnsureRelay reuses existing port and updates displayName without recreating listener.
	portA2, createdA2, err := mgr.EnsureRelay("SER_A", "Pixel 8 Pro", targetPort)
	if err != nil {
		t.Fatal(err)
	}
	if createdA2 || portA2 != portA {
		t.Fatalf("expected reused relay port %d with created=false, got %d (created=%v)", portA, portA2, createdA2)
	}

	// Send via device A relay
	connA, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", portA))
	if err != nil {
		t.Fatal(err)
	}
	_, _ = connA.Write([]byte("pingA"))
	respA := make([]byte, 5)
	_, _ = io.ReadFull(connA, respA)
	_ = connA.Close()

	addrA := <-seenAddrs
	idA, nameA := ClassifyClientOrigin(addrA, mgr)
	if idA != "usb:SER_A" || nameA != "Pixel 8 Pro" {
		t.Fatalf("expected usb:SER_A / Pixel 8 Pro, got %q / %q", idA, nameA)
	}

	// Send via device B relay
	connB, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", portB))
	if err != nil {
		t.Fatal(err)
	}
	_, _ = connB.Write([]byte("pingB"))
	respB := make([]byte, 5)
	_, _ = io.ReadFull(connB, respB)
	_ = connB.Close()

	addrB := <-seenAddrs
	idB, nameB := ClassifyClientOrigin(addrB, mgr)
	if idB != "usb:SER_B" || nameB != "Xiaomi 14" {
		t.Fatalf("expected usb:SER_B / Xiaomi 14, got %q / %q", idB, nameB)
	}

	// Direct loopback connection (desktop browser) classifies as local
	idLocal, nameLocal := ClassifyClientOrigin("127.0.0.1:59999", mgr)
	if idLocal != "local" || nameLocal != "Local" {
		t.Fatalf("expected local / Local, got %q / %q", idLocal, nameLocal)
	}

	// LAN Wi-Fi device strips ephemeral port
	idWifi, nameWifi := ClassifyClientOrigin("192.168.1.88:54321", mgr)
	if idWifi != "ip:192.168.1.88" || nameWifi != "192.168.1.88" {
		t.Fatalf("expected ip:192.168.1.88 / 192.168.1.88, got %q / %q", idWifi, nameWifi)
	}
}

func TestDeviceRelayUpdateTargetPortAndRelease(t *testing.T) {
	// Start first target listener, then retarget relay to a second listener (simulates proxy restart / port change).
	target1, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer target1.Close()

	target2, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer target2.Close()

	seen2 := make(chan string, 2)
	go func() {
		for {
			c, err := target2.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				seen2 <- conn.RemoteAddr().String()
				_, _ = conn.Write([]byte("ok2"))
			}(c)
		}
	}()

	mgr := NewDeviceRelayManager()
	defer mgr.CloseAll()

	port1 := target1.Addr().(*net.TCPAddr).Port
	port2 := target2.Addr().(*net.TCPAddr).Port

	relayA, _, err := mgr.EnsureRelay("SER_A", "Pixel 8", port1)
	if err != nil {
		t.Fatal(err)
	}
	relayB, _, err := mgr.EnsureRelay("SER_B", "Xiaomi 14", port1)
	if err != nil {
		t.Fatal(err)
	}

	// Retarget relays without closing their listeners
	mgr.UpdateTargetPort(port2)

	connA, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", relayA))
	if err != nil {
		t.Fatal(err)
	}
	resp := make([]byte, 3)
	if _, err := io.ReadFull(connA, resp); err != nil {
		t.Fatalf("expected response from retargeted listener: %v", err)
	}
	_ = connA.Close()
	if string(resp) != "ok2" {
		t.Fatalf("expected ok2, got %q", string(resp))
	}

	addrA := <-seen2
	idA, nameA := ClassifyClientOrigin(addrA, mgr)
	if idA != "usb:SER_A" || nameA != "Pixel 8" {
		t.Fatalf("expected usb:SER_A / Pixel 8 after retarget, got %q / %q", idA, nameA)
	}

	// Releasing device A closes only A's relay, leaving B intact.
	mgr.Release("SER_A")
	if _, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", relayA)); err == nil {
		t.Fatalf("expected released relay A to refuse connections")
	}

	connB, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", relayB))
	if err != nil {
		t.Fatalf("expected relay B to remain active after releasing A: %v", err)
	}
	respB := make([]byte, 3)
	if _, err := io.ReadFull(connB, respB); err != nil {
		t.Fatalf("expected response from relay B: %v", err)
	}
	_ = connB.Close()
}
