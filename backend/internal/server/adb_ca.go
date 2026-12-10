package server

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"
)

const (
	androidCAFileName   = "adb_tool_ca.crt"
	androidCARemotePath = "/sdcard/Download/" + androidCAFileName
	androidSystemCADir  = "/system/etc/security/cacerts"
	androidApexCADir    = "/apex/com.android.conscrypt/cacerts"
)

var (
	validSubjectHashRe       = regexp.MustCompile(`^[0-9a-f]{8}$`)
	validCAFileNameRe        = regexp.MustCompile(`^[0-9a-f]{8}\.[0-9]+$`)
	errUnsupportedCAPushUser = errors.New("ADB CA push requires Android user 0; switch to the system user or download the certificate from mitm.it")
)

// AdbCAStatus reports whether the currently active proxy CA certificate is installed
// on a connected Android device.
type AdbCAStatus struct {
	Installed   bool   `json:"installed"`
	Location    string `json:"location"` // "user" | "system" | "none" | "unknown"
	SubjectHash string `json:"subjectHash"`
	UserID      string `json:"userId,omitempty"`
	SDKInt      int    `json:"sdkInt,omitempty"`
}

// AdbCAPushResult summarizes pushing the proxy CA certificate to an Android device
// and opening the system certificate/security settings screen.
type AdbCAPushResult struct {
	OK             bool        `json:"ok"`
	RemotePath     string      `json:"remotePath"`
	FileName       string      `json:"fileName"`
	SubjectHash    string      `json:"subjectHash"`
	SDKInt         int         `json:"sdkInt,omitempty"`
	SettingsOpened bool        `json:"settingsOpened"`
	OpenedAction   string      `json:"openedAction,omitempty"`
	CAStatus       AdbCAStatus `json:"caStatus"`
}

func parseAndroidSDKInt(raw string) int {
	n, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || n <= 0 {
		return 0
	}
	return n
}

func certContentMatchesSHA256(content []byte, want [sha256.Size]byte) bool {
	if sha256.Sum256(content) == want {
		return true
	}
	for len(content) > 0 {
		blk, next := pem.Decode(content)
		if blk == nil {
			break
		}
		if blk.Type == "CERTIFICATE" && sha256.Sum256(blk.Bytes) == want {
			return true
		}
		content = next
	}
	return false
}

func isShellNotFound(out string) bool {
	lower := strings.ToLower(out)
	return strings.Contains(lower, "no such file or directory") ||
		strings.Contains(lower, "does not exist")
}

func isAmStartFailure(out string) bool {
	lower := strings.ToLower(out)
	return strings.Contains(lower, "error:") ||
		strings.Contains(lower, "securityexception") ||
		strings.Contains(lower, "activity not found") ||
		strings.Contains(lower, "unable to resolve intent") ||
		strings.Contains(lower, "exception occurred")
}

type adbCmdRunner func(ctx context.Context, args ...string) ([]byte, error)

func listCADir(ctx context.Context, run adbCmdRunner, serial, dir string) (string, error) {
	out, err := run(ctx, "-s", serial, "shell", "ls", "-1", dir)
	if err != nil && isShellNotFound(string(out)) {
		return "", os.ErrNotExist
	}
	return strings.TrimSpace(string(out)), err
}

func findCAInListing(ctx context.Context, run adbCmdRunner, serial, dir, listing, subjectHash string, fingerprint [sha256.Size]byte) (found bool, readable bool) {
	prefix := subjectHash + "."
	readable = true
	for _, rawLine := range strings.Split(listing, "\n") {
		name := strings.TrimSpace(rawLine)
		if !strings.HasPrefix(name, prefix) || !validCAFileNameRe.MatchString(name) {
			continue
		}
		content, err := run(ctx, "-s", serial, "shell", "-T", "cat", dir+"/"+name)
		if err != nil {
			readable = false
		} else if certContentMatchesSHA256(content, fingerprint) {
			return true, true
		}
	}
	return false, readable
}

// CheckDeviceCAStatus inspects Android's system and user CA stores for the active proxy CA.
func (m *AdbManager) CheckDeviceCAStatus(ctx context.Context, serial, subjectHash, expectedSHA256Hex string) AdbCAStatus {
	return checkDeviceCAStatusWithRunner(ctx, m.runOutContext, serial, subjectHash, expectedSHA256Hex)
}

func currentAndroidCAUser(ctx context.Context, run adbCmdRunner, serial string) (string, error) {
	out, err := run(ctx, "-s", serial, "shell", "am", "get-current-user")
	if err != nil {
		return "", fmt.Errorf("read current Android user: %w", err)
	}
	userID := strings.TrimSpace(string(out))
	if !validAndroidUserIDRe.MatchString(userID) {
		return "", errors.New("could not determine the current Android user")
	}
	return userID, nil
}

func checkDeviceCAStatusWithRunner(ctx context.Context, run adbCmdRunner, serial, subjectHash, expectedSHA256Hex string) AdbCAStatus {
	userID, _ := currentAndroidCAUser(ctx, run, serial)
	return checkCAStatusForUser(ctx, run, serial, userID, subjectHash, expectedSHA256Hex)
}

func checkCAStatusForUser(ctx context.Context, run adbCmdRunner, serial, userID, subjectHash, expectedSHA256Hex string) AdbCAStatus {
	status := AdbCAStatus{
		Location:    "unknown",
		SubjectHash: strings.ToLower(strings.TrimSpace(subjectHash)),
		UserID:      userID,
	}
	decoded, err := hex.DecodeString(strings.TrimSpace(expectedSHA256Hex))
	if err != nil || len(decoded) != sha256.Size || !validSubjectHashRe.MatchString(status.SubjectHash) {
		return status
	}
	fingerprint := [sha256.Size]byte(decoded)
	if sdkOut, err := run(ctx, "-s", serial, "shell", "getprop", "ro.build.version.sdk"); err == nil {
		status.SDKInt = parseAndroidSDKInt(string(sdkOut))
	}

	// Standard Android uses the Conscrypt APEX store when populated, otherwise the
	// classic store. An inaccessible APEX listing is not proof that it is empty.
	systemDir := androidApexCADir
	systemFiles, systemErr := listCADir(ctx, run, serial, systemDir)
	if errors.Is(systemErr, os.ErrNotExist) || (systemErr == nil && systemFiles == "") {
		systemDir = androidSystemCADir
		systemFiles, systemErr = listCADir(ctx, run, serial, systemDir)
	}
	systemReadable := errors.Is(systemErr, os.ErrNotExist)
	if systemErr == nil {
		found, readable := findCAInListing(ctx, run, serial, systemDir, systemFiles, status.SubjectHash, fingerprint)
		if found {
			status.Installed = true
			status.Location = "system"
			return status
		}
		systemReadable = readable
	}
	if userID == "" {
		return status
	}

	userDir := fmt.Sprintf("/data/misc/user/%s/cacerts-added", userID)
	userFiles, userErr := listCADir(ctx, run, serial, userDir)
	if userID == "0" && status.SDKInt > 0 && status.SDKInt < 24 && errors.Is(userErr, os.ErrNotExist) {
		userDir = "/data/misc/keychain/cacerts-added"
		userFiles, userErr = listCADir(ctx, run, serial, userDir)
	}
	userReadable := errors.Is(userErr, os.ErrNotExist)
	if userErr == nil {
		found, readable := findCAInListing(ctx, run, serial, userDir, userFiles, status.SubjectHash, fingerprint)
		if found {
			status.Installed = true
			status.Location = "user"
			return status
		}
		userReadable = readable
	}

	if systemReadable && userReadable {
		status.Location = "none"
	}
	return status
}

// PushAndOpenCAInstaller pushes [certPEM] to /sdcard/Download/adb_tool_ca.crt on [serial],
// notifies MediaStore, and optionally opens Android's certificate/security settings page.
func (m *AdbManager) PushAndOpenCAInstaller(
	ctx context.Context,
	serial string,
	certPEM []byte,
	subjectHash string,
	expectedSHA256Hex string,
	openSettings bool,
) (AdbCAPushResult, error) {
	return pushAndOpenCAInstallerWithRunner(ctx, m.runOutContext, serial, certPEM, subjectHash, expectedSHA256Hex, openSettings)
}

func pushAndOpenCAInstallerWithRunner(
	ctx context.Context,
	run adbCmdRunner,
	serial string,
	certPEM []byte,
	subjectHash string,
	expectedSHA256Hex string,
	openSettings bool,
) (AdbCAPushResult, error) {
	result := AdbCAPushResult{
		RemotePath:  androidCARemotePath,
		FileName:    androidCAFileName,
		SubjectHash: strings.ToLower(strings.TrimSpace(subjectHash)),
	}
	if len(certPEM) == 0 {
		return result, fmt.Errorf("CA certificate PEM is empty")
	}
	userID, err := currentAndroidCAUser(ctx, run, serial)
	if err != nil {
		return result, err
	}
	if userID != "0" {
		return result, fmt.Errorf("%w (current user: %s)", errUnsupportedCAPushUser, userID)
	}

	tmpFile, err := os.CreateTemp("", "adb_tool_ca_*.crt")
	if err != nil {
		return result, fmt.Errorf("create temp CA file: %w", err)
	}
	tmpPath := tmpFile.Name()
	defer os.Remove(tmpPath)

	if _, err := tmpFile.Write(certPEM); err != nil {
		_ = tmpFile.Close()
		return result, fmt.Errorf("write temp CA file: %w", err)
	}
	if err := tmpFile.Close(); err != nil {
		return result, fmt.Errorf("close temp CA file: %w", err)
	}

	// Best-effort ensure Download directory exists.
	_, _ = run(ctx, "-s", serial, "shell", "mkdir", "-p", "/sdcard/Download")

	if out, err := run(ctx, "-s", serial, "push", tmpPath, androidCARemotePath); err != nil {
		return result, fmt.Errorf("adb push CA cert failed: %w (out: %s)", err, strings.TrimSpace(string(out)))
	}

	// Best-effort MediaStore refresh so DocumentsUI immediately shows adb_tool_ca.crt in Downloads.
	_, _ = run(
		ctx, "-s", serial, "shell", "am", "broadcast", "--user", userID,
		"-a", "android.intent.action.MEDIA_SCANNER_SCAN_FILE",
		"-d", "file://"+androidCARemotePath,
	)

	caStatus := checkCAStatusForUser(ctx, run, serial, userID, subjectHash, expectedSHA256Hex)
	result.CAStatus = caStatus
	result.SDKInt = caStatus.SDKInt

	if openSettings {
		actions := []string{
			"android.settings.SECURITY_SETTINGS",
			"android.settings.SETTINGS",
		}
		if caStatus.SDKInt > 0 && caStatus.SDKInt <= 29 {
			actions = []string{
				"android.credentials.INSTALL",
				"android.settings.SECURITY_SETTINGS",
				"android.settings.SETTINGS",
			}
		}
		for _, action := range actions {
			out, err := run(ctx, "-s", serial, "shell", "am", "start", "--user", userID, "-a", action)
			if err == nil && !isAmStartFailure(string(out)) {
				result.SettingsOpened = true
				result.OpenedAction = action
				break
			}
		}
	}

	result.OK = true
	return result, nil
}
