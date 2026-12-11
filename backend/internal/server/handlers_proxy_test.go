package server

import (
	"bytes"
	"crypto/rand"
	"crypto/rsa"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"adb-tool/backend/internal/proxy"
)

func newTestProxyServer(t *testing.T) *Server {
	tempDir, err := os.MkdirTemp("", "server_proxy_test_*")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(tempDir) })

	proxySrv, err := proxy.NewServer(proxy.Config{
		Port:       9988,
		StorageDir: tempDir,
		MaxHistory: 100,
	})
	if err != nil {
		t.Fatalf("failed to create proxy: %v", err)
	}

	return &Server{
		proxyServer: proxySrv,
	}
}

func TestAdbProxyPermissionError(t *testing.T) {
	denied := httptest.NewRecorder()
	output := "java.lang.SecurityException: Permission denial: writing to settings requires:android.permission.WRITE_SECURE_SETTINGS"
	if !writeAdbProxyPermissionError(denied, output) || denied.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for Android settings denial, got %d: %s", denied.Code, denied.Body.String())
	}
	var response struct {
		OK   bool              `json:"ok"`
		Data map[string]string `json:"data"`
	}
	if err := json.Unmarshal(denied.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if response.OK || response.Data["code"] != "adb_proxy_secure_settings_denied" {
		t.Fatalf("unexpected error response: %s", denied.Body.String())
	}
	unrelated := httptest.NewRecorder()
	if writeAdbProxyPermissionError(unrelated, "adb: device offline") || unrelated.Body.Len() != 0 {
		t.Fatal("device offline should be handled as an ordinary ADB error")
	}
}

func TestProxyHandlersStatusAndLifecycle(t *testing.T) {
	s := newTestProxyServer(t)

	// Status check
	req := httptest.NewRequest(http.MethodGet, "/api/proxy/status", nil)
	w := httptest.NewRecorder()
	s.handleProxyStatus(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected status 200, got %d", w.Code)
	}
	var resp apiResponse
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("failed to decode JSON: %v", err)
	}
	status := resp.Data.(map[string]interface{})
	if status["running"] != false {
		t.Errorf("expected running=false initially")
	}

	// CA cert download
	reqCA := httptest.NewRequest(http.MethodGet, "/api/proxy/ca.crt", nil)
	wCA := httptest.NewRecorder()
	s.handleProxyCACert(wCA, reqCA)

	if wCA.Code != http.StatusOK {
		t.Fatalf("expected 200 for CA download, got %d", wCA.Code)
	}
	if !strings.Contains(wCA.Body.String(), "BEGIN CERTIFICATE") {
		t.Errorf("expected PEM certificate in response")
	}
}

func TestProxyHandlersRulesCRUD(t *testing.T) {
	s := newTestProxyServer(t)

	// Create a rule
	rule := proxy.MockRule{
		Name:       "Test Rule 1",
		Enabled:    true,
		Method:     "GET",
		URLPattern: "/api/test",
		Action:     "mock",
		MockStatus: 200,
		MockBody:   `{"success": true}`,
	}
	bodyBytes, _ := json.Marshal(rule)
	req := httptest.NewRequest(http.MethodPost, "/api/proxy/rules", bytes.NewReader(bodyBytes))
	w := httptest.NewRecorder()
	s.handleProxyRules(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200 on create, got %d", w.Code)
	}
	var respCreated apiResponse
	if err := json.Unmarshal(w.Body.Bytes(), &respCreated); err != nil {
		t.Fatalf("failed to unmarshal created rule response: %v", err)
	}
	dataBytes, _ := json.Marshal(respCreated.Data)
	var created proxy.MockRule
	if err := json.Unmarshal(dataBytes, &created); err != nil {
		t.Fatalf("failed to unmarshal created rule: %v", err)
	}
	if created.ID == "" || created.Name != "Test Rule 1" {
		t.Errorf("unexpected created rule: %+v", created)
	}

	// List rules
	reqList := httptest.NewRequest(http.MethodGet, "/api/proxy/rules", nil)
	wList := httptest.NewRecorder()
	s.handleProxyRules(wList, reqList)

	var respList apiResponse
	if err := json.Unmarshal(wList.Body.Bytes(), &respList); err != nil {
		t.Fatalf("failed to list rules: %v", err)
	}
	listBytes, _ := json.Marshal(respList.Data)
	var list []proxy.MockRule
	if err := json.Unmarshal(listBytes, &list); err != nil {
		t.Fatalf("failed to parse rule list: %v", err)
	}
	if len(list) != 1 || list[0].ID != created.ID {
		t.Errorf("expected 1 rule with ID %s, got %v", created.ID, list)
	}

	// Delete rule
	reqDel := httptest.NewRequest(http.MethodDelete, "/api/proxy/rules?id="+created.ID, nil)
	wDel := httptest.NewRecorder()
	s.handleProxyRules(wDel, reqDel)

	if wDel.Code != http.StatusOK {
		t.Fatalf("expected 200 on delete, got %d", wDel.Code)
	}

	// Verify empty list
	wList2 := httptest.NewRecorder()
	s.handleProxyRules(wList2, reqList)
	var respList2 apiResponse
	_ = json.Unmarshal(wList2.Body.Bytes(), &respList2)
	listBytes2, _ := json.Marshal(respList2.Data)
	var list2 []proxy.MockRule
	_ = json.Unmarshal(listBytes2, &list2)
	if len(list2) != 0 {
		t.Errorf("expected 0 rules after delete, got %d", len(list2))
	}
}

func TestProxyHandlersSessions(t *testing.T) {
	s := newTestProxyServer(t)

	s.proxyServer.Sessions().Add(&proxy.ProxySession{
		ID:         "sess_1",
		Method:     "GET",
		URL:        "https://example.com/api/v1/test",
		StatusCode: 200,
	})

	req := httptest.NewRequest(http.MethodGet, "/api/proxy/sessions", nil)
	w := httptest.NewRecorder()
	s.handleProxySessions(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", w.Code)
	}
	var respSessions apiResponse
	if err := json.Unmarshal(w.Body.Bytes(), &respSessions); err != nil {
		t.Fatalf("failed to decode sessions envelope: %v", err)
	}
	sessBytes, _ := json.Marshal(respSessions.Data)
	var sessions []*proxy.ProxySession
	if err := json.Unmarshal(sessBytes, &sessions); err != nil {
		t.Fatalf("failed to decode sessions: %v", err)
	}
	if len(sessions) != 1 || sessions[0].ID != "sess_1" {
		t.Errorf("unexpected sessions: %+v", sessions)
	}

	// Clear
	reqClear := httptest.NewRequest(http.MethodPost, "/api/proxy/sessions/clear", nil)
	wClear := httptest.NewRecorder()
	s.handleProxySessionsClear(wClear, reqClear)

	if wClear.Code != http.StatusOK {
		t.Fatalf("expected 200 on clear, got %d", wClear.Code)
	}

	wAfter := httptest.NewRecorder()
	s.handleProxySessions(wAfter, req)
	var respAfter apiResponse
	_ = json.Unmarshal(wAfter.Body.Bytes(), &respAfter)
	afterBytes, _ := json.Marshal(respAfter.Data)
	var after []*proxy.ProxySession
	_ = json.Unmarshal(afterBytes, &after)
	if len(after) != 0 {
		t.Errorf("expected 0 sessions after clear, got %d", len(after))
	}
}

func TestProxyHandlersCAManagement(t *testing.T) {
	s := newTestProxyServer(t)

	// Generate a valid test CA cert + key
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(42),
		Subject:               pkix.Name{CommonName: "Handler Test CA"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(365 * 24 * time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	keyPEM := string(pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)}))

	// Import custom CA
	importBody, _ := json.Marshal(map[string]string{
		"name":    "Staging CA",
		"certPem": certPEM,
		"keyPem":  keyPEM,
	})
	wImp := httptest.NewRecorder()
	s.handleProxyCAImport(wImp, httptest.NewRequest(http.MethodPost, "/api/proxy/ca/import", bytes.NewReader(importBody)))
	if wImp.Code != http.StatusOK {
		t.Fatalf("expected 200 on CA import, got %d: %s", wImp.Code, wImp.Body.String())
	}
	var impResp apiResponse
	_ = json.Unmarshal(wImp.Body.Bytes(), &impResp)
	impMap := impResp.Data.(map[string]interface{})
	caID := impMap["id"].(string)
	if impMap["name"] != "Staging CA" || impMap["active"] != true {
		t.Fatalf("unexpected imported CA: %+v", impMap)
	}

	// List CAs
	wList := httptest.NewRecorder()
	s.handleProxyCAList(wList, httptest.NewRequest(http.MethodGet, "/api/proxy/ca/list", nil))
	if wList.Code != http.StatusOK {
		t.Fatalf("expected 200 on CA list, got %d", wList.Code)
	}
	var listResp apiResponse
	_ = json.Unmarshal(wList.Body.Bytes(), &listResp)
	if len(listResp.Data.([]interface{})) != 2 {
		t.Fatalf("expected 2 CAs in list, got %v", listResp.Data)
	}

	// Rename CA
	renameBody, _ := json.Marshal(map[string]string{"id": caID, "name": "Prod CA"})
	wRen := httptest.NewRecorder()
	s.handleProxyCARename(wRen, httptest.NewRequest(http.MethodPost, "/api/proxy/ca/rename", bytes.NewReader(renameBody)))
	if wRen.Code != http.StatusOK {
		t.Fatalf("expected 200 on CA rename, got %d", wRen.Code)
	}

	// Select default CA
	selBody, _ := json.Marshal(map[string]string{"id": proxy.DefaultCAID})
	wSel := httptest.NewRecorder()
	s.handleProxyCASelect(wSel, httptest.NewRequest(http.MethodPost, "/api/proxy/ca/select", bytes.NewReader(selBody)))
	if wSel.Code != http.StatusOK {
		t.Fatalf("expected 200 on CA select, got %d", wSel.Code)
	}

	// Delete custom CA
	wDel := httptest.NewRecorder()
	s.handleProxyCADelete(wDel, httptest.NewRequest(http.MethodDelete, "/api/proxy/ca?id="+caID, nil))
	if wDel.Code != http.StatusOK {
		t.Fatalf("expected 200 on CA delete, got %d", wDel.Code)
	}
}

func TestProxyHandlersPassthroughCRUD(t *testing.T) {
	s := newTestProxyServer(t)

	// Add host
	addBody, _ := json.Marshal(map[string]string{"host": "*.alipay.com"})
	wAdd := httptest.NewRecorder()
	s.handleProxyPassthrough(wAdd, httptest.NewRequest(http.MethodPost, "/api/proxy/passthrough", bytes.NewReader(addBody)))
	if wAdd.Code != http.StatusOK {
		t.Fatalf("expected 200 on add passthrough, got %d", wAdd.Code)
	}

	// Get hosts
	wGet := httptest.NewRecorder()
	s.handleProxyPassthrough(wGet, httptest.NewRequest(http.MethodGet, "/api/proxy/passthrough", nil))
	if wGet.Code != http.StatusOK {
		t.Fatalf("expected 200 on get passthrough, got %d", wGet.Code)
	}
	if !strings.Contains(wGet.Body.String(), "*.alipay.com") {
		t.Fatalf("expected *.alipay.com in response, got %s", wGet.Body.String())
	}

	// Delete host
	wDel := httptest.NewRecorder()
	s.handleProxyPassthrough(wDel, httptest.NewRequest(http.MethodDelete, "/api/proxy/passthrough?host=*.alipay.com", nil))
	if wDel.Code != http.StatusOK {
		t.Fatalf("expected 200 on delete passthrough, got %d", wDel.Code)
	}
	if strings.Contains(wDel.Body.String(), "alipay.com") {
		t.Fatalf("expected alipay.com removed, got %s", wDel.Body.String())
	}
}

func TestProxyPassthroughModeAndImport(t *testing.T) {
	s := newTestProxyServer(t)
	for _, step := range []struct {
		body string
		want string
	}{
		{`{"host":"*.google.com"}`, `"hosts":["*.google.com"],"decryptSelected":false`},
		{`{"verifyTargetCertificate":true}`, `"hosts":["*.google.com"],"decryptSelected":false,"verifyTargetCertificate":true`},
		{`{"decryptSelected":true}`, `"hosts":[],"decryptSelected":true`},
		{`{"host":"api.example.com"}`, `"hosts":["api.example.com"],"decryptSelected":true`},
		{`{"hosts":["API.EXAMPLE.COM","cdn.example.com"],"merge":true}`, `"hosts":["api.example.com","cdn.example.com"],"decryptSelected":true`},
		{`{"decryptSelected":false}`, `"hosts":["*.google.com"],"decryptSelected":false,"verifyTargetCertificate":true`},
	} {
		w := httptest.NewRecorder()
		r := httptest.NewRequest(http.MethodPost, "/api/proxy/passthrough", strings.NewReader(step.body))
		s.handleProxyPassthrough(w, r)
		if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), step.want) {
			t.Fatalf("POST %s: code=%d, body=%s", step.body, w.Code, w.Body.String())
		}
	}
}

func TestProxyPassthroughCertificateSettingLockedWhileRunning(t *testing.T) {
	s := newTestProxyServer(t)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	port := listener.Addr().(*net.TCPAddr).Port
	listener.Close()
	if err := s.proxyServer.Start(port); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = s.proxyServer.Close() })

	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodPost, "/api/proxy/passthrough", strings.NewReader(`{"verifyTargetCertificate":true}`))
	s.handleProxyPassthrough(w, r)
	if w.Code != http.StatusConflict || s.proxyServer.Passthrough().VerifyTargetCertificate() {
		t.Fatalf("expected the running proxy to reject the update, got %d %s", w.Code, w.Body.String())
	}
}

func TestProxyHandlersRulesImport(t *testing.T) {
	s := newTestProxyServer(t)

	// Seed one rule
	s.proxyServer.Rules().Save(&proxy.MockRule{
		ID:         "r1",
		Name:       "Original",
		Enabled:    true,
		URLPattern: "/api/a",
		Action:     "mock",
		MockStatus: 200,
	})

	// Merge import updating r1 and adding r2
	payload := map[string]interface{}{
		"replace": false,
		"rules": []proxy.MockRule{
			{
				ID:         "r1",
				Name:       "Updated R1",
				Enabled:    true,
				URLPattern: "/api/a",
				Action:     "mock",
				MockStatus: 201,
			},
			{
				Name:       "Imported Fault",
				Enabled:    true,
				URLPattern: "/api/b",
				Action:     "fault",
				FaultType:  "delay",
				DelayMs:    1500,
			},
		},
	}
	body, _ := json.Marshal(payload)
	w := httptest.NewRecorder()
	s.handleProxyRulesImport(w, httptest.NewRequest(http.MethodPost, "/api/proxy/rules/import", bytes.NewReader(body)))
	if w.Code != http.StatusOK {
		t.Fatalf("expected 200 on rules import, got %d: %s", w.Code, w.Body.String())
	}
	all := s.proxyServer.Rules().GetAll()
	if len(all) != 2 {
		t.Fatalf("expected 2 rules after merge import, got %d", len(all))
	}
	if all[0].Name != "Updated R1" || all[0].MockStatus != 201 {
		t.Fatalf("expected r1 updated, got %+v", all[0])
	}
	if all[1].ID == "" || all[1].DelayMs != 1500 {
		t.Fatalf("expected second imported rule with generated ID and delayMs=1500, got %+v", all[1])
	}

	// Replace mode with raw array wrapped with replace=true
	replacePayload := map[string]interface{}{
		"replace": true,
		"rules": []proxy.MockRule{
			{Name: "Only One", Enabled: true, URLPattern: "/only", Action: "mock", MockStatus: 200},
		},
	}
	body2, _ := json.Marshal(replacePayload)
	w2 := httptest.NewRecorder()
	s.handleProxyRulesImport(w2, httptest.NewRequest(http.MethodPost, "/api/proxy/rules/import", bytes.NewReader(body2)))
	if w2.Code != http.StatusOK {
		t.Fatalf("expected 200 on replace import, got %d", w2.Code)
	}
	if len(s.proxyServer.Rules().GetAll()) != 1 {
		t.Fatalf("expected 1 rule after replace import, got %d", len(s.proxyServer.Rules().GetAll()))
	}
}

func TestProxyHandlerReplay(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"replayed":true}`))
	}))
	defer upstream.Close()

	s := newTestProxyServer(t)
	body, _ := json.Marshal(proxy.ReplayRequest{
		Method:  "GET",
		URL:     upstream.URL + "/ping",
		Headers: map[string]string{"X-Test": "1"},
	})
	w := httptest.NewRecorder()
	s.handleProxyReplay(w, httptest.NewRequest(http.MethodPost, "/api/proxy/replay", bytes.NewReader(body)))
	if w.Code != http.StatusOK {
		t.Fatalf("expected 200 on replay, got %d: %s", w.Code, w.Body.String())
	}
	var resp apiResponse
	if err := json.Unmarshal(w.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode apiResponse: %v", err)
	}
	dataBytes, _ := json.Marshal(resp.Data)
	var got proxy.ProxySession
	if err := json.Unmarshal(dataBytes, &got); err != nil {
		t.Fatalf("decode ProxySession: %v", err)
	}
	if got.StatusCode != http.StatusOK || got.RespBody != `{"replayed":true}` || got.ClientIP != "Replay" {
		t.Fatalf("unexpected replay session: %+v", got)
	}
}

func TestProxyHandlerThrottle(t *testing.T) {
	s := newTestProxyServer(t)

	// GET default disabled profile
	w := httptest.NewRecorder()
	s.handleProxyThrottle(w, httptest.NewRequest(http.MethodGet, "/api/proxy/throttle", nil))
	if w.Code != http.StatusOK {
		t.Fatalf("expected 200 on GET throttle, got %d", w.Code)
	}

	// POST weak-network profile
	payload, _ := json.Marshal(proxy.ThrottleProfile{
		Enabled:        true,
		Preset:         "elevator",
		MinDelayMs:     500,
		MaxDelayMs:     2500,
		DownloadKbps:   120,
		UploadKbps:     60,
		DropRatePct:    15,
		DropMode:       "drop",
		TargetClientID: "usb:SER_A",
		HostPattern:    "*.example.com",
	})
	w2 := httptest.NewRecorder()
	s.handleProxyThrottle(w2, httptest.NewRequest(http.MethodPost, "/api/proxy/throttle", bytes.NewReader(payload)))
	if w2.Code != http.StatusOK {
		t.Fatalf("expected 200 on POST throttle, got %d: %s", w2.Code, w2.Body.String())
	}

	var resp apiResponse
	if err := json.Unmarshal(w2.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode apiResponse: %v", err)
	}
	dataBytes, _ := json.Marshal(resp.Data)
	var got proxy.ThrottleProfile
	if err := json.Unmarshal(dataBytes, &got); err != nil {
		t.Fatalf("decode ThrottleProfile: %v", err)
	}
	if !got.Enabled || got.MinDelayMs != 500 || got.MaxDelayMs != 2500 || got.DownloadKbps != 120 || got.DropRatePct != 15 || got.TargetClientID != "usb:SER_A" {
		t.Fatalf("unexpected saved throttle profile: %+v", got)
	}

	// GET /api/proxy/status embeds active throttle profile and stats
	s.proxyServer.Throttle().RecordMatch()
	s.proxyServer.Throttle().RecordDrop()
	wStatus := httptest.NewRecorder()
	s.handleProxyStatus(wStatus, httptest.NewRequest(http.MethodGet, "/api/proxy/status", nil))
	if wStatus.Code != http.StatusOK ||
		!strings.Contains(wStatus.Body.String(), `"preset":"elevator"`) ||
		!strings.Contains(wStatus.Body.String(), `"throttleStats":{"matched":1,"dropped":1}`) {
		t.Fatalf("expected status response to include throttle profile and stats, got code=%d body=%s", wStatus.Code, wStatus.Body.String())
	}

	// PUT also updates throttle
	putPayload, _ := json.Marshal(proxy.ThrottleProfile{Enabled: false, Preset: "off"})
	wPut := httptest.NewRecorder()
	s.handleProxyThrottle(wPut, httptest.NewRequest(http.MethodPut, "/api/proxy/throttle", bytes.NewReader(putPayload)))
	if wPut.Code != http.StatusOK {
		t.Fatalf("expected 200 on PUT throttle, got %d", wPut.Code)
	}

	// Invalid JSON returns 400
	wBad := httptest.NewRecorder()
	s.handleProxyThrottle(wBad, httptest.NewRequest(http.MethodPost, "/api/proxy/throttle", strings.NewReader("{bad")))
	if wBad.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on invalid JSON, got %d", wBad.Code)
	}

	// Disallowed HTTP method returns 405
	wDel := httptest.NewRecorder()
	s.handleProxyThrottle(wDel, httptest.NewRequest(http.MethodDelete, "/api/proxy/throttle", nil))
	if wDel.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 on DELETE throttle, got %d", wDel.Code)
	}
}

func TestForegroundAppParsingAndRestartHandlerValidation(t *testing.T) {
	// Android 14/15 topResumedActivity format
	android14 := `
  Display #0 (activities from top to bottom):
    topResumedActivity=ActivityRecord{9a3f1 u0 com.shop.demo/.ui.MainActivity t42}
`
	if got := parseForegroundPackage(android14); got != "com.shop.demo" {
		t.Fatalf("expected com.shop.demo from Android 14 dumpsys, got %q", got)
	}

	// Android 9/10 mResumedActivity format
	android10 := `
    mResumedActivity: ActivityRecord{3d2b1 u0 org.test.app/org.test.app.HomeActivity t12}
`
	if got := parseForegroundPackage(android10); got != "org.test.app" {
		t.Fatalf("expected org.test.app from Android 10 dumpsys, got %q", got)
	}

	// Fallback mCurrentFocus window format
	windowOut := `
  mCurrentFocus=Window{4f2a1 u0 com.bank.client/com.bank.client.LoginActivity}
`
	if got := parseForegroundPackage(windowOut); got != "com.bank.client" {
		t.Fatalf("expected com.bank.client from window dumpsys, got %q", got)
	}

	// Resolved launcher component parsing
	resolveOut := "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true\ncom.shop.demo/.ui.SplashActivity\n"
	if got := parseResolvedLauncherComponent(resolveOut); got != "com.shop.demo/.ui.SplashActivity" {
		t.Fatalf("expected resolved component, got %q", got)
	}

	// Package validation and launcher/systemUI guard
	if !isValidAndroidPackageName("com.example.app_1") || isValidAndroidPackageName("com.example; rm -rf /") {
		t.Fatalf("unexpected package name validation behavior")
	}
	if !isSystemLauncherOrUI("com.miui.home") || !isSystemLauncherOrUI("com.android.systemui") || isSystemLauncherOrUI("com.shop.demo") {
		t.Fatalf("unexpected launcher/systemUI guard behavior")
	}

	// Handler validation
	s := newTestProxyServer(t)

	wMethod := httptest.NewRecorder()
	s.handleProxyAdbRestartForeground(wMethod, httptest.NewRequest(http.MethodGet, "/api/proxy/adb/restart-foreground", nil))
	if wMethod.Code != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 on GET restart-foreground, got %d", wMethod.Code)
	}

	wEmpty := httptest.NewRecorder()
	s.handleProxyAdbRestartForeground(wEmpty, httptest.NewRequest(http.MethodPost, "/api/proxy/adb/restart-foreground", strings.NewReader(`{}`)))
	if wEmpty.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on missing serial, got %d", wEmpty.Code)
	}

	wIOS := httptest.NewRecorder()
	s.handleProxyAdbRestartForeground(wIOS, httptest.NewRequest(http.MethodPost, "/api/proxy/adb/restart-foreground", strings.NewReader(`{"serial":"ios:0001"}`)))
	if wIOS.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on iOS serial, got %d", wIOS.Code)
	}
}

func TestProxyHandlersUpstreamCRUDDetectAndSelfLoopGuard(t *testing.T) {
	s := newTestProxyServer(t)

	// 1. GET default upstream
	wGet := httptest.NewRecorder()
	s.handleProxyUpstream(wGet, httptest.NewRequest(http.MethodGet, "/api/proxy/upstream", nil))
	if wGet.Code != http.StatusOK {
		t.Fatalf("expected 200 on GET upstream, got %d", wGet.Code)
	}

	// 2. PUT self-loop port (9988 matches newTestProxyServer port) -> 400
	wLoop := httptest.NewRecorder()
	s.handleProxyUpstream(wLoop, httptest.NewRequest(
		http.MethodPut,
		"/api/proxy/upstream",
		strings.NewReader(`{"enabled":true,"scheme":"http","host":"127.0.0.1","port":9988}`),
	))
	if wLoop.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 on self-loop upstream port, got %d (%s)", wLoop.Code, wLoop.Body.String())
	}

	// 3. PUT valid upstream -> 200 and reflected in GET /api/proxy/status
	wSet := httptest.NewRecorder()
	s.handleProxyUpstream(wSet, httptest.NewRequest(
		http.MethodPut,
		"/api/proxy/upstream",
		strings.NewReader(`{"enabled":true,"scheme":"http","host":"127.0.0.1","port":7890,"bypassLocal":true}`),
	))
	if wSet.Code != http.StatusOK {
		t.Fatalf("expected 200 on PUT valid upstream, got %d (%s)", wSet.Code, wSet.Body.String())
	}

	wStatus := httptest.NewRecorder()
	s.handleProxyStatus(wStatus, httptest.NewRequest(http.MethodGet, "/api/proxy/status", nil))
	if wStatus.Code != http.StatusOK || !strings.Contains(wStatus.Body.String(), `"port":7890`) {
		t.Fatalf("expected /api/proxy/status to include upstream config, got %d %s", wStatus.Code, wStatus.Body.String())
	}

	// 4. GET /api/proxy/upstream/detect returns candidates array
	wDetect := httptest.NewRecorder()
	s.handleProxyUpstreamDetect(wDetect, httptest.NewRequest(http.MethodGet, "/api/proxy/upstream/detect", nil))
	if wDetect.Code != http.StatusOK || !strings.Contains(wDetect.Body.String(), `"candidates"`) {
		t.Fatalf("expected 200 with candidates on detect, got %d %s", wDetect.Code, wDetect.Body.String())
	}

	// 5. POST /api/proxy/upstream/test rejects self-loop with reachable=false
	wTest := httptest.NewRecorder()
	s.handleProxyUpstreamTest(wTest, httptest.NewRequest(
		http.MethodPost,
		"/api/proxy/upstream/test",
		strings.NewReader(`{"enabled":true,"scheme":"http","host":"127.0.0.1","port":9988}`),
	))
	if wTest.Code != http.StatusOK || !strings.Contains(wTest.Body.String(), `"reachable":false`) {
		t.Fatalf("expected 200 with reachable=false on self-loop test, got %d %s", wTest.Code, wTest.Body.String())
	}
}
