package server

import (
	"context"
	"fmt"
	"regexp"
	"strings"
	"time"
)

var (
	installPkgRe          = regexp.MustCompile(`Package\s+(\S+)`)
	validPkgNameRe        = regexp.MustCompile(`^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$`)
	validAndroidUserIDRe  = regexp.MustCompile(`^\d+$`)
	resumedActivityUserRe = regexp.MustCompile(`(?:topResumedActivity|mResumedActivity|ResumedActivity)[^}\n]*\su(\d+)\s+([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)/[^\s}]+`)
	resumedActivityRe     = regexp.MustCompile(`(?:topResumedActivity|mResumedActivity|ResumedActivity)[^}\n]*\s([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)/[^\s}]+`)
	focusedWindowUserRe   = regexp.MustCompile(`(?:mCurrentFocus|mFocusedApp)[^}\n]*\su(\d+)\s+([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)/[^\s}]+`)
	focusedWindowRe       = regexp.MustCompile(`(?:mCurrentFocus|mFocusedApp)[^}\n]*\s([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)/[^\s}]+`)
	resolveComponentRe    = regexp.MustCompile(`^([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+/[^\s]+)$`)
)

func (m *AdbManager) InstalledPackages(serial string) ([]PackageInfo, error) {
	out, err := m.run("-s", serial, "shell", "pm", "list", "packages", "-f")
	if err != nil {
		out, err = m.run("-s", serial, "shell", "pm", "list", "packages")
		if err != nil {
			return nil, err
		}
		lines := strings.Split(out, "\n")
		var packages []PackageInfo
		for _, line := range lines {
			line = strings.TrimSpace(line)
			if !strings.HasPrefix(line, "package:") {
				continue
			}
			pkgName := strings.TrimPrefix(line, "package:")
			packages = append(packages, PackageInfo{
				PackageName: pkgName,
				SourceDir:   "",
			})
		}
		return packages, nil
	}

	lines := strings.Split(out, "\n")
	var packages []PackageInfo
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "package:") {
			continue
		}
		content := strings.TrimPrefix(line, "package:")
		idx := strings.LastIndex(content, "=")
		if idx < 0 {
			continue
		}
		sourceDir := content[:idx]
		pkgName := content[idx+1:]
		packages = append(packages, PackageInfo{
			PackageName: pkgName,
			SourceDir:   sourceDir,
		})
	}
	return packages, nil
}

func (m *AdbManager) UninstallPackage(serial, packageName string) error {
	_, err := m.run("-s", serial, "uninstall", packageName)
	return err
}

func (m *AdbManager) InstallPackage(serial, apkPath string) (string, error) {
	return m.InstallPackageContext(context.Background(), serial, apkPath)
}

func (m *AdbManager) InstallPackageContext(ctx context.Context, serial, apkPath string) (string, error) {
	output, err := m.runRawContext(ctx, "-s", serial, "install", "-r", "-d", apkPath)
	if err == nil {
		return output, nil
	}

	if ctx.Err() != nil || !strings.Contains(output, "INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
		return output, err
	}

	pkg := extractPackageFromInstallError(output)
	if pkg == "" {
		return output, fmt.Errorf("签名不一致，但无法解析包名\n%s", output)
	}

	uninstallOut, uninstallErr := m.runRawContext(ctx, "-s", serial, "uninstall", pkg)
	if uninstallErr != nil {
		return output, fmt.Errorf("签名不一致，卸载旧版本(%s)也失败: %s\n原错误: %s", pkg, uninstallOut, output)
	}

	output, err = m.runRawContext(ctx, "-s", serial, "install", apkPath)
	if err != nil {
		return output, fmt.Errorf("已卸载旧版本(%s)，但安装新版本仍然失败: %s", pkg, output)
	}

	return "已卸载旧版本(" + pkg + ")并重新安装成功\n" + output, nil
}

func extractPackageFromInstallError(output string) string {
	m := installPkgRe.FindStringSubmatch(output)
	if len(m) > 1 {
		return m[1]
	}
	return ""
}

func isValidAndroidPackageName(pkg string) bool {
	return validPkgNameRe.MatchString(strings.TrimSpace(pkg))
}

func isSystemLauncherOrUI(pkg string) bool {
	lower := strings.ToLower(strings.TrimSpace(pkg))
	if lower == "" || lower == "android" || lower == "com.android.systemui" {
		return true
	}
	exactBlocked := []string{
		"com.google.android.apps.nexuslauncher",
		"com.miui.home",
		"com.sec.android.app.launcher",
		"com.huawei.android.launcher",
		"com.hihonor.android.launcher",
		"com.oppo.launcher",
		"com.coloros.launcher",
		"com.bbk.launcher2",
		"com.oneplus.launcher",
		"com.transsion.xlauncher",
		"com.motorola.launcher3",
		"com.android.launcher",
		"com.android.launcher2",
		"com.android.launcher3",
	}
	for _, b := range exactBlocked {
		if lower == b {
			return true
		}
	}
	return strings.HasPrefix(lower, "com.android.launcher")
}

// foregroundAppInfo captures the foreground Android package name and its Android user ID
// (e.g. "0" for primary user, "10" for work profile, or "" if not present in dumpsys output).
type foregroundAppInfo struct {
	PackageName string
	UserID      string
}

// parseForegroundApp extracts the currently resumed/focused Android package name and user ID
// from `dumpsys activity activities` or `dumpsys window` output across Android 7–15.
// Matches that include an explicit u<userId> take precedence over lines missing user ID.
func parseForegroundApp(dumpsysOut string) foregroundAppInfo {
	lines := strings.Split(dumpsysOut, "\n")
	var fallback foregroundAppInfo
	for _, line := range lines {
		if m := resumedActivityUserRe.FindStringSubmatch(line); len(m) > 2 {
			if pkg := strings.TrimSpace(m[2]); isValidAndroidPackageName(pkg) {
				return foregroundAppInfo{PackageName: pkg, UserID: strings.TrimSpace(m[1])}
			}
		}
		if fallback.PackageName == "" {
			if m := resumedActivityRe.FindStringSubmatch(line); len(m) > 1 {
				if pkg := strings.TrimSpace(m[1]); isValidAndroidPackageName(pkg) {
					fallback = foregroundAppInfo{PackageName: pkg}
				}
			}
		}
	}
	for _, line := range lines {
		if m := focusedWindowUserRe.FindStringSubmatch(line); len(m) > 2 {
			if pkg := strings.TrimSpace(m[2]); isValidAndroidPackageName(pkg) {
				if fallback.PackageName == "" || fallback.PackageName == pkg {
					return foregroundAppInfo{PackageName: pkg, UserID: strings.TrimSpace(m[1])}
				}
			}
		}
		if fallback.PackageName == "" {
			if m := focusedWindowRe.FindStringSubmatch(line); len(m) > 1 {
				if pkg := strings.TrimSpace(m[1]); isValidAndroidPackageName(pkg) {
					fallback = foregroundAppInfo{PackageName: pkg}
				}
			}
		}
	}
	return fallback
}

// parseForegroundPackage extracts the currently resumed/focused Android package name
// from `dumpsys activity activities` or `dumpsys window` output across Android 7–15.
func parseForegroundPackage(dumpsysOut string) string {
	return parseForegroundApp(dumpsysOut).PackageName
}

// parseResolvedLauncherComponent extracts `pkg/activity` from `cmd package resolve-activity --brief <pkg>`.
func parseResolvedLauncherComponent(output string) string {
	for _, raw := range strings.Split(output, "\n") {
		line := strings.TrimSpace(raw)
		if m := resolveComponentRe.FindStringSubmatch(line); len(m) > 1 {
			return m[1]
		}
	}
	return ""
}

func parseAndroidUserID(output string) string {
	for _, raw := range strings.Split(output, "\n") {
		line := strings.TrimSpace(raw)
		if validAndroidUserIDRe.MatchString(line) {
			return line
		}
	}
	return ""
}

type adbRawRunner func(ctx context.Context, args ...string) (string, error)

func detectForegroundAppWithRunner(ctx context.Context, serial string, run adbRawRunner) (foregroundAppInfo, error) {
	var best foregroundAppInfo
	var firstErr error

	queries := [][]string{
		{"-s", serial, "shell", "dumpsys", "activity", "activities"},
		{"-s", serial, "shell", "dumpsys", "window", "displays"},
		{"-s", serial, "shell", "dumpsys", "window"},
	}

	for i, args := range queries {
		out, err := run(ctx, args...)
		if err != nil {
			if i == 0 {
				firstErr = err
			}
			continue
		}
		info := parseForegroundApp(out)
		if info.PackageName == "" {
			continue
		}
		if best.PackageName == "" {
			best = info
		} else if best.UserID == "" && info.UserID != "" && info.PackageName == best.PackageName {
			best.UserID = info.UserID
		}
		// Only return early once BOTH package name and Android user ID are known;
		// otherwise continue querying window dumpsys so work-profile user IDs (e.g. u10)
		// are not missed and misattributed to user 0.
		if best.PackageName != "" && best.UserID != "" {
			return best, nil
		}
	}

	if best.PackageName != "" {
		return best, nil
	}
	if firstErr != nil {
		return foregroundAppInfo{}, fmt.Errorf("detect foreground app failed: %w", firstErr)
	}
	return foregroundAppInfo{}, fmt.Errorf("could not detect foreground app (screen may be locked)")
}

// DetectForegroundPackage queries the Android device for the active foreground app package name.
func (m *AdbManager) DetectForegroundPackage(ctx context.Context, serial string) (string, error) {
	info, err := detectForegroundAppWithRunner(ctx, serial, m.runRawContext)
	if err != nil {
		return "", err
	}
	return info.PackageName, nil
}

// RestartForegroundApp force-stops and relaunches either [optionalPkg] or the current foreground app
// so newly configured HTTP proxy and CA settings take effect immediately.
func (m *AdbManager) RestartForegroundApp(ctx context.Context, serial, optionalPkg string) (pkg string, component string, err error) {
	return restartForegroundAppWithRunner(ctx, serial, optionalPkg, m.runRawContext, 250*time.Millisecond)
}

func restartForegroundAppWithRunner(
	ctx context.Context,
	serial, optionalPkg string,
	run adbRawRunner,
	stopSettleDelay time.Duration,
) (pkg string, component string, err error) {
	pkg = strings.TrimSpace(optionalPkg)
	userID := ""
	autoDetected := pkg == ""
	if autoDetected {
		info, detectErr := detectForegroundAppWithRunner(ctx, serial, run)
		if detectErr != nil {
			return "", "", detectErr
		}
		pkg = info.PackageName
		userID = info.UserID
	}
	if !isValidAndroidPackageName(pkg) {
		return "", "", fmt.Errorf("invalid package name: %q", pkg)
	}
	if pkg == "android" || pkg == "com.android.systemui" || (autoDetected && isSystemLauncherOrUI(pkg)) {
		return "", "", fmt.Errorf("home screen or system UI (%s) is in foreground; open the target app first", pkg)
	}

	// Scope force-stop & launch to a specific Android user so work-profile / secondary-user
	// copies do not affect personal-profile apps (and vice versa). If we cannot determine
	// the target user ID, abort rather than running an unscoped `am force-stop` across all users.
	if userID == "" {
		if curOut, curErr := run(ctx, "-s", serial, "shell", "am", "get-current-user"); curErr == nil {
			userID = parseAndroidUserID(curOut)
		}
	}
	if userID == "" {
		return "", "", fmt.Errorf("could not determine Android user ID for %s; aborting restart to avoid stopping apps in other users or work profiles", pkg)
	}

	stopArgs := []string{"-s", serial, "shell", "am", "force-stop", "--user", userID, pkg}
	if out, stopErr := run(ctx, stopArgs...); stopErr != nil {
		return "", "", fmt.Errorf("force-stop %s failed: %w (out: %s)", pkg, stopErr, strings.TrimSpace(out))
	}

	if stopSettleDelay > 0 {
		select {
		case <-ctx.Done():
			return "", "", ctx.Err()
		case <-time.After(stopSettleDelay):
		}
	}

	// Prefer `cmd package resolve-activity --user <id> --brief` + `am start --user <id> -n` (clean on Android 8-15).
	resolveArgs := []string{"-s", serial, "shell", "cmd", "package", "resolve-activity", "--user", userID, "--brief", pkg}
	resolveOut, rErr := run(ctx, resolveArgs...)
	if rErr == nil {
		if comp := parseResolvedLauncherComponent(resolveOut); comp != "" {
			startArgs := []string{"-s", serial, "shell", "am", "start", "--user", userID, "-n", comp}
			if startOut, sErr := run(ctx, startArgs...); sErr == nil && !strings.Contains(startOut, "Error:") {
				return pkg, comp, nil
			}
		}
	}

	// User-scoped launcher intent fallback (supports work profile / secondary users without touching user 0).
	intentArgs := []string{"-s", serial, "shell", "am", "start", "--user", userID, "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", "-p", pkg}
	intentOut, intentErr := run(ctx, intentArgs...)
	if intentErr == nil && !strings.Contains(intentOut, "Error:") {
		return pkg, "", nil
	}

	// Monkey does not support --user; only use it as a last resort for primary user 0.
	if userID == "0" {
		monkeyOut, mErr := run(ctx, "-s", serial, "shell", "monkey", "-p", pkg, "-c", "android.intent.category.LAUNCHER", "1")
		if mErr == nil {
			return pkg, "", nil
		}
		return pkg, "", fmt.Errorf("relaunch %s failed: %w (out: %s)", pkg, mErr, strings.TrimSpace(monkeyOut))
	}

	if intentErr != nil {
		return pkg, "", fmt.Errorf("relaunch %s for user %s failed: %w (out: %s)", pkg, userID, intentErr, strings.TrimSpace(intentOut))
	}
	return pkg, "", fmt.Errorf("relaunch %s for user %s failed: %s", pkg, userID, strings.TrimSpace(intentOut))
}
