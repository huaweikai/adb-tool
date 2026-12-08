package proxy

import (
	"encoding/json"
	"net/http"
	"net/url"
	"os"
	"strings"
	"testing"

	mitmproxy "github.com/lqqyt2423/go-mitmproxy/proxy"
)

func TestApplyJSONPatchesNestedWildcardDeleteAndInt64Precision(t *testing.T) {
	orig := []byte(`{
		"code": 0,
		"snowflakeId": 1847291048291048291,
		"data": {
			"user": {
				"isVip": false,
				"nickname": "Alice"
			},
			"meta-info": {
				"flag": "old"
			},
			"items": [
				{"id": 1, "price": 99, "tag": "a"},
				{"id": 2, "price": 199, "tag": "b"}
			]
		}
	}`)

	patches := []JSONPatchOp{
		{Path: "$.data.user.isVip", Op: "set", Value: "true", ValueType: "bool"},
		{Path: "$.data.user.nickname", Op: "set", Value: "12345", ValueType: "string"},
		{Path: "$.data['meta-info'].flag", Op: "set", Value: "new", ValueType: "string"},
		{Path: "$.data.items[*].price", Op: "set", Value: "0", ValueType: "number"},
		{Path: "$.data.items[1].tag", Op: "delete"},
		{Path: "$.data.extra", Op: "set", Value: `{"enabled":true}`, ValueType: "json"},
	}

	patched, changed, err := ApplyJSONPatches(orig, patches)
	if err != nil {
		t.Fatalf("ApplyJSONPatches error: %v", err)
	}
	if !changed {
		t.Fatalf("expected changed=true")
	}

	// Verify untouched 64-bit integer did not lose precision to float64 and
	// pretty formatting (indentation + newlines) was preserved from original body.
	patchedStr := string(patched)
	if !strings.Contains(patchedStr, `"snowflakeId": 1847291048291048291`) {
		t.Fatalf("expected snowflakeId precision and pretty indent preserved, got: %s", patchedStr)
	}
	if !strings.Contains(patchedStr, "\n") {
		t.Fatalf("expected multi-line pretty JSON preserved, got: %s", patchedStr)
	}

	var doc map[string]interface{}
	if err := json.Unmarshal(patched, &doc); err != nil {
		t.Fatalf("patched output is not valid JSON: %v", err)
	}
	data := doc["data"].(map[string]interface{})
	user := data["user"].(map[string]interface{})
	if user["isVip"] != true {
		t.Errorf("expected isVip=true, got %#v", user["isVip"])
	}
	if user["nickname"] != "12345" {
		t.Errorf("expected nickname=\"12345\" (string), got %#v", user["nickname"])
	}
	meta := data["meta-info"].(map[string]interface{})
	if meta["flag"] != "new" {
		t.Errorf("expected meta-info.flag=\"new\", got %#v", meta["flag"])
	}
	items := data["items"].([]interface{})
	for i, rawItem := range items {
		item := rawItem.(map[string]interface{})
		if item["price"] != float64(0) {
			t.Errorf("expected items[%d].price=0, got %#v", i, item["price"])
		}
	}
	item1 := items[1].(map[string]interface{})
	if _, exists := item1["tag"]; exists {
		t.Errorf("expected items[1].tag deleted, still present: %#v", item1)
	}
	extra := data["extra"].(map[string]interface{})
	if extra["enabled"] != true {
		t.Errorf("expected extra.enabled=true, got %#v", extra)
	}
}

func TestApplyJSONPatchesNonJSONLeavesBodyUntouched(t *testing.T) {
	html := []byte("<html><body>Error</body></html>")
	out, changed, err := ApplyJSONPatches(html, []JSONPatchOp{
		{Path: "$.code", Op: "set", Value: "0", ValueType: "number"},
	})
	if err == nil {
		t.Fatalf("expected error for non-JSON body")
	}
	if changed {
		t.Fatalf("expected changed=false")
	}
	if string(out) != string(html) {
		t.Fatalf("expected original body returned untouched")
	}
}

func TestProxyAddonJSONPatchResponseHook(t *testing.T) {
	tempDir, err := os.MkdirTemp("", "proxy_json_patch_test_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(tempDir)

	srv, err := NewServer(Config{
		Port:       9899,
		StorageDir: tempDir,
		MaxHistory: 100,
	})
	if err != nil {
		t.Fatalf("failed to create proxy server: %v", err)
	}

	srv.Rules().Save(&MockRule{
		Name:       "VIP Patch",
		Enabled:    true,
		Method:     "GET",
		URLPattern: "/api/v1/profile",
		Action:     "json_patch",
		JSONPatches: []JSONPatchOp{
			{Path: "$.data.isVip", Op: "set", Value: "true", ValueType: "bool"},
		},
	})

	addon := &proxyAddon{server: srv}
	u, _ := url.Parse("https://api.example.com/api/v1/profile")
	flow := &mitmproxy.Flow{
		Request: &mitmproxy.Request{
			Method: "GET",
			URL:    u,
			Header: make(http.Header),
		},
		Response: &mitmproxy.Response{
			StatusCode: 200,
			Header:     http.Header{"Content-Type": []string{"application/json"}},
			Body:       []byte(`{"code":0,"data":{"isVip":false,"name":"Bob"}}`),
		},
	}

	addon.Response(flow)

	if !strings.Contains(string(flow.Response.Body), `"isVip":true`) {
		t.Fatalf("expected patched isVip:true, got %s", string(flow.Response.Body))
	}
	if !strings.Contains(string(flow.Response.Body), `"name":"Bob"`) {
		t.Fatalf("expected untouched field name:Bob preserved, got %s", string(flow.Response.Body))
	}
	if flow.Response.Header.Get("X-Rewritten-By") != "ADB-Tool-Proxy" {
		t.Errorf("expected X-Rewritten-By header")
	}

	sessions := srv.Sessions().GetAll("", 10)
	if len(sessions) != 1 || !sessions[0].IsMocked || sessions[0].MatchedRule != "VIP Patch" {
		t.Fatalf("unexpected recorded session: %+v", sessions)
	}
}

func TestMockRuleNotShadowedByEarlierJSONPatchAndStripsContentEncoding(t *testing.T) {
	tempDir, err := os.MkdirTemp("", "proxy_shadow_test_*")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(tempDir)

	srv, err := NewServer(Config{
		Port:       9901,
		StorageDir: tempDir,
		MaxHistory: 100,
	})
	if err != nil {
		t.Fatalf("failed to create proxy server: %v", err)
	}

	// Rule #1 is a json_patch rule on /get, Rule #2 is a mock rule on /get
	srv.Rules().Save(&MockRule{
		Name:       "Patch /get",
		Enabled:    true,
		Method:     "GET",
		URLPattern: "/get",
		Action:     "json_patch",
		JSONPatches: []JSONPatchOp{
			{Path: "$.args.from", Op: "set", Value: "patched", ValueType: "string"},
		},
	})
	srv.Rules().Save(&MockRule{
		Name:       "Mock /get",
		Enabled:    true,
		Method:     "GET",
		URLPattern: "/get",
		Action:     "mock",
		MockStatus: 200,
		MockHeaders: map[string]string{
			"Content-Type":      "application/json",
			"Content-Encoding":  "gzip",
			"Transfer-Encoding": "chunked",
		},
		MockBody: `{"mocked":true}`,
	})

	addon := &proxyAddon{server: srv}
	u, _ := url.Parse("http://httpbin.org/get?from=abc")
	flow := &mitmproxy.Flow{
		Request: &mitmproxy.Request{
			Method: "GET",
			URL:    u,
			Header: make(http.Header),
		},
	}

	addon.Request(flow)

	if flow.Response == nil {
		t.Fatalf("expected mock rule to match even when json_patch rule precedes it")
	}
	if string(flow.Response.Body) != `{"mocked":true}` {
		t.Fatalf("unexpected mock body: %s", string(flow.Response.Body))
	}
	if enc := flow.Response.Header.Get("Content-Encoding"); enc != "" {
		t.Errorf("expected Content-Encoding stripped from mocked response, got %q", enc)
	}
	if te := flow.Response.Header.Get("Transfer-Encoding"); te != "" {
		t.Errorf("expected Transfer-Encoding stripped from mocked response, got %q", te)
	}
}

func TestApplyJSONPatchesPreservesPrettyVsCompactFormatting(t *testing.T) {
	prettyOrig := []byte("{\n  \"args\": {\n    \"from\": \"old\"\n  }\n}\n")
	prettyOut, changed, err := ApplyJSONPatches(prettyOrig, []JSONPatchOp{
		{Path: "$.args.from", Op: "set", Value: "new", ValueType: "string"},
	})
	if err != nil || !changed {
		t.Fatalf("expected pretty patch success, err=%v changed=%v", err, changed)
	}
	expectedPretty := "{\n  \"args\": {\n    \"from\": \"new\"\n  }\n}"
	if string(prettyOut) != expectedPretty {
		t.Fatalf("expected 2-space pretty JSON:\n%s\ngot:\n%s", expectedPretty, string(prettyOut))
	}

	compactOrig := []byte("{\"args\":{\"from\":\"old\"}}\n")
	compactOut, changed, err := ApplyJSONPatches(compactOrig, []JSONPatchOp{
		{Path: "$.args.from", Op: "set", Value: "new", ValueType: "string"},
	})
	if err != nil || !changed {
		t.Fatalf("expected compact patch success, err=%v changed=%v", err, changed)
	}
	if string(compactOut) != `{"args":{"from":"new"}}` {
		t.Fatalf("expected compact single-line JSON, got: %s", string(compactOut))
	}
}

func TestParsePatchValueRejectsTrailingTokensAndNonJSONNumbers(t *testing.T) {
	// "2026-12-08" must stay a string in auto mode instead of truncating to 2026
	v, err := parsePatchValue("2026-12-08", "auto")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if s, ok := v.(string); !ok || s != "2026-12-08" {
		t.Fatalf("expected string \"2026-12-08\", got %T (%#v)", v, v)
	}

	// NaN / Inf must be rejected for number type (not valid RFC 8259 JSON)
	for _, bad := range []string{"NaN", "Inf", "-Inf", "123abc"} {
		if _, err := parsePatchValue(bad, "number"); err == nil {
			t.Errorf("expected number parse error for %q", bad)
		}
	}
}
