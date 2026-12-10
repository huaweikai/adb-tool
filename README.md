# ADB Tool

[English](README_EN.md)

ADB Tool 是一个面向 Android 调试与测试场景的跨平台桌面工具。它将常用 ADB 能力封装成图形化界面，适合日常查看设备、抓取日志、管理文件、安装应用、执行调试命令、设备投屏和进行无线 ADB 连接。

项目采用 **Flutter 桌面端 + Go 后端 + Android 剪贴板辅助 APK** 的结构：Flutter 负责桌面界面，Go 后端负责启动本地服务并封装 ADB / scrcpy 能力，Android 辅助 APK 用于部分系统剪贴板能力。

## 界面预览

### 设备投屏

![设备投屏](assets/chinese/mirror_screen.png)

### Logcat 实时日志

![Logcat 实时日志](assets/chinese/logcat_screen.png)

### 文件管理

![文件管理](assets/chinese/file_manage_screen.png)

### ADB 指令

![ADB 指令](assets/chinese/adb_cmd_screen.png)

### Android 模拟器

![Android 模拟器](assets/chinese/android_emulator_screen.png)

### 测试配置

![测试配置](assets/chinese/test_config_screen.png)

### 测试会话

![测试会话](assets/chinese/test_session.png)

### 设置

![设置](assets/chinese/settings_screen.png)

### 捕获闪退

![捕获闪退](assets/chinese/capture_crash_screen.png)

### 捕获和 Mock

![捕获和 Mock](assets/chinese/capture_mock_screen.png)

## 主要功能

- **设备管理**：自动发现 USB / WiFi 连接的 Android 设备，展示设备型号、品牌、系统版本和连接状态。
- **设备投屏**：通过内置 scrcpy 镜像设备屏幕，支持同时投屏多台设备；视频由独立 scrcpy 窗口或后台无窗口录制显示；支持按设备保存视频、音频、窗口、控制、设备和录制参数，并提供快捷键参考。
- **Android 模拟器**：内置 Android SDK Emulator 支持，可下载系统镜像、创建 AVD 实例、启停模拟器，支持按设备配置引擎路径和 Java 运行时。
- **Logcat 日志**：通过 WebSocket 实时采集日志，支持级别、标签、包名、PID、关键词过滤，以及暂停、继续、清空和自动滚动。
- **文件管理**：浏览设备文件系统，支持上传、下载、删除、重命名、新建文件、新建文件夹、复制路径、查看详情、截图和录屏保存。
- **应用管理**：查看已安装应用，搜索包名，拖放安装 APK，卸载应用，并对常见安装失败原因做友好提示。
- **设备信息**：查看设备属性、系统信息和 `getprop` 相关内容。
- **剪贴板工具**：安装辅助 APK 后，可从桌面端向 Android 设备发送剪贴板文本，并保留常用发送历史。
- **ADB 指令面板**：支持输入 ADB 参数或完整 ADB 命令，并提供设备信息、屏幕控制、按键模拟、调试诊断、存储网络、维护操作等快捷指令。
- **无线 ADB**：支持无线配对、连接和断开设备。
- **后端日志**：查看本地 Go 后端执行 ADB 操作时产生的运行日志。
- **测试配置**：维护被测 App 配置、常用路径、测试文本、深链接、Logcat 过滤条件，并可定义测试流程/步骤，支持复制配置后快速调整。
- **测试会话**：创建测试会话时可继承当前测试配置的流程/步骤，右侧显示当前测试内容，支持对步骤标记通过或失败原因，并记录时间线、截图、录屏、日志等附件，生成测试报告，浏览和删除历史会话。
- **设置**：提供统一的设置页面，支持亮色/暗色主题切换、中文/英文界面切换、录屏存储路径与录制方式配置等。
- **抓包与 Mock（BETA）**：内置基于 `go-mitmproxy` 的跨平台 HTTP/HTTPS MITM 代理与 Mock / Rewrite 引擎，支持实时 WebSocket 请求流、JSON 语法高亮、一键复制 cURL、USB `adb reverse` 一键配置设备代理，以及多套自定义 CA 证书导入、重命名与切换。
- **iOS 真机调试与原生抓包**：通过随包打包的 `pymobiledevice3` 支持 iOS 设备发现、应用与文件浏览、实时 syslog 日志、崩溃报告查看与挂载，以及 USB 原生网络抓包（导出 `.pcapng` / 一键在 Wireshark 中打开）。
- **命令面板**：支持 Cmd/Ctrl+K 快速打开命令面板，提供键盘快捷键导航和全局操作入口，提升操作效率。

## 技术架构

| 层级 | 技术 | 路径 | 说明 |
|---|---|---|---|
| 桌面端 | Flutter / Dart / Dio / WebSocket | `flutter_app/` | 提供 macOS、Windows 桌面 GUI |
| 后端 | Go / net/http / gorilla/websocket | `backend/` | 启动本地 HTTP 服务，封装 ADB 操作，并提取内置 ADB / scrcpy 二进制 |
| Android 辅助端 | Kotlin / Gradle | `adb_tool_app/` | 剪贴板辅助 APK，安装到目标设备 |
| 构建脚本 | PowerShell / Bash | `scripts/` | 打包后端、前端和平台产物 |
| API 文档 | Markdown | `api/README.md` | 说明后端统一响应协议和接口字段 |

运行时大致流程：

1. 桌面应用启动本地 Go 后端。
2. 后端提取或加载内置 platform-tools 中的 ADB，以及当前平台可用的 scrcpy 组件。
3. Flutter 通过 `http://localhost:9876` 调用后端 API。
4. 后端执行 ADB 命令并返回统一 JSON 响应。
5. Logcat 通过 `/ws/logs` WebSocket 实时推送到前端。
6. 投屏通过 `/api/scrcpy/*` 启停独立 scrcpy 窗口，投屏设置按设备持久化。

## 项目结构

```text
.
├── adb_tool_app/            # Android 剪贴板辅助 APK 工程
├── api/                     # 后端 API 响应协议与接口字段文档
├── assets/                  # README 使用的界面截图
├── backend/                 # Go 后端服务、ADB 操作封装与内置 scrcpy 资源
│   ├── internal/server/     # HTTP 路由、WebSocket、ADB 分层实现（按功能拆）
│   └── uninstall/           # Windows MSI 卸载入口
├── flutter_app/             # Flutter 桌面端工程
│   ├── lib/
│   │   ├── models/          # 前端数据模型 (Device / DeviceStatus / FileItem / ScrcpyOptions / ...)
│   │   ├── db/              # 本地 SQLite 持久化 (drift: tables/ + dao/)
│   │   ├── providers/       # 全局状态 (device / theme / locale / test_session / test_config / scrcpy_settings)
│   │   ├── services/        # API 客户端、日志流、服务启动、截图/录屏、拖放
│   │   │   └── api/         # 按域拆分的 REST 客户端 (10 个文件)
│   │   ├── screens/         # 各功能页面 (test_session 已拆 hub/active/preview)
│   │   ├── widgets/         # 跨页面复用组件
│   │   ├── mixins/          # 截图 / 录屏捕获混入
│   │   ├── utils/           # 测试流程文本解析、时间格式化、旧数据清理
│   │   └── i18n/            # 中英文按页面拆分 + i18n.dart 入口
│   └── test/                # 单元 / widget 测试
├── scripts/                 # macOS / Windows 构建脚本 + i18n 校验
├── docs/                    # 设计文档 (如 OPTIMIZATION_PROPOSAL.md)
└── PROJECT_OVERVIEW.md      # 更详细的项目架构说明
```

## 环境要求

基础开发环境：

- Flutter 3.4+ / Dart 3.4+
- Go 1.26.3+
- Python 3.12（构建桌面安装包时用于打包 `pymobiledevice3`）。Windows 构建脚本会查找 PATH 或 `uv` 管理的 3.12，也可以用 `-PythonExecutable` 指定解释器。
- Android SDK（需要重新构建剪贴板辅助 APK 时）
- macOS 或 Windows 桌面构建环境

Windows 安装包构建还需要：

- WiX Toolset v5
- 对应的 WiX UI 扩展

如果未设置 `ANDROID_HOME`，构建脚本会优先复用仓库中已有的 `backend/clipboard-helper.apk`。如果该 APK 不存在，则需要先配置 Android SDK 并重新构建。

## 开发运行

### 启动后端

```bash
cd backend
go run .
```

后端默认监听：

```text
http://localhost:9876
```

### 启动 Flutter 桌面端

```bash
cd flutter_app
flutter pub get
flutter run -d macos
```

Windows 开发时，从仓库根目录重新编译后端并启动桌面端：

```powershell
.\scripts\dev.ps1 -SkipApk -Device windows
```

调试 iPhone 时，先用 Python 3.12 运行 `scripts/build_pymobiledevice3.py dist/ios-tools`。Windows 开发构建会把生成的 `pymobiledevice3.exe` 复制到 `runtime.exe` 旁边。修改 Go 后端后，停止 Flutter 调试会话再运行开发脚本。

## 构建

### macOS

```bash
./scripts/build.sh --platform macos --mode release
```

也可以构建调试版本：

```bash
./scripts/build.sh --platform macos --mode debug
```

### Windows

```powershell
.\scripts\build.ps1 -Mode Release -Platform Windows -GoArch amd64
```

调试版本：

```powershell
.\scripts\build.ps1 -Mode Debug -Platform Windows -GoArch amd64
```

## API 响应协议

后端 JSON API 使用统一 envelope：

```json
{
  "ok": true,
  "data": {}
}
```

失败响应：

```json
{
  "ok": false,
  "data": null,
  "error": "serial required"
}
```

二进制下载类接口成功时不包 envelope，例如截图、文件下载和录屏视频。详细字段说明见 [api/README.md](api/README.md)。

## 使用提示

- 首次连接设备时，请确保手机已开启开发者选项和 USB 调试。
- 如果设备显示 `unauthorized`，需要在手机上确认 USB 调试授权。
- 文件管理中的部分目录可能受 Android 权限限制，无法浏览时属于设备侧权限约束。
- 安装 APK 时如果遇到签名冲突，后端会尝试按策略处理并返回更易读的错误信息。
- 执行 ADB 指令面板中的重启、卸载、清空等操作前，请确认目标设备和命令内容。

## 更多文档

- [API 响应协议与接口字段](api/README.md)
- [项目架构说明](PROJECT_OVERVIEW.md)
- [第三方开源组件与许可证完整声明](THIRD_PARTY_NOTICES.md)

## 第三方开源组件与致谢

本项目使用了以下第三方开源库、内置工具与运行时，完整的许可证、版权声明及间接依赖清单请查阅 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

### 内置工具与运行时

| 组件 | 用途 | 许可证 | 项目地址 |
|---|---|---|---|
| **Android SDK Platform-Tools (`adb`)** | Android 设备通信、文件传输、Logcat 与 Shell | Apache-2.0（预编译包适用 Android SDK License） | [Android Developers](https://developer.android.com/tools/releases/platform-tools) |
| **scrcpy**（含 FFmpeg / SDL3 / libusb） | Android 低延迟投屏与无窗口录屏 | Apache-2.0（FFmpeg / libusb: LGPL-2.1-or-later；SDL3: zlib） | [Genymobile/scrcpy](https://github.com/Genymobile/scrcpy) |
| **pymobiledevice3**（含嵌入式 Python 运行时） | iOS 真机通信、实时日志、崩溃报告与原生 PCAP 抓包 | GPL-3.0-or-later（Python: PSF-2.0） | [doronz88/pymobiledevice3](https://github.com/doronz88/pymobiledevice3) |
| **SQLite**（通过 `sqlite3_flutter_libs` 内嵌） | 本地结构化数据持久化 | Public Domain | [sqlite.org](https://www.sqlite.org/) |

> **iOS / GPL 合规说明**：桌面安装包附带独立运行的 `pymobiledevice3` CLI 及 Python 运行时；Windows 连接 iPhone 仍需安装 Apple Mobile Device Service（[Windows 连接要求](https://doronz88.github.io/pymobiledevice3/installation/)）。`pymobiledevice3` 由 doronz88 及贡献者维护并采用 **GPL-3.0-or-later**，安装包内的 `pymobiledevice3-source.zip` 提供随包版本对应的源码、许可证与构建脚本（[上游许可证](https://github.com/doronz88/pymobiledevice3/blob/master/LICENSE)）。

### Go 后端核心依赖（`backend/go.mod`）

| 库 | 用途 | 许可证 | 项目地址 |
|---|---|---|---|
| `go-mitmproxy` | HTTP/HTTPS MITM 代理与抓包引擎 | MIT | [lqqyt2423/go-mitmproxy](https://github.com/lqqyt2423/go-mitmproxy) |
| `gorilla/websocket` | 实时 Logcat、设备事件与抓包流 WebSocket | BSD-2-Clause | [gorilla/websocket](https://github.com/gorilla/websocket) |
| `google/uuid` | 会话与规则唯一标识生成 | BSD-3-Clause | [google/uuid](https://github.com/google/uuid) |
| `sirupsen/logrus` | 代理引擎日志级别与结构化日志 | MIT | [sirupsen/logrus](https://github.com/sirupsen/logrus) |

### Flutter 桌面端核心依赖（`flutter_app/pubspec.yaml`）

| 库 | 用途 | 许可证 | 项目地址 |
|---|---|---|---|
| **Flutter SDK** | 跨平台桌面 GUI 框架 | BSD-3-Clause | [flutter/flutter](https://github.com/flutter/flutter) |
| `dio` | HTTP REST 客户端 | MIT | [cfug/dio](https://github.com/cfug/dio) |
| `web_socket_channel` | WebSocket 客户端流 | BSD-3-Clause | [dart-lang/web_socket_channel](https://github.com/dart-lang/web_socket_channel) |
| `provider` / `get_it` | 状态管理与依赖注入 | MIT | [provider](https://github.com/rrousselGit/provider) · [get_it](https://github.com/fluttercommunity/get_it) |
| `drift` / `sqlite3_flutter_libs` | 响应式 SQLite ORM 与原生库 | MIT | [simolus3/drift](https://github.com/simolus3/drift) |
| `pro_image_editor` | 截图标注与图片编辑 | BSD-3-Clause | [hm21/pro_image_editor](https://github.com/hm21/pro_image_editor) |
| `archive` | ZIP/TAR 归档解压 | MIT | [brendan-duncan/archive](https://github.com/brendan-duncan/archive) |
| `flutter_staggered_grid_view` | 瀑布流 / 网格视图 | MIT | [letsar/flutter_staggered_grid_view](https://github.com/letsar/flutter_staggered_grid_view) |
| `flutter_typeahead` | 自动补全搜索输入 | BSD-2-Clause | [AbdulRahmanAlHamali/flutter_type_ahead](https://github.com/AbdulRahmanAlHamali/flutter_type_ahead) |
| `file_selector` / `shared_preferences` / `path_provider` / `url_launcher` / `cross_file` / `path` | 原生文件选择器、偏好设置、路径与系统链接 | BSD-3-Clause | [flutter/packages](https://github.com/flutter/packages) |
