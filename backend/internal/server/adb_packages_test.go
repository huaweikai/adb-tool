package server

import (
	"context"
	"fmt"
	"strings"
	"testing"
)

func TestParseForegroundAppExtractsUserID(t *testing.T) {
	cases := []struct {
		name     string
		output   string
		wantPkg  string
		wantUser string
	}{
		{
			name:     "work profile topResumedActivity",
			output:   "  topResumedActivity=ActivityRecord{7c5b219 u10 com.example.work/.MainActivity t456}\n",
			wantPkg:  "com.example.work",
			wantUser: "10",
		},
		{
			name:     "dual app mResumedActivity",
			output:   "  mResumedActivity: ActivityRecord{abc123 u999 com.tencent.mm/.ui.LauncherUI t789}\n",
			wantPkg:  "com.tencent.mm",
			wantUser: "999",
		},
		{
			name:     "primary user focused window fallback",
			output:   "  mCurrentFocus=Window{1234abc u0 com.example.shop/com.example.shop.HomeActivity}\n",
			wantPkg:  "com.example.shop",
			wantUser: "0",
		},
		{
			name:     "legacy output without user id",
			output:   "  mCurrentFocus=Window{1234abc com.example.legacy/.MainActivity}\n",
			wantPkg:  "com.example.legacy",
			wantUser: "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := parseForegroundApp(tc.output)
			if got.PackageName != tc.wantPkg || got.UserID != tc.wantUser {
				t.Fatalf("parseForegroundApp() = %+v, want pkg=%q user=%q", got, tc.wantPkg, tc.wantUser)
			}
		})
	}
}

func TestRestartForegroundAppScopesCommandsToDetectedWorkProfileUser(t *testing.T) {
	var commands []string
	runner := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		commands = append(commands, cmd)
		switch {
		case strings.Contains(cmd, "dumpsys activity activities"):
			return "  topResumedActivity=ActivityRecord{9a1b2c u10 com.example.work/.MainActivity t88}\n", nil
		case strings.Contains(cmd, "am force-stop --user 10 com.example.work"):
			return "", nil
		case strings.Contains(cmd, "cmd package resolve-activity --user 10 --brief com.example.work"):
			return "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true\ncom.example.work/.MainActivity\n", nil
		case strings.Contains(cmd, "am start --user 10 -n com.example.work/.MainActivity"):
			return "Starting: Intent { cmp=com.example.work/.MainActivity }\n", nil
		default:
			return "", fmt.Errorf("unexpected command: %s", cmd)
		}
	}

	pkg, comp, err := restartForegroundAppWithRunner(context.Background(), "SER_1", "", runner, 0)
	if err != nil {
		t.Fatalf("restartForegroundAppWithRunner failed: %v (cmds=%v)", err, commands)
	}
	if pkg != "com.example.work" || comp != "com.example.work/.MainActivity" {
		t.Fatalf("unexpected result pkg=%q comp=%q", pkg, comp)
	}
	if len(commands) != 4 {
		t.Fatalf("expected 4 adb commands, got %d: %v", len(commands), commands)
	}
}

func TestRestartForegroundAppWorkProfileDoesNotFallbackToUnscopedMonkey(t *testing.T) {
	var commands []string
	runner := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		commands = append(commands, cmd)
		switch {
		case strings.Contains(cmd, "dumpsys activity activities"):
			return "  topResumedActivity=ActivityRecord{9a1b2c u10 com.example.work/.MainActivity t88}\n", nil
		case strings.Contains(cmd, "am force-stop --user 10 com.example.work"):
			return "", nil
		case strings.Contains(cmd, "cmd package resolve-activity --user 10 --brief com.example.work"):
			return "No activity found", nil
		case strings.Contains(cmd, "am start --user 10 -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p com.example.work"):
			return "Starting: Intent { act=android.intent.action.MAIN cat=[android.intent.category.LAUNCHER] pkg=com.example.work }\n", nil
		default:
			return "", fmt.Errorf("unexpected command: %s", cmd)
		}
	}

	pkg, comp, err := restartForegroundAppWithRunner(context.Background(), "SER_1", "", runner, 0)
	if err != nil {
		t.Fatalf("expected user-scoped intent fallback to succeed, got err: %v (cmds=%v)", err, commands)
	}
	if pkg != "com.example.work" || comp != "" {
		t.Fatalf("unexpected result pkg=%q comp=%q", pkg, comp)
	}
	for _, cmd := range commands {
		if strings.Contains(cmd, "monkey") {
			t.Fatalf("work profile restart must not invoke unscoped monkey: %v", commands)
		}
	}
}

func TestRestartForegroundAppAbortsWhenUserIDCannotBeDetermined(t *testing.T) {
	var commands []string
	runner := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		commands = append(commands, cmd)
		switch {
		case strings.Contains(cmd, "dumpsys activity activities"):
			return "  mResumedActivity: ActivityRecord{9a1b2c com.example.legacy/.MainActivity t88}\n", nil
		case strings.Contains(cmd, "am get-current-user"):
			return "", fmt.Errorf("permission denied")
		default:
			return "", fmt.Errorf("unexpected command: %s", cmd)
		}
	}

	_, _, err := restartForegroundAppWithRunner(context.Background(), "SER_1", "", runner, 0)
	if err == nil {
		t.Fatalf("expected restart to abort when user ID cannot be determined (cmds=%v)", commands)
	}
	for _, cmd := range commands {
		if strings.Contains(cmd, "force-stop") {
			t.Fatalf("must never execute unscoped force-stop when user ID is unknown: %v", commands)
		}
	}
}

func TestRestartForegroundAppUsesWindowUserIDWhenActivityLacksUserID(t *testing.T) {
	var commands []string
	runner := func(_ context.Context, args ...string) (string, error) {
		cmd := strings.Join(args, " ")
		commands = append(commands, cmd)
		switch {
		case strings.Contains(cmd, "dumpsys activity activities"):
			// Package name present, but user ID omitted in activity output
			return "  mResumedActivity: ActivityRecord{9a1b2c com.example.work/.MainActivity t88}\n", nil
		case strings.Contains(cmd, "dumpsys window displays"):
			// Window output clearly identifies work profile u10
			return "  mCurrentFocus=Window{abcd123 u10 com.example.work/com.example.work.MainActivity}\n", nil
		case strings.Contains(cmd, "am get-current-user"):
			return "0\n", nil
		case strings.Contains(cmd, "am force-stop --user 10 com.example.work"):
			return "", nil
		case strings.Contains(cmd, "cmd package resolve-activity --user 10 --brief com.example.work"):
			return "com.example.work/.MainActivity\n", nil
		case strings.Contains(cmd, "am start --user 10 -n com.example.work/.MainActivity"):
			return "Starting: Intent { cmp=com.example.work/.MainActivity }\n", nil
		default:
			return "", fmt.Errorf("unexpected command: %s", cmd)
		}
	}

	pkg, comp, err := restartForegroundAppWithRunner(context.Background(), "SER_1", "", runner, 0)
	if err != nil {
		t.Fatalf("expected work-profile restart using window user ID u10 to succeed, got err=%v cmds=%v", err, commands)
	}
	if pkg != "com.example.work" || comp != "com.example.work/.MainActivity" {
		t.Fatalf("unexpected result pkg=%q comp=%q", pkg, comp)
	}
	for _, cmd := range commands {
		if strings.Contains(cmd, "--user 0") {
			t.Fatalf("must not target personal user 0 when window dumpsys identifies u10: %v", commands)
		}
	}
}
