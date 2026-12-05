# Third-Party Open Source Notices

ADB Tool is built with the help of the following third-party open-source libraries, tools, and runtimes. Each component remains the property of its respective copyright holders and is governed by its own license terms.

---

## 1. Bundled Binaries & Runtimes

| Component | Purpose | License | Copyright / Maintainer | Upstream |
|---|---|---|---|---|
| **Android SDK Platform-Tools (`adb`)** | Android device communication, file transfer, logcat, shell | Apache-2.0 (Android SDK License applies to Google binary packages) | Google LLC / Android Open Source Project | https://developer.android.com/tools/releases/platform-tools |
| **scrcpy** | Low-latency Android screen mirroring & windowless recording | Apache-2.0 | Genymobile & scrcpy contributors | https://github.com/Genymobile/scrcpy |
| **FFmpeg** (`avcodec`, `avformat`, `avutil`, `swresample`, bundled via scrcpy) | Video/audio decoding & muxing for scrcpy | LGPL-2.1-or-later / GPL (per scrcpy upstream build) | FFmpeg developers | https://ffmpeg.org/ |
| **SDL3** (`SDL3.dll`, bundled via scrcpy) | Cross-platform window & input handling for scrcpy | zlib License | Sam Lantinga & SDL contributors | https://github.com/libsdl-org/SDL |
| **libusb** (`libusb-1.0.dll`, bundled via scrcpy) | USB device access for scrcpy | LGPL-2.1-or-later | libusb contributors | https://github.com/libusb/libusb |
| **pymobiledevice3** | iOS device discovery, live syslog, crash reports, and PCAP capture | GPL-3.0-or-later | doronz88 & contributors | https://github.com/doronz88/pymobiledevice3 |
| **CPython / Python Standalone Runtime** | Embedded Python runtime for `pymobiledevice3` CLI | PSF-2.0 | Python Software Foundation | https://www.python.org/ |
| **SQLite** (bundled via `sqlite3_flutter_libs`) | Local database engine | Public Domain | SQLite authors | https://www.sqlite.org/ |

### GPL / LGPL Distribution Notes
- **`pymobiledevice3`** is licensed under **GPL-3.0-or-later** and is invoked as a separate standalone CLI process. Desktop release installers include `pymobiledevice3-source.zip` containing the corresponding source code, license files, and build scripts for the bundled version.
- **`scrcpy` and its bundled native libraries (`FFmpeg`, `libusb`, `SDL3`)** are distributed unmodified as external binaries invoked via subprocess, in accordance with upstream scrcpy release distributions.

---

## 2. Go Backend Dependencies (`backend/go.mod`)

### Direct Dependencies

| Package | Version | License | Copyright / Author | Repository |
|---|---|---|---|---|
| `github.com/lqqyt2423/go-mitmproxy` | v1.9.5 | MIT | Copyright (c) 2020 liqiang | https://github.com/lqqyt2423/go-mitmproxy |
| `github.com/gorilla/websocket` | v1.5.3 | BSD-2-Clause | Copyright (c) 2013 The Gorilla WebSocket Authors | https://github.com/gorilla/websocket |
| `github.com/google/uuid` | v1.6.0 | BSD-3-Clause | Copyright (c) 2009, 2014 Google Inc. | https://github.com/google/uuid |
| `github.com/sirupsen/logrus` | v1.10.2 | MIT | Copyright (c) 2014 Simon Eskildsen | https://github.com/sirupsen/logrus |

### Key Indirect Dependencies

| Package | Version | License | Repository |
|---|---|---|---|
| `github.com/andybalholm/brotli` | v1.2.1 | MIT | https://github.com/andybalholm/brotli |
| `github.com/golang/groupcache` | v0.0.0-20210331 | Apache-2.0 | https://github.com/golang/groupcache |
| `github.com/klauspost/compress` | v1.18.6 | BSD-3-Clause / Apache-2.0 / MIT | https://github.com/klauspost/compress |
| `golang.org/x/net` | v0.61.0 | BSD-3-Clause | https://pkg.go.dev/golang.org/x/net |
| `golang.org/x/sys` | v0.49.0 | BSD-3-Clause | https://pkg.go.dev/golang.org/x/sys |
| `golang.org/x/text` | v0.43.0 | BSD-3-Clause | https://pkg.go.dev/golang.org/x/text |

---

## 3. Flutter Desktop Dependencies (`flutter_app/pubspec.yaml`)

### Runtime Dependencies

| Package | License | Copyright / Author | Repository |
|---|---|---|---|
| **Flutter SDK** | BSD-3-Clause | Google LLC / The Flutter Authors | https://github.com/flutter/flutter |
| `dio` | MIT | Copyright (c) 2018 Wen Du (wendux), 2022 The CFUG Team | https://github.com/cfug/dio |
| `web_socket_channel` | BSD-3-Clause | The Dart Project Authors | https://github.com/dart-lang/web_socket_channel |
| `provider` | MIT | Copyright (c) 2019 Remi Rousselet | https://github.com/rrousselGit/provider |
| `get_it` | MIT | Copyright (c) 2018 Thomas Burkhart | https://github.com/fluttercommunity/get_it |
| `drift` | MIT | Copyright (c) 2021 Simon Binder | https://github.com/simolus3/drift |
| `sqlite3_flutter_libs` | MIT | Copyright (c) 2020 Simon Binder | https://github.com/simolus3/sqlite3.dart |
| `shared_preferences` | BSD-3-Clause | The Flutter Authors | https://github.com/flutter/packages |
| `file_selector` | BSD-3-Clause | The Flutter Authors | https://github.com/flutter/packages |
| `cross_file` | BSD-3-Clause | The Flutter Authors | https://github.com/flutter/packages |
| `path_provider` | BSD-3-Clause | The Flutter Authors | https://github.com/flutter/packages |
| `path` | BSD-3-Clause | The Dart Project Authors | https://github.com/dart-lang/core |
| `archive` | MIT | Copyright (c) 2013-2021 Brendan Duncan | https://github.com/brendan-duncan/archive |
| `flutter_staggered_grid_view` | MIT | Copyright (c) 2018 Romain Rastel | https://github.com/letsar/flutter_staggered_grid_view |
| `pro_image_editor` | BSD-3-Clause | Copyright (c) 2025 Alex Frei | https://github.com/hm21/pro_image_editor |
| `url_launcher` | BSD-3-Clause | The Flutter Authors | https://github.com/flutter/packages |
| `flutter_typeahead` | BSD-2-Clause | Copyright (c) 2018 AbdulRahmanAlHamali | https://github.com/AbdulRahmanAlHamali/flutter_type_ahead |

### Development & Build Dependencies

| Package / Tool | License | Purpose |
|---|---|---|
| `flutter_lints` | BSD-3-Clause | Recommended Flutter lint rules |
| `drift_dev` | MIT | Drift SQLite code generator |
| `build_runner` | BSD-3-Clause | Dart build-time code generation |
| **WiX Toolset v5** (build-time only) | MS-RL / Apache-2.0 | Windows MSI installer packaging |
