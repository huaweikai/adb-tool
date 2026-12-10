package proxy

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
)

// PassthroughStore manages which HTTPS hosts the proxy decrypts.
type PassthroughStore struct {
	mu       sync.RWMutex
	config   passthroughConfig
	filePath string
}

type passthroughConfig struct {
	Hosts                   []string `json:"hosts"`
	DecryptHosts            []string `json:"decryptHosts"`
	DecryptSelected         bool     `json:"decryptSelected"`
	VerifyTargetCertificate bool     `json:"verifyTargetCertificate"`
}

func (c *passthroughConfig) activeHosts() *[]string {
	if c.DecryptSelected {
		return &c.DecryptHosts
	}
	return &c.Hosts
}

// PassthroughSettings is the active mode and its domain rules.
type PassthroughSettings struct {
	Hosts                   []string `json:"hosts"`
	DecryptSelected         bool     `json:"decryptSelected"`
	VerifyTargetCertificate bool     `json:"verifyTargetCertificate"`
}

func (c *passthroughConfig) settings() PassthroughSettings {
	return PassthroughSettings{
		Hosts:                   append([]string{}, (*c.activeHosts())...),
		DecryptSelected:         c.DecryptSelected,
		VerifyTargetCertificate: c.VerifyTargetCertificate,
	}
}

// NewPassthroughStore creates or loads the HTTPS decryption rules in storageDir.
func NewPassthroughStore(storageDir string) *PassthroughStore {
	store := &PassthroughStore{
		filePath: filepath.Join(storageDir, "passthrough.json"),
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
	} else if !strings.HasPrefix(s, "[") && net.ParseIP(s) == nil {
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
	var config passthroughConfig
	if err := json.Unmarshal(data, &config); err != nil {
		// Older versions stored only the list of hosts to pass through.
		if err := json.Unmarshal(data, &config.Hosts); err != nil {
			return err
		}
	}
	config.Hosts = dedupeAndSortPatterns(config.Hosts)
	config.DecryptHosts = dedupeAndSortPatterns(config.DecryptHosts)
	s.config = config
	return nil
}

func (s *PassthroughStore) saveLocked(next passthroughConfig) (PassthroughSettings, error) {
	data, err := json.MarshalIndent(next, "", "  ")
	if err != nil {
		return PassthroughSettings{}, err
	}
	if err := writeFileAtomic(s.filePath, data, 0600); err != nil {
		return PassthroughSettings{}, err
	}
	s.config = next
	return s.config.settings(), nil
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

// Settings returns a snapshot of the active mode and its rules.
func (s *PassthroughStore) Settings() PassthroughSettings {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.config.settings()
}

// SetDecryptSelected switches modes while preserving each mode's list.
func (s *PassthroughStore) SetDecryptSelected(enabled bool) (PassthroughSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := s.config
	next.DecryptSelected = enabled
	return s.saveLocked(next)
}

// VerifyTargetCertificate reports the saved target certificate policy.
func (s *PassthroughStore) VerifyTargetCertificate() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.config.VerifyTargetCertificate
}

func (s *PassthroughStore) setVerifyTargetCertificate(enabled bool) (PassthroughSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := s.config
	next.VerifyTargetCertificate = enabled
	return s.saveLocked(next)
}

// Add merges host patterns into the active list in one update.
func (s *PassthroughStore) Add(patterns ...string) (PassthroughSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := s.config
	hosts := next.activeHosts()
	*hosts = dedupeAndSortPatterns(append(slices.Clone(*hosts), patterns...))
	return s.saveLocked(next)
}

// Remove deletes a single host pattern from the active list.
func (s *PassthroughStore) Remove(pattern string) (PassthroughSettings, error) {
	norm := NormalizePassthroughPattern(pattern)
	s.mu.Lock()
	defer s.mu.Unlock()
	next := s.config
	hosts := next.activeHosts()
	*hosts = slices.DeleteFunc(slices.Clone(*hosts), func(host string) bool { return host == norm })
	return s.saveLocked(next)
}

// SetAll replaces the active list.
func (s *PassthroughStore) SetAll(patterns []string) (PassthroughSettings, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	next := s.config
	*next.activeHosts() = dedupeAndSortPatterns(patterns)
	return s.saveLocked(next)
}

// ShouldPassthrough reports whether the target host should skip HTTPS decryption.
func (s *PassthroughStore) ShouldPassthrough(host string) bool {
	target := NormalizePassthroughPattern(host)
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, pattern := range *s.config.activeHosts() {
		if matchPassthroughPattern(pattern, target) {
			return !s.config.DecryptSelected
		}
	}
	return s.config.DecryptSelected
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
