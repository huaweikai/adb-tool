package proxy

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// MockRule represents a user-configured rule to mock or rewrite HTTP/HTTPS responses.
type MockRule struct {
	ID          string            `json:"id"`
	Name        string            `json:"name"`
	Enabled     bool              `json:"enabled"`
	Method      string            `json:"method"`      // "GET", "POST", etc. (empty string means any)
	URLPattern  string            `json:"urlPattern"`  // Substring or regex pattern
	IsRegex     bool              `json:"isRegex"`     // True if urlPattern is regex
	Action      string            `json:"action"`                // "mock", "json_patch", "rewrite", or "fault"
	MockStatus  int               `json:"mockStatus"`            // HTTP status code for "mock" (e.g. 200, 403, 500)
	MockHeaders map[string]string `json:"mockHeaders"`           // e.g. {"Content-Type": "application/json"}
	MockBody    string            `json:"mockBody"`              // Custom response body content
	FindText    string            `json:"findText"`              // For "rewrite": substring to find
	ReplaceText string            `json:"replaceText"`           // For "rewrite": replacement string
	NewStatus   int               `json:"newStatus"`             // For "rewrite" / "json_patch": optional new status code (0 to keep original)
	JSONPatches []JSONPatchOp     `json:"jsonPatches,omitempty"` // For "json_patch": list of field-level JSONPath modifications
	DelayMs     int               `json:"delayMs,omitempty"`     // Optional artificial latency in ms (0..120000)
	FaultType   string            `json:"faultType,omitempty"`   // For "fault": "delay", "timeout", or "drop"
	CreatedAt   int64             `json:"createdAt"`
	UpdatedAt   int64             `json:"updatedAt"`

	// compiled regex cache
	compiledRegex *regexp.Regexp
}

// RuleStore manages mock and rewrite rules with thread safety and disk persistence.
type RuleStore struct {
	mu       sync.RWMutex
	rules    []*MockRule
	filePath string
}

// NewRuleStore creates or loads a rule store from the given directory.
func NewRuleStore(storageDir string) *RuleStore {
	store := &RuleStore{
		filePath: filepath.Join(storageDir, "mock_rules.json"),
		rules:    make([]*MockRule, 0),
	}
	_ = store.load()
	return store
}

func (s *RuleStore) load() error {
	data, err := os.ReadFile(s.filePath)
	if err != nil {
		return err
	}
	var rules []*MockRule
	if err := json.Unmarshal(data, &rules); err != nil {
		return err
	}
	for _, r := range rules {
		if r.IsRegex && r.URLPattern != "" {
			if re, err := regexp.Compile(r.URLPattern); err == nil {
				r.compiledRegex = re
			}
		}
	}
	s.rules = rules
	return nil
}

func (s *RuleStore) save() error {
	data, err := json.MarshalIndent(s.rules, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(s.filePath, data, 0644)
}

// GetAll returns a copy of all configured rules.
func (s *RuleStore) GetAll() []*MockRule {
	s.mu.RLock()
	defer s.mu.RUnlock()
	res := make([]*MockRule, len(s.rules))
	copy(res, s.rules)
	return res
}

// Save adds or updates a rule.
func (s *RuleStore) Save(rule *MockRule) *MockRule {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UnixMilli()
	if rule.ID == "" {
		rule.ID = "rule_" + time.Now().Format("20060102150405") + "_" + randomString(6)
		rule.CreatedAt = now
	}
	rule.UpdatedAt = now

	rule.compiledRegex = nil
	if rule.IsRegex && rule.URLPattern != "" {
		if re, err := regexp.Compile(rule.URLPattern); err == nil {
			rule.compiledRegex = re
		}
	}

	found := false
	for i, r := range s.rules {
		if r.ID == rule.ID {
			s.rules[i] = rule
			found = true
			break
		}
	}
	if !found {
		s.rules = append(s.rules, rule)
	}
	_ = s.save()
	return rule
}

// Delete removes a rule by ID.
func (s *RuleStore) Delete(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()

	idx := -1
	for i, r := range s.rules {
		if r.ID == id {
			idx = i
			break
		}
	}
	if idx == -1 {
		return false
	}
	s.rules = append(s.rules[:idx], s.rules[idx+1:]...)
	_ = s.save()
	return true
}

// Import batch-inserts or updates rules (merging by ID unless replace is true).
func (s *RuleStore) Import(incoming []*MockRule, replace bool) []*MockRule {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UnixMilli()
	if replace {
		s.rules = make([]*MockRule, 0, len(incoming))
	}

	for _, rule := range incoming {
		if rule == nil {
			continue
		}
		cloned := *rule
		if strings.TrimSpace(cloned.ID) == "" {
			cloned.ID = "rule_" + time.Now().Format("20060102150405") + "_" + randomString(6)
		}
		if cloned.CreatedAt == 0 {
			cloned.CreatedAt = now
		}
		cloned.UpdatedAt = now
		cloned.compiledRegex = nil
		if cloned.IsRegex && cloned.URLPattern != "" {
			if re, err := regexp.Compile(cloned.URLPattern); err == nil {
				cloned.compiledRegex = re
			}
		}

		updatedExisting := false
		for i, existing := range s.rules {
			if existing.ID == cloned.ID {
				s.rules[i] = &cloned
				updatedExisting = true
				break
			}
		}
		if !updatedExisting {
			s.rules = append(s.rules, &cloned)
		}
	}

	_ = s.save()
	res := make([]*MockRule, len(s.rules))
	copy(res, s.rules)
	return res
}

func (r *MockRule) matchesRequest(method, reqURL string) bool {
	if !r.Enabled {
		return false
	}
	pattern := strings.TrimSpace(r.URLPattern)
	if pattern == "" {
		return false
	}
	if r.Method != "" && strings.ToUpper(strings.TrimSpace(r.Method)) != method {
		return false
	}
	if r.IsRegex {
		return r.compiledRegex != nil && r.compiledRegex.MatchString(reqURL)
	}
	return strings.Contains(reqURL, pattern)
}

func actionInSet(action string, actions []string) bool {
	if len(actions) == 0 {
		return true
	}
	for _, a := range actions {
		if action == a {
			return true
		}
	}
	return false
}

// Match finds the first enabled rule matching the given HTTP method and full URL.
func (s *RuleStore) Match(method, reqURL string) *MockRule {
	return s.MatchByActions(method, reqURL)
}

// MatchByActions finds the first enabled rule matching method, full URL, and
// any of the specified actions (if actions is empty, matches all actions).
func (s *RuleStore) MatchByActions(method, reqURL string, actions ...string) *MockRule {
	s.mu.RLock()
	defer s.mu.RUnlock()

	upperMethod := strings.ToUpper(strings.TrimSpace(method))
	for _, rule := range s.rules {
		if !actionInSet(rule.Action, actions) {
			continue
		}
		if rule.matchesRequest(upperMethod, reqURL) {
			return rule
		}
	}
	return nil
}

// MatchAllByActions returns all enabled rules matching method, full URL, and
// any of the specified actions in rule order.
func (s *RuleStore) MatchAllByActions(method, reqURL string, actions ...string) []*MockRule {
	s.mu.RLock()
	defer s.mu.RUnlock()

	upperMethod := strings.ToUpper(strings.TrimSpace(method))
	var matched []*MockRule
	for _, rule := range s.rules {
		if !actionInSet(rule.Action, actions) {
			continue
		}
		if rule.matchesRequest(upperMethod, reqURL) {
			matched = append(matched, rule)
		}
	}
	return matched
}

func randomString(n int) string {
	const letters = "abcdefghijklmnopqrstuvwxyz0123456789"
	b := make([]byte, n)
	for i := range b {
		b[i] = letters[time.Now().UnixNano()%int64(len(letters))]
		time.Sleep(1 * time.Nanosecond)
	}
	return string(b)
}
