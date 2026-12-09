package proxy

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
)

// PassthroughStore manages host patterns that bypass HTTPS MITM decryption
// (useful for SSL-pinned domains like payment/login SDKs).
type PassthroughStore struct {
	mu       sync.RWMutex
	hosts    []string
	filePath string
}

// NewPassthroughStore creates or loads a passthrough host list in storageDir.
func NewPassthroughStore(storageDir string) *PassthroughStore {
	store := &PassthroughStore{
		filePath: filepath.Join(storageDir, "passthrough.json"),
		hosts:    make([]string, 0),
	}
	_ = store.load()
	return store
}

// NormalizePassthroughPattern cleans user input into a lowercase hostname or wildcard pattern.
func NormalizePassthroughPattern(raw string) string {
	s := strings.TrimSpace(strings.ToLower(raw))
	if s == "" {
		return ""
	}
	for _, prefix := range []string{"https://", "http://", "tunnel://"} {
		s = strings.TrimPrefix(s, prefix)
	}
	if slash := strings.IndexByte(s, '/'); slash >= 0 {
		s = s[:slash]
	}
	if host, _, err := net.SplitHostPort(s); err == nil {
		s = host
	} else if !strings.HasPrefix(s, "[") {
		if colon := strings.LastIndexByte(s, ':'); colon > 0 {
			// Only strip port when the suffix looks numeric
			portPart := s[colon+1:]
			isNumeric := len(portPart) > 0
			for i := 0; i < len(portPart); i++ {
				if portPart[i] < '0' || portPart[i] > '9' {
					isNumeric = false
					break
				}
			}
			if isNumeric {
				s = s[:colon]
			}
		}
	}
	s = strings.Trim(s, "[]")
	return strings.TrimSpace(s)
}

func (s *PassthroughStore) load() error {
	data, err := os.ReadFile(s.filePath)
	if err != nil {
		return err
	}
	var raw []string
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	s.hosts = dedupeAndSortPatterns(raw)
	return nil
}

func (s *PassthroughStore) saveLocked() error {
	if s.filePath == "" {
		return nil
	}
	data, err := json.MarshalIndent(s.hosts, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(s.filePath, data, 0644)
}

func dedupeAndSortPatterns(items []string) []string {
	seen := make(map[string]struct{}, len(items))
	res := make([]string, 0, len(items))
	for _, item := range items {
		norm := NormalizePassthroughPattern(item)
		if norm == "" {
			continue
		}
		if _, ok := seen[norm]; ok {
			continue
		}
		seen[norm] = struct{}{}
		res = append(res, norm)
	}
	sort.Strings(res)
	return res
}

// GetAll returns a sorted copy of all configured passthrough patterns.
func (s *PassthroughStore) GetAll() []string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	res := make([]string, len(s.hosts))
	copy(res, s.hosts)
	return res
}

// Add inserts a single host pattern and persists the updated list.
func (s *PassthroughStore) Add(pattern string) []string {
	norm := NormalizePassthroughPattern(pattern)
	s.mu.Lock()
	defer s.mu.Unlock()
	if norm != "" {
		s.hosts = dedupeAndSortPatterns(append(s.hosts, norm))
		_ = s.saveLocked()
	}
	res := make([]string, len(s.hosts))
	copy(res, s.hosts)
	return res
}

// Remove deletes a single host pattern and persists the updated list.
func (s *PassthroughStore) Remove(pattern string) []string {
	norm := NormalizePassthroughPattern(pattern)
	s.mu.Lock()
	defer s.mu.Unlock()
	if norm != "" {
		next := make([]string, 0, len(s.hosts))
		for _, h := range s.hosts {
			if h != norm {
				next = append(next, h)
			}
		}
		s.hosts = next
		_ = s.saveLocked()
	}
	res := make([]string, len(s.hosts))
	copy(res, s.hosts)
	return res
}

// SetAll replaces the entire passthrough list and persists it.
func (s *PassthroughStore) SetAll(patterns []string) []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.hosts = dedupeAndSortPatterns(patterns)
	_ = s.saveLocked()
	res := make([]string, len(s.hosts))
	copy(res, s.hosts)
	return res
}

// ShouldPassthrough reports whether the target host matches any configured passthrough pattern.
func (s *PassthroughStore) ShouldPassthrough(host string) bool {
	target := NormalizePassthroughPattern(host)
	if target == "" {
		return false
	}

	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, pattern := range s.hosts {
		if matchPassthroughPattern(pattern, target) {
			return true
		}
	}
	return false
}

func matchPassthroughPattern(pattern, host string) bool {
	if pattern == "" || host == "" {
		return false
	}
	if pattern == "*" {
		return true
	}
	if strings.HasPrefix(pattern, "*.") {
		suffix := pattern[2:]
		if suffix == "" {
			return false
		}
		return host == suffix || strings.HasSuffix(host, "."+suffix)
	}
	return host == pattern
}
