# 抓包工具 QA 与开发常用增强功能计划

> 分支：`feat/proxy-qa-enhancements`
> 目标：在不做大规模破坏性重构的前提下，逐个补齐测试同学（主力）和开发日常抓包最高频的轻量实用能力，每个任务均配套单元测试与中英文 i18n。

## 任务清单

### [x] 1. 停止抓包时一键清理设备代理
- **痛点**：停止抓包后忘记关闭测试机代理，导致手机断网。
- **实现**：
  - 提取纯逻辑工具，识别当前已开启且指向本工具代理端口的在线 Android 设备。
  - 点击「停止抓包」时，若存在已开启本工具代理的设备，弹出轻量确认框，提供「停止并清除设备代理（推荐）」与「仅停止抓包」。
- **测试**：单元测试覆盖代理地址匹配与设备筛选逻辑。

### [x] 2. 快捷筛选 + 域名聚焦/屏蔽（Focus & Ignore）
- **痛点**：埋点、图片 CDN、静态资源刷屏，找业务接口与报错请求慢。
- **实现**：
  - 抽取可单测的会话过滤工具 `flutter_app/lib/utils/proxy_session_filter.dart`。
  - 筛选栏新增快捷 Chip：**仅看错误 (4xx/5xx/失败)**、**隐藏静态资源 (图片/字体/JS/CSS)**。
  - 列表项新增右键菜单（及快捷操作）：**仅关注此域名 (Focus)**、**隐藏此域名 (Ignore)**，顶部展示可一键移除的活跃过滤标签。
- **测试**：`flutter_app/test/proxy_session_filter_test.dart` 覆盖所有筛选与 Focus/Ignore 组合。

### [x] 3. 规则级延迟（Delay）与故障注入（Fault Injection）
- **痛点**：弱网转圈、防重复点击、接口超时、后端异常兜底是 QA 高频必测场景。
- **实现**：
  - **Go 后端**：
    - `MockRule` 扩展 `delayMs`（适用于所有规则动作）与 `action = "fault"`（支持 `faultType`: `delay` 纯延迟 / `timeout` 超时 504 / `drop` 强制断连）。
    - 在 `Request` / `Response` hook 中按规则执行延迟与故障注入，并在 Session 中标记命中规则。
  - **Flutter 前端**：
    - `MockRule` 模型同步新增 `delayMs` / `faultType`。
    - `MockRuleEditDialog` 增加「延迟 / 故障注入」动作选项及延迟快捷预设（`0ms` / `500ms` / `2s` / `5s`）。
    - 规则列表清晰显示延迟与故障徽标。
- **测试**：Go 单测验证延迟/断连/超时与持久化；Flutter 单测验证模型与编辑对话框。

### [x] 4. SSL 透传白名单（SSL Passthrough）
- **痛点**：微信/支付宝/风控等三方域名存在 SSL Pinning，开启 MITM 后卡死测试流程。
- **实现**：
  - **Go 后端**：
    - 新增持久化 `passthrough.json`，支持精确域名与 `*.domain.com` 通配符匹配。
    - 通过 `go-mitmproxy` 的 `SetShouldInterceptRule` 动态放行白名单域名（实时生效，无需重启代理）。
    - 新增接口：`GET /api/proxy/passthrough`、`POST /api/proxy/passthrough`、`DELETE /api/proxy/passthrough`。
  - **Flutter 前端**：
    - 顶部新增「SSL 透传」管理入口，支持增删透传域名。
    - 列表右键菜单支持一键「对此域名启用 SSL 透传」。
- **测试**：Go 单测覆盖域名/通配符/端口匹配与 HTTP handler。

### [x] 5. 一键复制 Bug 摘要（Markdown）+ 标准 HAR 1.2 导出/导入
- **痛点**：抓包数据仅在内存，测试提 Bug 给开发只能截图或单条复制 cURL。
- **实现**：
  - 新增纯工具 `flutter_app/lib/utils/proxy_har_utils.dart`：
    - 生成结构化 Bug Markdown 摘要（URL、状态码、耗时、请求/响应预览、cURL）。
    - 导出当前（筛选后或全部）会话为标准 HAR 1.2 JSON，兼容 Chrome DevTools / Charles / Proxyman。
    - 支持导入 `.har` 文件直接加载到列表回看分析。
  - 详情栏增加「复制 Bug 摘要」按钮；顶部增加「HAR 导出/导入」菜单。
- **测试**：`flutter_app/test/proxy_har_utils_test.dart` 覆盖 HAR 导出/导入往返与 Markdown 摘要生成。

### [x] 6. Mock 规则批量导入 / 导出
- **痛点**：复杂 Mock / JSON Patch 规则难以在测试与开发之间共享复现。
- **实现**：
  - **Go 后端**：新增 `POST /api/proxy/rules/import` 支持批量导入（合并或替换模式，自动生成 ID 并编译正则）。
  - **Flutter 前端**：规则管理弹窗新增「导出规则 (.json)」与「导入规则 (.json)」按钮。
- **测试**：Go 单测验证导入合并/替换与错误处理。

### [x] 7. JWT Token 一键解码预览
- **痛点**：排查登录态/权限问题时，经常需要手动复制 `Authorization: Bearer ...` 去外部网站解码。
- **实现**：
  - 新增 `flutter_app/lib/utils/jwt_utils.dart`，自动识别 Header 中的 JWT 并解析 Header、Payload 与 `exp` 过期状态。
  - 在请求/响应 Headers 表格中，对识别出的 JWT 行展示「解码 JWT」按钮并弹窗显示格式化 JSON 与过期倒计时/已过期提示。
- **测试**：`flutter_app/test/jwt_utils_test.dart` 覆盖标准 JWT、Bearer 前缀、非法 token、过期/未过期判断。

### [x] 8. 原样重发与编辑重发（Repeat & Edit Replay）
- **痛点**：开发改完后端接口或测试验证参数校验时，每次在手机上重走 UI 流程非常耗时。
- **实现**：
  - **Go 后端**：新增 `backend/internal/proxy/replay.go` 与 `POST /api/proxy/replay`，支持自定义 Method/URL/Headers/Body、自动 gzip 解压、可选跟随重定向，结果写入 SessionStore 并标记 `ClientIP: "Replay"`。
  - **Flutter 前端**：新增 `flutter_app/lib/widgets/request_replay_dialog.dart`（可增删/开关 Header、JSON Body 格式化/压缩/校验），并在详情头与右键菜单接入「原样重发」与「编辑重发」，列表显示 `REPLAY` 徽标。
- **测试**：Go 单测 `replay_test.go` & `handlers_proxy_test.go`，Flutter 单测 `request_replay_dialog_test.dart`。
