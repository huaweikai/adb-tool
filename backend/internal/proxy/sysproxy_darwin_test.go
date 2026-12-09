//go:build darwin

package proxy

import "testing"

func TestDarwinRouteAndNetworksetupParsers(t *testing.T) {
	routeOut := `
   route to: default
destination: default
       mask: default
    gateway: 192.168.68.1
  interface: en0
      flags: <UP,GATEWAY,DONE>
`
	if got := parseDefaultRouteInterface(routeOut); got != "en0" {
		t.Fatalf("expected en0, got %q", got)
	}

	orderOut := `
An asterisk (*) denotes that a network service is disabled.
(1) Ethernet
(Hardware Port: Ethernet, Device: en0)

(2) Thunderbolt Bridge
(Hardware Port: Thunderbolt Bridge, Device: bridge0)

(3) Wi-Fi
(Hardware Port: Wi-Fi, Device: en1)

(*) Disabled USB
(Hardware Port: USB LAN, Device: en9)
`
	if got := parseNetworkServiceForDevice(orderOut, "en0"); got != "Ethernet" {
		t.Fatalf("expected Ethernet for en0, got %q", got)
	}
	if got := parseNetworkServiceForDevice(orderOut, "en1"); got != "Wi-Fi" {
		t.Fatalf("expected Wi-Fi for en1, got %q", got)
	}
	if got := parseNetworkServiceForDevice(orderOut, "en9"); got != "" {
		t.Fatalf("expected empty for disabled service en9, got %q", got)
	}

	proxyOut := `
Enabled: Yes
Server: 127.0.0.1
Port: 8899
Authenticated Proxy Enabled: 0
`
	enabled, host, port := parseNetworksetupProxyOutput(proxyOut)
	if !enabled || host != "127.0.0.1" || port != 8899 {
		t.Fatalf("unexpected parsed proxy output: enabled=%v host=%q port=%d", enabled, host, port)
	}
}
