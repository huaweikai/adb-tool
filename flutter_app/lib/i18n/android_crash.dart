// Android auto crash watcher & crash logs screen.
part of 'package:adb_tool/i18n.dart';

const _locAndroidCrashZh = <String, String>{
  'androidCrashLogs': '崩溃日志',
  'androidCrash.title': 'Android 崩溃自动监测',
  'androidCrash.autoWatch': '自动监测',
  'androidCrash.toastNotify': '崩溃弹窗提醒',
  'androidCrash.emptyTitle': '暂无捕获的崩溃日志',
  'androidCrash.emptySubtitle':
      '后端会通过轻量级 crash/error 流自动监听已连接的 Android 设备，检测到 Java 异常、ANR 或 Native 崩溃时自动落盘记录。',
  'androidCrash.watchingHint': '监听中（轻量级 crash/error 流，不影响实时 Logcat）',
  'androidCrash.pausedHint': '自动监测已暂停',
  'androidCrash.selectItem': '点击左侧崩溃记录查看完整日志与堆栈',
  'androidCrash.copyStack': '复制堆栈',
  'androidCrash.copied': '已复制崩溃日志',
  'androidCrash.exportLog': '导出 .log',
  'androidCrash.exported': '日志已导出到 {path}',
  'androidCrash.deleteConfirm': '确定删除这条崩溃日志吗？本地对应的 .log 文件也会一并删除。',
  'androidCrash.clearConfirm': '确定清空该设备的全部崩溃日志吗？',
  'androidCrash.clearAll': '清空',
  'androidCrash.toastTitle': '检测到 {kind} ({device})',
  'androidCrash.toastView': '查看',
  'androidCrash.logFile': '日志文件',
  'androidCrash.unknownPackage': '未知包名',
  'androidCrash.searchHint': '搜索包名 / 异常 / 堆栈...',
  'androidCrash.filterAll': '全部',
  'androidCrash.tabStack': '崩溃堆栈',
  'androidCrash.tabFullLog': '完整日志（含上下文）',
  'androidCrash.revealFile': '定位文件',
  'androidCrash.openFolder': '打开日志目录',
  'androidCrash.noMatch': '没有匹配的崩溃记录',
  'androidCrash.contextReady': '已附带前情 Logcat 上下文',
};

const _locAndroidCrashEn = <String, String>{
  'androidCrashLogs': 'Crash Logs',
  'androidCrash.title': 'Android Auto Crash Logs',
  'androidCrash.autoWatch': 'Auto Watch',
  'androidCrash.toastNotify': 'Crash Toast',
  'androidCrash.emptyTitle': 'No crash logs captured yet',
  'androidCrash.emptySubtitle':
      'The backend monitors connected Android devices via a lightweight crash/error logcat stream and automatically saves Java crashes, ANRs, and native faults to disk.',
  'androidCrash.watchingHint':
      'Watching (lightweight crash/error stream — zero impact on live Logcat)',
  'androidCrash.pausedHint': 'Auto crash watching paused',
  'androidCrash.selectItem':
      'Select a crash record on the left to inspect its stack trace and log file',
  'androidCrash.copyStack': 'Copy Log',
  'androidCrash.copied': 'Crash log copied',
  'androidCrash.exportLog': 'Export .log',
  'androidCrash.exported': 'Crash log exported to {path}',
  'androidCrash.deleteConfirm':
      'Delete this crash log? The saved .log file on disk will also be removed.',
  'androidCrash.clearConfirm':
      'Clear all crash logs for this device?',
  'androidCrash.clearAll': 'Clear',
  'androidCrash.toastTitle': '{kind} detected ({device})',
  'androidCrash.toastView': 'View',
  'androidCrash.logFile': 'Log File',
  'androidCrash.unknownPackage': 'Unknown package',
  'androidCrash.searchHint': 'Search package, exception, stack...',
  'androidCrash.filterAll': 'All',
  'androidCrash.tabStack': 'Stack Trace',
  'androidCrash.tabFullLog': 'Full Log + Context',
  'androidCrash.revealFile': 'Reveal File',
  'androidCrash.openFolder': 'Open Folder',
  'androidCrash.noMatch': 'No matching crash records',
  'androidCrash.contextReady': 'Includes recent Logcat context',
};
