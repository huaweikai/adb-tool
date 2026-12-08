package proxy

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"strconv"
	"strings"
)

// JSONPatchOp represents a single field-level modification against a JSON response body.
type JSONPatchOp struct {
	Path      string `json:"path"`                // e.g. "$.data.user.isVip", "$.items[0].price", "$.items[*].enabled"
	Op        string `json:"op,omitempty"`        // "set" (default) or "delete"
	Value     string `json:"value,omitempty"`     // string representation of the target value
	ValueType string `json:"valueType,omitempty"` // "auto" (default), "string", "number", "bool", "null", "json"
}

type pathSegmentKind int

const (
	segKey pathSegmentKind = iota
	segIndex
	segWildcard
)

type pathSegment struct {
	kind  pathSegmentKind
	key   string
	index int
}

// parseJSONPath parses a subset of JSONPath expressions emitted by JsonBodyViewer
// and common user inputs:
//   - $.data.user.isVip / data.user.isVip
//   - $.items[0].price / $.items[-1].price
//   - $.items[*].enabled
//   - $['meta-info']["a.b"]
func parseJSONPath(raw string) ([]pathSegment, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, fmt.Errorf("empty json path")
	}
	if s == "$" {
		return nil, nil
	}
	if strings.HasPrefix(s, "$") {
		s = s[1:]
	}
	if strings.HasPrefix(s, ".") {
		s = s[1:]
	}

	var segs []pathSegment
	i := 0
	n := len(s)

	for i < n {
		switch s[i] {
		case '.':
			i++
			continue
		case '[':
			i++ // skip '['
			if i >= n {
				return nil, fmt.Errorf("unterminated '[' in path %q", raw)
			}
			if s[i] == '\'' || s[i] == '"' {
				quote := s[i]
				i++
				var buf strings.Builder
				closed := false
				for i < n {
					if s[i] == '\\' && i+1 < n {
						i++
						buf.WriteByte(s[i])
						i++
						continue
					}
					if s[i] == quote {
						i++
						closed = true
						break
					}
					buf.WriteByte(s[i])
					i++
				}
				if !closed || i >= n || s[i] != ']' {
					return nil, fmt.Errorf("unterminated quoted key in path %q", raw)
				}
				i++ // skip ']'
				segs = append(segs, pathSegment{kind: segKey, key: buf.String()})
			} else {
				closeIdx := strings.IndexByte(s[i:], ']')
				if closeIdx < 0 {
					return nil, fmt.Errorf("unterminated '[' in path %q", raw)
				}
				inner := strings.TrimSpace(s[i : i+closeIdx])
				i += closeIdx + 1
				if inner == "*" {
					segs = append(segs, pathSegment{kind: segWildcard})
				} else {
					idx, err := strconv.Atoi(inner)
					if err != nil {
						return nil, fmt.Errorf("invalid array index %q in path %q", inner, raw)
					}
					segs = append(segs, pathSegment{kind: segIndex, index: idx})
				}
			}
		default:
			start := i
			for i < n && s[i] != '.' && s[i] != '[' {
				i++
			}
			key := s[start:i]
			if key == "*" {
				segs = append(segs, pathSegment{kind: segWildcard})
			} else if key != "" {
				segs = append(segs, pathSegment{kind: segKey, key: key})
			}
		}
	}

	return segs, nil
}

func decodeJSONWithNumbers(raw []byte) (interface{}, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var doc interface{}
	if err := dec.Decode(&doc); err != nil {
		return nil, err
	}
	// Reject trailing tokens like "2026-12-08" (where Decode stops after 2026).
	var extra interface{}
	if err := dec.Decode(&extra); err != io.EOF {
		return nil, fmt.Errorf("unexpected trailing token in JSON value")
	}
	return doc, nil
}

func parsePatchValue(raw string, valueType string) (interface{}, error) {
	vt := strings.ToLower(strings.TrimSpace(valueType))
	switch vt {
	case "string":
		return raw, nil
	case "null":
		return nil, nil
	case "bool", "boolean":
		b, err := strconv.ParseBool(strings.TrimSpace(raw))
		if err != nil {
			return nil, fmt.Errorf("invalid bool %q", raw)
		}
		return b, nil
	case "number":
		trimmed := strings.TrimSpace(raw)
		val, err := decodeJSONWithNumbers([]byte(trimmed))
		if err != nil {
			return nil, fmt.Errorf("invalid number %q", raw)
		}
		num, ok := val.(json.Number)
		if !ok {
			return nil, fmt.Errorf("invalid number %q", raw)
		}
		return num, nil
	case "json":
		val, err := decodeJSONWithNumbers([]byte(strings.TrimSpace(raw)))
		if err != nil {
			return nil, fmt.Errorf("invalid json value: %w", err)
		}
		return val, nil
	default: // "auto" or ""
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			return "", nil
		}
		if val, err := decodeJSONWithNumbers([]byte(trimmed)); err == nil {
			return val, nil
		}
		return raw, nil
	}
}

// ApplyJSONPatches applies a list of JSONPatchOps to a JSON response body.
// It preserves 64-bit integer precision on untouched fields via json.Number.
// Returns (patchedBody, modified, error). If the input is not valid JSON or
// no patch matches, modified is false and the original body is returned.
func ApplyJSONPatches(body []byte, patches []JSONPatchOp) ([]byte, bool, error) {
	if len(patches) == 0 || len(bytes.TrimSpace(body)) == 0 {
		return body, false, nil
	}

	doc, err := decodeJSONWithNumbers(body)
	if err != nil {
		return body, false, err
	}

	modified := false
	for _, p := range patches {
		segs, err := parseJSONPath(p.Path)
		if err != nil {
			continue
		}
		op := strings.ToLower(strings.TrimSpace(p.Op))
		if op == "" {
			op = "set"
		}

		if op == "delete" {
			if len(segs) == 0 {
				continue
			}
			newDoc, ok := applyDelete(doc, segs)
			if ok {
				doc = newDoc
				modified = true
			}
			continue
		}

		val, err := parsePatchValue(p.Value, p.ValueType)
		if err != nil {
			continue
		}
		if len(segs) == 0 {
			doc = val
			modified = true
			continue
		}
		newDoc, ok := applySet(doc, segs, val)
		if ok {
			doc = newDoc
			modified = true
		}
	}

	if !modified {
		return body, false, nil
	}

	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if indent := detectJSONIndent(body); indent != "" {
		enc.SetIndent("", indent)
	}
	if err := enc.Encode(doc); err != nil {
		return body, false, err
	}
	return bytes.TrimRight(buf.Bytes(), "\n"), true, nil
}

// detectJSONIndent returns the indentation unit used by a pretty-printed JSON
// payload (e.g. "  ", "    ", "\t"), or "" if the payload is compact single-line JSON.
func detectJSONIndent(body []byte) string {
	trimmed := bytes.TrimSpace(body)
	idx := bytes.IndexByte(trimmed, '\n')
	if idx < 0 {
		return ""
	}
	rest := trimmed[idx+1:]
	for len(rest) > 0 {
		var line []byte
		if nl := bytes.IndexByte(rest, '\n'); nl >= 0 {
			line = rest[:nl]
			rest = rest[nl+1:]
		} else {
			line = rest
			rest = nil
		}
		line = bytes.TrimRight(line, "\r")
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		n := 0
		for n < len(line) && (line[n] == ' ' || line[n] == '\t') {
			n++
		}
		if n > 0 {
			return string(line[:n])
		}
		break
	}
	return "  "
}

func resolveSliceIndex(idx, length int) (int, bool) {
	if idx < 0 {
		idx = length + idx
	}
	if idx < 0 || idx >= length {
		return 0, false
	}
	return idx, true
}

func applySet(cur interface{}, segs []pathSegment, val interface{}) (interface{}, bool) {
	if len(segs) == 0 {
		return val, true
	}
	head := segs[0]
	rest := segs[1:]

	switch head.kind {
	case segKey:
		m, ok := cur.(map[string]interface{})
		if !ok || m == nil {
			return cur, false
		}
		if len(rest) == 0 {
			m[head.key] = val
			return m, true
		}
		child, exists := m[head.key]
		if !exists {
			return m, false
		}
		updated, changed := applySet(child, rest, val)
		if changed {
			m[head.key] = updated
		}
		return m, changed

	case segIndex:
		arr, ok := cur.([]interface{})
		if !ok {
			return cur, false
		}
		idx, valid := resolveSliceIndex(head.index, len(arr))
		if !valid {
			return arr, false
		}
		if len(rest) == 0 {
			arr[idx] = val
			return arr, true
		}
		updated, changed := applySet(arr[idx], rest, val)
		if changed {
			arr[idx] = updated
		}
		return arr, changed

	case segWildcard:
		switch typed := cur.(type) {
		case []interface{}:
			anyChanged := false
			for i := range typed {
				if len(rest) == 0 {
					typed[i] = val
					anyChanged = true
				} else if updated, changed := applySet(typed[i], rest, val); changed {
					typed[i] = updated
					anyChanged = true
				}
			}
			return typed, anyChanged
		case map[string]interface{}:
			anyChanged := false
			for k, v := range typed {
				if len(rest) == 0 {
					typed[k] = val
					anyChanged = true
				} else if updated, changed := applySet(v, rest, val); changed {
					typed[k] = updated
					anyChanged = true
				}
			}
			return typed, anyChanged
		default:
			return cur, false
		}
	}
	return cur, false
}

func applyDelete(cur interface{}, segs []pathSegment) (interface{}, bool) {
	if len(segs) == 0 {
		return cur, false
	}
	head := segs[0]
	rest := segs[1:]

	switch head.kind {
	case segKey:
		m, ok := cur.(map[string]interface{})
		if !ok || m == nil {
			return cur, false
		}
		child, exists := m[head.key]
		if !exists {
			return m, false
		}
		if len(rest) == 0 {
			delete(m, head.key)
			return m, true
		}
		updated, changed := applyDelete(child, rest)
		if changed {
			m[head.key] = updated
		}
		return m, changed

	case segIndex:
		arr, ok := cur.([]interface{})
		if !ok {
			return cur, false
		}
		idx, valid := resolveSliceIndex(head.index, len(arr))
		if !valid {
			return arr, false
		}
		if len(rest) == 0 {
			return append(arr[:idx], arr[idx+1:]...), true
		}
		updated, changed := applyDelete(arr[idx], rest)
		if changed {
			arr[idx] = updated
		}
		return arr, changed

	case segWildcard:
		switch typed := cur.(type) {
		case []interface{}:
			if len(rest) == 0 {
				if len(typed) == 0 {
					return typed, false
				}
				return []interface{}{}, true
			}
			anyChanged := false
			for i := range typed {
				if updated, changed := applyDelete(typed[i], rest); changed {
					typed[i] = updated
					anyChanged = true
				}
			}
			return typed, anyChanged
		case map[string]interface{}:
			if len(rest) == 0 {
				if len(typed) == 0 {
					return typed, false
				}
				return map[string]interface{}{}, true
			}
			anyChanged := false
			for k, v := range typed {
				if updated, changed := applyDelete(v, rest); changed {
					typed[k] = updated
					anyChanged = true
				}
			}
			return typed, anyChanged
		default:
			return cur, false
		}
	}
	return cur, false
}
