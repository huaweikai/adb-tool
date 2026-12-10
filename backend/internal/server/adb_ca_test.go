package server

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"errors"
	"fmt"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"adb-tool/backend/internal/proxy"
)

func mockAdbCAOutput(run func(context.Context, ...string) (string, error)) adbCmdRunner {
	return func(ctx context.Context, args ...string) ([]byte, error) {
		output, err := run(ctx, args...)
		return []byte(output), err
	}
}

func generateTestCA(t *testing.T, cn string) *proxy.CA {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject: pkix.Name{
			CommonName:   cn,
			Organization: []string{"ADB Tool Test"},
		},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(24 * time.Hour),
		IsCA:                  true,
		BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return proxy.NewCAFromCert(cert)
}

func TestCheckDeviceCAStatusDetectsUserSystemCollisionAndUnknown(t *testing.T) {
	ca := generateTestCA(t, "ADB Tool Root CA")
	otherCA := generateTestCA(t, "ADB Tool Root CA") // same Subject -> same subject_hash_old, different key/SHA256!
	hash := ca.SubjectHashOld()
	if !validSubjectHashRe.MatchString(hash) {
		t.Fatalf("expected valid 8-hex subject_hash_old, got %q", hash)
	}
	if otherCA.SubjectHashOld() != hash {
		t.Fatalf("expected identical subject_hash_old for same DN, got %q vs %q", otherCA.SubjectHashOld(), hash)
	}

	// 1. Installed in user CA store with exact SHA-256 match
	runnerUser := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		switch {
		case strings.Contains(cmd, "am get-current-user"):
			return "0\n", nil
		case strings.Contains(cmd, "ro.build.version.sdk"):
			return "34\n", nil
		case strings.Contains(cmd, "ls -1 /data/misc/user/0/cacerts-added"):
			return hash + ".0\n", nil
		case strings.Contains(cmd, "cat /data/misc/user/0/cacerts-added/"+hash+".0"):
			return string(ca.GetCACertPEM()), nil
		default:
			return "No such file or directory", errors.New("exit 1")
		}
	}
	st := checkDeviceCAStatusWithRunner(context.Background(), mockAdbCAOutput(runnerUser), "SER_1", hash, ca.SHA256Hex())
	if !st.Installed || st.Location != "user" || st.SDKInt != 34 {
		t.Fatalf("expected user-installed CA status, got %+v", st)
	}

	// 2. Hash collision with a different cert (different SHA-256) must NOT report installed!
	runnerCollision := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		switch {
		case strings.Contains(cmd, "am get-current-user"):
			return "0\n", nil
		case strings.Contains(cmd, "ro.build.version.sdk"):
			return "34\n", nil
		case strings.Contains(cmd, "ls -1 /data/misc/user/0/cacerts-added"):
			return hash + ".0\n", nil
		case strings.Contains(cmd, "cat /data/misc/user/0/cacerts-added/"+hash+".0"):
			return string(otherCA.GetCACertPEM()), nil
		default:
			return "No such file or directory", errors.New("exit 1")
		}
	}
	stCol := checkDeviceCAStatusWithRunner(context.Background(), mockAdbCAOutput(runnerCollision), "SER_1", hash, ca.SHA256Hex())
	if stCol.Installed || stCol.Location != "none" {
		t.Fatalf("expected hash collision with wrong SHA-256 to report not installed, got %+v", stCol)
	}

	// 3. Installed in Android 14+ Conscrypt system store
	runnerSystem := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		switch {
		case strings.Contains(cmd, "ls -1 /apex/com.android.conscrypt/cacerts"):
			return hash + ".0\n", nil
		case strings.Contains(cmd, "cat /apex/com.android.conscrypt/cacerts/"+hash+".0"):
			return string(ca.GetCACertPEM()), nil
		default:
			return "No such file or directory", errors.New("exit 1")
		}
	}
	stSys := checkDeviceCAStatusWithRunner(context.Background(), mockAdbCAOutput(runnerSystem), "SER_1", hash, ca.SHA256Hex())
	if !stSys.Installed || stSys.Location != "system" {
		t.Fatalf("expected system-installed CA status, got %+v", stSys)
	}

	// 4. Permission denied on user store directories -> "unknown" (not falsely "none")
	runnerDenied := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		if strings.Contains(cmd, "ls -1") {
			return "ls: Permission denied", errors.New("exit 1")
		}
		return "0\n", nil
	}
	stUnknown := checkDeviceCAStatusWithRunner(context.Background(), mockAdbCAOutput(runnerDenied), "SER_1", hash, ca.SHA256Hex())
	if stUnknown.Installed || stUnknown.Location != "unknown" {
		t.Fatalf("expected unknown location on permission denied, got %+v", stUnknown)
	}
}

func TestCheckDeviceCAStatusKeepsUnreadableStoreUnknown(t *testing.T) {
	ca := generateTestCA(t, "ADB Tool Root CA")
	hash := ca.SubjectHashOld()
	for _, denyListing := range []bool{true, false} {
		t.Run(fmt.Sprintf("deny-listing-%t", denyListing), func(t *testing.T) {
			run := mockAdbCAOutput(func(_ context.Context, args ...string) (string, error) {
				command := strings.Join(args, " ")
				switch {
				case strings.Contains(command, "am get-current-user"):
					return "10", nil
				case strings.Contains(command, "getprop ro.build.version.sdk"):
					return "34", nil
				case strings.Contains(command, "ls -1 /data/misc/user/10/cacerts-added") && !denyListing:
					return hash + ".0", nil
				case strings.Contains(command, "/data/misc/user/10/cacerts-added"):
					return "Permission denied", errors.New("adb shell exited with error")
				default:
					return "No such file or directory", errors.New("adb shell exited with error")
				}
			})
			got := checkDeviceCAStatusWithRunner(context.Background(), run, "SER", hash, ca.SHA256Hex())
			if got.Installed || got.Location != "unknown" || got.UserID != "10" {
				t.Fatalf("expected unknown for unreadable current user's certificate store, got %+v", got)
			}
		})
	}
}

func TestCheckDeviceCAStatusUsesOnlyActiveSystemStore(t *testing.T) {
	ca := generateTestCA(t, "ADB Tool Root CA")
	hash := ca.SubjectHashOld()
	runner := mockAdbCAOutput(func(_ context.Context, args ...string) (string, error) {
		command := strings.Join(args, " ")
		switch {
		case strings.Contains(command, "am get-current-user"):
			return "0", nil
		case strings.Contains(command, "getprop ro.build.version.sdk"):
			return "34", nil
		case strings.Contains(command, "ls -1 "+androidApexCADir):
			return "ffffffff.0", nil
		case strings.Contains(command, androidSystemCADir):
			t.Fatalf("inactive system CA store must not be read: %s", command)
		}
		return "No such file or directory", errors.New("adb shell exited with error")
	})
	status := checkDeviceCAStatusWithRunner(context.Background(), runner, "SER", hash, ca.SHA256Hex())
	if status.Installed || status.Location != "none" {
		t.Fatalf("expected no matching CA in the active store, got %+v", status)
	}
}

func TestCheckDeviceCAStatusReadsRawDERAndOnlyCertificateFileNames(t *testing.T) {
	key := ed25519.NewKeyFromSeed(make([]byte, ed25519.SeedSize))
	cert := &x509.Certificate{
		Subject:   pkix.Name{CommonName: "DER CA"},
		NotBefore: time.Unix(0, 0), NotAfter: time.Unix(1<<30, 0),
		IsCA: true, BasicConstraintsValid: true,
	}
	var der []byte
	for i := int64(1); i <= 1000; i++ {
		cert.SerialNumber = big.NewInt(i)
		data, err := x509.CreateCertificate(rand.Reader, cert, cert, key.Public(), key)
		if err != nil {
			t.Fatal(err)
		}
		if strings.TrimSpace(string(data)) != string(data) {
			der = data
			break
		}
	}
	if der == nil {
		t.Fatal("failed to generate a DER certificate ending in whitespace")
	}
	const hash = "1234abcd"
	run := func(_ context.Context, args ...string) ([]byte, error) {
		command := strings.Join(args, " ")
		switch {
		case strings.Contains(command, "am get-current-user"):
			return []byte("0"), nil
		case strings.Contains(command, "ls -1 "+androidApexCADir):
			return []byte(hash + ".backup\n" + hash + ".0\n"), nil
		case strings.Contains(command, "shell -T cat "+androidApexCADir+"/"+hash+".0"):
			return der, nil
		case strings.Contains(command, "cat "):
			t.Fatalf("unexpected certificate read: %s", command)
		}
		return nil, nil
	}
	fingerprint := sha256.Sum256(der)
	status := checkDeviceCAStatusWithRunner(context.Background(), run, "SER", hash, hex.EncodeToString(fingerprint[:]))
	if !status.Installed || status.Location != "system" {
		t.Fatalf("expected the exact DER bytes to match, got %+v", status)
	}
}

func TestPushAndOpenCAInstallerRejectsSecondaryOrUnknownUserBeforePush(t *testing.T) {
	for _, user := range []string{"10", "unknown"} {
		t.Run(user, func(t *testing.T) {
			run := mockAdbCAOutput(func(_ context.Context, args ...string) (string, error) {
				if strings.Join(args, " ") != "-s SER shell am get-current-user" {
					t.Fatalf("must check user before any device mutation: %v", args)
				}
				return user, nil
			})
			result, err := pushAndOpenCAInstallerWithRunner(context.Background(), run, "SER", []byte("test certificate"), "", "", true)
			if err == nil || result.OK || result.SettingsOpened {
				t.Fatalf("expected push to be rejected, got %+v, %v", result, err)
			}
			if user == "10" && !errors.Is(err, errUnsupportedCAPushUser) {
				t.Fatalf("expected unsupported user error, got %v", err)
			}
		})
	}
}

func TestPushAndOpenCAInstallerPushesCertAndSelectsIntentBySDK(t *testing.T) {
	ca := generateTestCA(t, "ADB Tool Push CA")
	pemBytes := ca.GetCACertPEM()
	hash := ca.SubjectHashOld()

	// Android 14 (SDK 34): pushes cert, broadcasts media scan, opens SECURITY_SETTINGS (not credentials.INSTALL)
	var pushedBytes []byte
	var cmds34 []string
	runner34 := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		cmds34 = append(cmds34, cmd)
		if len(args) >= 5 && args[2] == "push" {
			data, err := os.ReadFile(args[3])
			if err != nil {
				return "", err
			}
			pushedBytes = data
			if args[4] != androidCARemotePath {
				t.Fatalf("unexpected remote path %q", args[4])
			}
			return "1 file pushed", nil
		}
		switch {
		case strings.Contains(cmd, "ro.build.version.sdk"):
			return "34\n", nil
		case strings.Contains(cmd, "am get-current-user"):
			return "0\n", nil
		case strings.Contains(cmd, "ls -1"):
			return "No such file or directory", errors.New("exit 1")
		case strings.Contains(cmd, "am start --user 0 -a android.settings.SECURITY_SETTINGS"):
			return "Starting: Intent { act=android.settings.SECURITY_SETTINGS }\n", nil
		default:
			return "", nil
		}
	}

	res, err := pushAndOpenCAInstallerWithRunner(context.Background(), mockAdbCAOutput(runner34), "SER_34", pemBytes, hash, ca.SHA256Hex(), true)
	if err != nil {
		t.Fatalf("pushAndOpenCAInstallerWithRunner SDK 34 failed: %v", err)
	}
	if !res.OK || !res.SettingsOpened || res.OpenedAction != "android.settings.SECURITY_SETTINGS" {
		t.Fatalf("unexpected SDK 34 push result: %+v", res)
	}
	if string(pushedBytes) != string(pemBytes) {
		t.Fatalf("pushed PEM bytes did not match active CA")
	}
	if strings.Contains(strings.Join(cmds34, "\n"), "android.credentials.INSTALL") {
		t.Fatalf("SDK 34 should not call android.credentials.INSTALL, cmds=%v", cmds34)
	}
	if !strings.Contains(strings.Join(cmds34, "\n"), "am broadcast --user 0") {
		t.Fatalf("media scan should run for the same user as the settings activity, cmds=%v", cmds34)
	}

	// Android 10 (SDK 29): tries android.credentials.INSTALL first
	runner29 := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		switch {
		case strings.Contains(cmd, "ro.build.version.sdk"):
			return "29\n", nil
		case strings.Contains(cmd, "am get-current-user"):
			return "0\n", nil
		case strings.Contains(cmd, "ls -1"):
			return "No such file or directory", errors.New("exit 1")
		case strings.Contains(cmd, "am start --user 0 -a android.credentials.INSTALL"):
			return "Starting: Intent { act=android.credentials.INSTALL }\n", nil
		default:
			return "", nil
		}
	}
	res29, err := pushAndOpenCAInstallerWithRunner(context.Background(), mockAdbCAOutput(runner29), "SER_29", pemBytes, hash, ca.SHA256Hex(), true)
	if err != nil {
		t.Fatalf("pushAndOpenCAInstallerWithRunner SDK 29 failed: %v", err)
	}
	if !res29.SettingsOpened || res29.OpenedAction != "android.credentials.INSTALL" {
		t.Fatalf("expected SDK 29 to open android.credentials.INSTALL, got %+v", res29)
	}
}

func TestHandleProxyAdbCAEndpointsRejectInvalidRequests(t *testing.T) {
	s := newTestProxyServer(t)

	// Missing serial -> 400
	w := httptest.NewRecorder()
	s.handleProxyAdbCAStatus(w, httptest.NewRequest(http.MethodGet, "/api/proxy/adb/ca/status", nil))
	if w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for missing serial, got %d", w.Code)
	}

	// iOS serial -> 400
	w2 := httptest.NewRecorder()
	s.handleProxyAdbCAPush(w2, httptest.NewRequest(http.MethodPost, "/api/proxy/adb/ca/push", strings.NewReader(`{"serial":"ios:00008110"}`)))
	if w2.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for iOS serial, got %d", w2.Code)
	}
}
