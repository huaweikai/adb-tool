//go:build !darwin && !windows

package proxy

import (
	"errors"
	"runtime"
)

func (m *SystemProxyManager) Status(expectedPort int, ca *CA) SystemProxyStatus {
	return SystemProxyStatus{
		Supported: false,
		Host:      "127.0.0.1",
		Port:      expectedPort,
		Platform:  runtime.GOOS,
	}
}

func (m *SystemProxyManager) Enable(host string, port int) error {
	return errors.New("system proxy is only supported on macOS and Windows")
}

func (m *SystemProxyManager) Disable(expectedPort int) error {
	return nil
}

func (m *SystemProxyManager) DetectOriginalProxies(expectedPort int) (extractedSystemUpstreams, []string) {
	return extractedSystemUpstreams{}, nil
}

func installLocalCACertFile(certPath string) error {
	return errors.New("automatic local CA installation is only supported on macOS and Windows")
}

func removeLocalCACert(_ string, _ string) error {
	return errors.New("automatic local CA removal is only supported on macOS and Windows")
}
