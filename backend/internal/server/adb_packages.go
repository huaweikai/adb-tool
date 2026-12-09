package server

import (
	"context"
	"fmt"
	"regexp"
	"strings"
	"time"
)

var (
	installPkgRe        = regexp.MustCompile(`Package\s+(\S+)`)
	validPkgNameRe      = regexp.MustCompile(`^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z0-9_]+)+$`)
	resumedActivityRe   = regexp.MustCompile(`(?:topResumedActivity|mResumedActivity|ResumedActivity)[^}\n]*\s([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)/[^\s}]+`)
	focusedWindowRe     = regexp.MustCompile(`(?:mCurrentFocus|mFocusedApp)[^}\n]*\s([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+)/[^\s}]+`)
	resolveComponentRe  = regexp.MustCompile(`^([a-zA-Z][a-zA-Z0-9_]*(?:\.[a-zA-Z0-9_]+)+/[^\s]+)$`)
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

// parseForegroundPackage extracts the currently resumed/focused Android package name
// from `dumpsys activity activities` or `dumpsys window` output across Android 7–15.
func parseForegroundPackage(dumpsysOut string) string {
	for _, line := range strings.Split(dumpsysOut, "\n") {
		if m := resumedActivityRe.FindStringSubmatch(line); len(m) > 1 {
			if pkg := strings.TrimSpace(m[1]); isValidAndroidPackageName(pkg) {
				return pkg
			}
		}
	}
	for _, line := range strings.Split(dumpsysOut, "\n") {
		if m := focusedWindowRe.FindStringSubmatch(line); len(m) > 1 {
			if pkg := strings.TrimSpace(m[1]); isValidAndroidPackageName(pkg) {
				return pkg
			}
		}
	}
	return ""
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

// DetectForegroundPackage queries the Android device for the active foreground app package name.
func (m *AdbManager) DetectForegroundPackage(ctx context.Context, serial string) (string, error) {
	out, err := m.runRawContext(ctx, "-s", serial, "shell", "dumpsys", "activity", "activities")
	if err == nil {
		if pkg := parseForegroundPackage(out); pkg != "" {
			return pkg, nil
		}
	}
	winOut, winErr := m.runRawContext(ctx, "-s", serial, "shell", "dumpsys", "window", "displays")
	if winErr == nil {
		if pkg := parseForegroundPackage(winOut); pkg != "" {
			return pkg, nil
		}
	}
	winOut2, winErr2 := m.runRawContext(ctx, "-s", serial, "shell", "dumpsys", "window")
	if winErr2 == nil {
		if pkg := parseForegroundPackage(winOut2); pkg != "" {
			return pkg, nil
		}
	}
	if err != nil {
		return "", fmt.Errorf("detect foreground app failed: %w", err)
	}
	return "", fmt.Errorf("could not detect foreground app (screen may be locked)")
}

// RestartForegroundApp force-stops and relaunches either [optionalPkg] or the current foreground app
// so newly configured HTTP proxy and CA settings take effect immediately.
func (m *AdbManager) RestartForegroundApp(ctx context.Context, serial, optionalPkg string) (pkg string, component string, err error) {
	pkg = strings.TrimSpace(optionalPkg)
	autoDetected := pkg == ""
	if autoDetected {
		pkg, err = m.DetectForegroundPackage(ctx, serial)
		if err != nil {
			return "", "", err
		}
	}
	if !isValidAndroidPackageName(pkg) {
		return "", "", fmt.Errorf("invalid package name: %q", pkg)
	}
	if pkg == "android" || pkg == "com.android.systemui" || (autoDetected && isSystemLauncherOrUI(pkg)) {
		return "", "", fmt.Errorf("home screen or system UI (%s) is in foreground; open the target app first", pkg)
	}

	if out, stopErr := m.runRawContext(ctx, "-s", serial, "shell", "am", "force-stop", pkg); stopErr != nil {
		return "", "", fmt.Errorf("force-stop %s failed: %w (out: %s)", pkg, stopErr, strings.TrimSpace(out))
	}

	select {
	case <-ctx.Done():
		return "", "", ctx.Err()
	case <-time.After(250 * time.Millisecond):
	}

	// Prefer `cmd package resolve-activity --brief` + `am start -n` (clean on Android 8-15).
	resolveOut, rErr := m.runRawContext(ctx, "-s", serial, "shell", "cmd", "package", "resolve-activity", "--brief", pkg)
	if rErr == nil {
		if comp := parseResolvedLauncherComponent(resolveOut); comp != "" {
			if startOut, sErr := m.runRawContext(ctx, "-s", serial, "shell", "am", "start", "-n", comp); sErr == nil && !strings.Contains(startOut, "Error:") {
				return pkg, comp, nil
			}
		}
	}

	// Fallback to monkey launcher intent for older Android versions or OEM quirks.
	monkeyOut, mErr := m.runRawContext(ctx, "-s", serial, "shell", "monkey", "-p", pkg, "-c", "android.intent.category.LAUNCHER", "1")
	if mErr != nil {
		return pkg, "", fmt.Errorf("relaunch %s failed: %w (out: %s)", pkg, mErr, strings.TrimSpace(monkeyOut))
	}
	return pkg, "", nil
}
