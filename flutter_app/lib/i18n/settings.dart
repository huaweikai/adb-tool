// i18n keys for the global Settings page (录屏 + 缓存 + 关于 sections)
// and the cross-screen "scrcpy is busy" prompts that show up both in
// the capture mixin (start recording) and the mirror page (start mirror
// when scrcpy is recording).
//
// Keys are namespaced:
//   - `settings.*`          for the Settings page UI
//   - `recording.*`         for cross-screen recording-method prompts
//                            (file-browser / test-session / mirror)
//   - `scrcpy.*`            for the mirror page's recording indicator
part of 'package:adb_tool/i18n.dart';

const _locSettingsZh = <String, String>{
  // ── screens/settings_screen.dart ───────────────────────────────
  'settings.title': '设置',
  'settings.sectionRecording': '录屏',
  'settings.sectionCache': '缓存',
  'settings.sectionAbout': '关于',

  // 录屏 section
  'settings.recording.methodAdb': 'ADB (内置)',
  'settings.recording.methodAdbDesc':
      '使用 adb screenrecord。无需配置。',
  'settings.recording.methodScrcpy': 'scrcpy (无窗口)',
  'settings.recording.methodScrcpyDesc':
      '使用 scrcpy 录屏，无弹出窗口。适合部分 ADB 录屏有问题的设备。',
  'settings.recording.savedToast': '设置已保存',

  // 缓存 section
  'settings.cache.cleanup': '清理所有 adb-tool 缓存',
  'settings.cache.cleanupDesc':
      '清空 adb / scrcpy 解压缓存、模拟器实例、已下载系统镜像等。可选择保留 Android SDK。',
  'settings.cache.cleanupButton': '清理',

  // 关于 section
  'settings.about.appName': 'ADB Tool',
  'settings.about.version': '版本',
  'settings.about.build': '构建号',
  'settings.about.copyright': '© ADB Tool contributors',
  'settings.about.thirdParty': '第三方开源组件',
  'settings.about.thirdPartySubtitle':
      '本项目集成了以下开源工具、运行时与依赖库，完整声明见仓库根目录 THIRD_PARTY_NOTICES.md。',
  'settings.about.viewAllLicenses': '查看完整许可证',
  'settings.about.groupBundled': '内置工具与运行时',
  'settings.about.groupGo': 'Go 后端依赖库',
  'settings.about.groupFlutter': 'Flutter 桌面端依赖库',
  'settings.about.adb':
      'Google Android SDK Platform-Tools，用于 Android 设备调试、文件传输与端口转发。',
  'settings.about.scrcpy':
      'Genymobile 开源的投屏与无窗口录屏工具（Windows/macOS 发行包同时包含其依赖的 FFmpeg [LGPL-2.1+]、SDL3 [zlib] 与 libusb [LGPL-2.1+]）。',
  'settings.about.pymobiledevice3':
      '由 doronz88 和项目贡献者维护，用于 iOS 真机通信、日志、崩溃日志与 PCAP 抓包诊断。许可证为 GPL-3.0-or-later。',
  'settings.about.cpython':
      '用于随安装包运行 pymobiledevice3 的嵌入式 Python 运行时。',
  'settings.about.sqlite':
      '通过 drift / sqlite3_flutter_libs 提供的本地轻量关系型数据库引擎。',
  'settings.about.goMitmproxy':
      '用于 HTTP/HTTPS 中间人抓包、证书签发、流量过滤与 Mock 规则拦截。',
  'settings.about.gorillaWebsocket':
      '用于后端实时推送 logcat、抓包事件、iOS 日志与后端日志流。',
  'settings.about.googleUuid': '用于生成任务、会话与抓包记录唯一标识。',
  'settings.about.logrus': '用于后端结构化日志输出。',

  // ── Capture mixin / mirror page cross-screen prompts ─────────────
  'recording.scrcpyBusyMirrorTitle': '检测到 scrcpy 投屏正在运行',
  'recording.scrcpyBusyMirrorBody':
      '开始录屏将停止当前投屏会话，是否继续？',
  'recording.scrcpyBusyRecordTitle': '检测到 scrcpy 已在录屏',
  'recording.scrcpyBusyRecordBody':
      '设备 {serial} 正在 scrcpy 录屏。一次只能运行一个 scrcpy 进程。',
  'recording.scrcpyBusyContinue': '停止投屏并录屏',
  'recording.scrcpyBusyCancel': '取消',
  'recording.startFailed': '启动录屏失败：{error}',
  'recording.stopFailed': '停止录屏失败：{error}',
  'recording.fileSaved': '录屏已保存到 {path}',
  'recording.fileSavedNotif': '录屏文件：{path}',
  'recording.sandboxCleanupFailed':
      '录屏已保存到目标位置。沙盒副本未能自动清理，请手动删除：{path}',

  // ── Mirror page integration ────────────────────────────────────
  'scrcpy.recordingActiveOnCard': '录屏中 {seconds}s',
  'scrcpy.recordingActiveOther': '另一台设备正在录屏',
  'scrcpy.recordingCantStartMirror': 'scrcpy 正在录屏，无法启动投屏',
  'scrcpy.recordingBusyTitle': '检测到 scrcpy 正在录屏',
  'scrcpy.recordingBusyBody': '当前设备正在录屏，开始投屏将停止录屏，是否继续？',
  'scrcpy.recordingBusyContinue': '停止录屏并投屏',
};

const _locSettingsEn = <String, String>{
  'settings.title': 'Settings',
  'settings.sectionRecording': 'Recording',
  'settings.sectionCache': 'Cache',
  'settings.sectionAbout': 'About',

  'settings.recording.methodAdb': 'ADB (built-in)',
  'settings.recording.methodAdbDesc':
      'Use the bundled `adb screenrecord`. No setup needed.',
  'settings.recording.methodScrcpy': 'scrcpy (windowless)',
  'settings.recording.methodScrcpyDesc':
      'Use the bundled scrcpy to record silently. Works around `adb screenrecord` bugs on some devices.',
  'settings.recording.savedToast': 'Settings saved',

  'settings.cache.cleanup': 'Clean all adb-tool caches',
  'settings.cache.cleanupDesc':
      'Wipe adb / scrcpy extract cache, emulator instances, downloaded system images, etc. The Android SDK can be preserved.',
  'settings.cache.cleanupButton': 'Clean',

  'settings.about.appName': 'ADB Tool',
  'settings.about.version': 'Version',
  'settings.about.build': 'Build',
  'settings.about.copyright': '© ADB Tool contributors',
  'settings.about.thirdParty': 'Third-party open source',
  'settings.about.thirdPartySubtitle':
      'Bundled tools, runtimes, and libraries used by ADB Tool. See THIRD_PARTY_NOTICES.md for full notices.',
  'settings.about.viewAllLicenses': 'View Full Licenses',
  'settings.about.groupBundled': 'Bundled Tools & Runtimes',
  'settings.about.groupGo': 'Go Backend Libraries',
  'settings.about.groupFlutter': 'Flutter Desktop Libraries',
  'settings.about.adb':
      'Google Android SDK Platform-Tools for Android debugging, file transfer, and port forwarding.',
  'settings.about.scrcpy':
      'Screen mirroring and windowless recording by Genymobile (bundled together with upstream FFmpeg [LGPL-2.1+], SDL3 [zlib], and libusb [LGPL-2.1+]).',
  'settings.about.pymobiledevice3':
      'iOS device communication, syslog, crash reports, and PCAP capture by doronz88 and contributors. Licensed under GPL-3.0-or-later.',
  'settings.about.cpython':
      'Embedded Python runtime bundled to execute pymobiledevice3.',
  'settings.about.sqlite':
      'Local embedded SQL database engine provided via drift and sqlite3_flutter_libs.',
  'settings.about.goMitmproxy':
      'HTTP/HTTPS MITM proxy engine powering packet capture, TLS interception, and mock rules.',
  'settings.about.gorillaWebsocket':
      'WebSocket transport for real-time logcat, proxy traffic, iOS syslog, and backend log streams.',
  'settings.about.googleUuid': 'UUID generation for tasks, sessions, and capture records.',
  'settings.about.logrus': 'Structured logging for the Go backend.',

  'recording.scrcpyBusyMirrorTitle': 'scrcpy mirror is running',
  'recording.scrcpyBusyMirrorBody':
      'Starting a recording will stop the current mirror session. Continue?',
  'recording.scrcpyBusyRecordTitle': 'scrcpy is already recording',
  'recording.scrcpyBusyRecordBody':
      'Device {serial} is recording via scrcpy. Only one scrcpy process can run at a time.',
  'recording.scrcpyBusyContinue': 'Stop mirror and record',
  'recording.scrcpyBusyCancel': 'Cancel',
  'recording.startFailed': 'Failed to start recording: {error}',
  'recording.stopFailed': 'Failed to stop recording: {error}',
  'recording.fileSaved': 'Recording saved to {path}',
  'recording.fileSavedNotif': 'Recording file: {path}',
  'recording.sandboxCleanupFailed':
      'Recording saved, but the sandbox copy could not be cleaned up automatically. Please delete manually: {path}',

  'scrcpy.recordingActiveOnCard': 'Recording {seconds}s',
  'scrcpy.recordingActiveOther': 'Another device is recording',
  'scrcpy.recordingCantStartMirror': 'scrcpy is recording — cannot start mirror',
  'scrcpy.recordingBusyTitle': 'scrcpy recording detected',
  'scrcpy.recordingBusyBody':
      'This device is recording. Starting mirror will stop the recording. Continue?',
  'scrcpy.recordingBusyContinue': 'Stop recording and mirror',
};
