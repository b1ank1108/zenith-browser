# Zenith-Browser 上游同步与钩子边界说明

## 上游基线
- 上游仓库：`https://github.com/lightpanda-io/browser`
- 原始协议：`AGPL-3.0-only`（见 [LICENSE](LICENSE) 与 [LICENSING.md](LICENSING.md)）
- 迁入基线 Commit：`c0df23380044f2eabe8801dd7cb0f63832ca16ad`（`2026-12-20`，`Merge pull request #5307 from lightpanda-io/orderfile-regen`）
- Zig 版本：`0.17.0`
- V8 预编译包：`v0.6.7` / `15.5.35.13`

## 90/10 隔离原则
- 所有 Zenith 专属逻辑均集中在 `src/zenith/` 独立目录中开发与维护（共 53 个 Zig 模块 + `PROTOCOL.md`）：
  - `src/zenith/zenith.zig`：模块总导出与 `refAllDecls` 测试入口
  - `src/zenith/cli.zig`：`zenith-rpc`、`agent-exec` 与 23 个原子常驻子命令入口截获、共享 `CommonOptions`（含 `--timezone`）与 `--fingerprint-seed`/`--input-mode` 解析校验、帮助文本、`--check` 自检及 `RpcServer`/`agent_exec.run`/`agent_cli.run` 分发
  - `src/zenith/identity.zig`：浏览器身份单一来源，按 Context 解析后的 `User-Agent` 与 `mobile` 推导平台族、Chrome 主/完整版本、GREASE 品牌顺序、`Sec-Ch-Ua*` 请求头、Chrome 导航 `Accept`、`navigator.*`、`navigator.userAgentData`（含 `getHighEntropyValues`）、`window.chrome`、桌面端内置 PDF `plugins`/`mimeTypes` 与可打印 ASCII UA 校验
  - `src/zenith/identity_hooks.zig`：`Navigator`、`NavigatorUAData`（含 `hints` 过滤）、完整原生函数 `Window.chrome`、桌面端内置 PDF `PluginArray`/`Plugin`/`MimeTypeArray`/`MimeType`，以及 `NetworkInformation`/`BatteryManager`/`MediaDevices`/`MediaDeviceInfo`/`SpeechSynthesis`/`SpeechSynthesisVoice` 身份挂载点统一实现与 0 泄漏 JS 行为单测
  - `src/zenith/fingerprint.zig`：确定性指纹 Profile 引擎，按 `(seed, identity.Profile)` 派生硬件并发/内存/触控点、OS 对应 ANGLE GPU 参数表与 WebGL 1/2 扩展表、桌面任务栏/工具栏窗口几何、非无痕大配额存储、Canvas/WebGL/Audio 确定性种子及软件 WebGL 顶点缓冲与常量/插值 `gl_FragColor` 光栅化渲染器
  - `src/zenith/fingerprint_test.zig`：确定性指纹 Profile、`Screen`/`Window`/`Navigator`/`WorkerNavigator`/隐藏 `globalPrivacyControl`/`window.chrome`/`performance.memory`/`Permissions`/`StorageManager`/计算样式枚举/WebGL 1&2（含顶点缓冲与常量 `gl_FragColor`）/WebAudio `AnalyserNode`&`BiquadFilterNode`/CSS `MediaQuery`/Canvas 2D 种子与 60Hz `requestAnimationFrame` 全链路 0 泄漏集成单测
  - `src/zenith/transform_rect.zig`：W3C CSS Transforms Level 1/2 2D/3D 四角投影 DOMRect 包围盒引擎与布局双向百分比平移提取器（支持内联与样式表规则的 `translate`/`scale`/`rotate`/`skew`/`matrix`/`matrix3d`/`perspective`、独立 `translate`/`rotate`/`scale` 属性、`transform-origin`/`perspective-origin`、`preserve-3d` 展平、祖先级联、`Range` 文本块及双向平移剥离防双算）
  - `src/zenith/transform_rect_test.zig`：CSS Transforms 2D/3D 包围盒、独立 `translate`/`rotate` 属性、样式表级联与动态失效、`translate: -50% -50%`、`transform: translate(-50%, -50%)` 与 `inset: 0; margin: auto` 居中及 `getBoundingClientRect()` 无双算 0 泄漏单测
  - `src/zenith/webrtc.zig`：W3C WebRTC 1.0 + RFC 8829 + RFC 6762 零真实 UDP/IP 泄露 mDNS-only WebAPI（`RTCPeerConnection`/`webkitRTCPeerConnection`/`RTCDataChannel`/`RTCSessionDescription`/`RTCIceCandidate`/`RTCPeerConnectionIceEvent`，确定性会话 `<uuid>.local` mDNS 候选、Chrome 对齐 SDP 能力与 0 泄漏单测）
  - `src/zenith/human_input.zig`：分级拟人输入引擎（`Mode = auto|fast|human`、本地/私网与 `crawl`/`verify` 自动走 `fast`、公网交互或 `human` 走每标签光标记忆 + Bézier 最小加加速度轨迹 + 目标包围盒内微抖动 + 自然击键节奏与预算压缩、屏幕坐标偏移辅助及 0 泄漏单测）
  - `src/zenith/timezone.zig`：进程级原生 ICU 时区隔离管理器（`ProcessTimezone` 互斥锁保护、`--timezone` 预绑定与运行时单次绑定、活跃宿主默认 Context 冲突拦截、未知 IANA 拒绝及 `Isolate.timeZoneChanged(.skip)` 同步）
  - `src/zenith/timezone_test.zig`：进程级 ICU 时区状态机、Window/DedicatedWorker 时区一致性、冲突 `-32602` 拒绝、`fingerprint_seed`/`input_mode` 透传与 CLI 选项 0 泄漏单测
  - `src/zenith/canvas_ffi.zig`：Rust 软件 RGBA Canvas 2D 与共享 `fontique`/`parley`/`skrifa` 字形度量 C FFI 桥接、`PageGroup` 句柄生命周期管理、接入 `fingerprint.Profile` 的确定性 `canvasSeed` 挂钩、完整 CSS 颜色/字体简写、HTML UA 字体默认与元素级联字族/字重/斜体/等宽单一来源解析、Canvas 2D/WebGL RGBA PNG/DataURL 编码及 0 泄漏 JS/Rust 集成单测
  - `src/zenith/tls_stealth.zig`：BoringSSL 原生 Chrome TLS ClientHello 伪装（扩展乱序、Chrome cipher/sigalg 顺序、OCSP stapling、SCT、经 `SSL_CTX_set_info_callback` 挂载的 `h2` ALPS 新码点）及本地回环原始 ClientHello 抓包单测
  - `src/zenith/h2_stealth.zig`：经 `build.zig` 对 `http2.c` 3 个 `-Dnghttp2_*` 宏重定向导出的 Chrome HTTP/2 帧伪装（`SETTINGS` 1/2/4/6、stream-0 `WINDOW_UPDATE=15663105`、`m,a,s,p` 伪头序与优先级）及本地回环 HTTP/2 抓包单测
  - `src/zenith/memory_cache.zig`：每 Context 隔离纯内存 `MemoryCache`（`entry_limit` + 硬字节上限、RFC 9111 private 与 304 响应头合并/Vary 摘要语义、二跳 V8 `script_cache` 预热及 0 泄漏单测）
  - `src/zenith/net_guard.zig`：每 Context 独立网络护栏（单调 `context_id`、VHost `CURLOPT_RESOLVE` + 隔离 `DnsShare`、`CURLOPT_NOPROXY` + `CURLOPT_FOLLOWLOCATION=0`、`IpFilter` 私网/元数据阻断、严格 authority 解析与 `scope_hosts` 校验、`allow_mutating` 只读拦截含 `PROPFIND` 与 `WebSocket.send()`、原生流量、WebSocket 帧与 CSP 响应头录包）
  - `src/zenith/net_hooks.zig`：`HttpClient`、`WebSocket`、`CorsGate`、`CorsStore`、`RobotsGate` 网络挂载点统一回调（HTTP `CSP: sandbox` 禁脚本预加载前置取消、身份请求头、`scope_hosts`/只读/响应规则、Context 隔离缓存与连接 `DnsShare` 复位、WebSocket 建连与收发拦截录包及 0 泄漏单测）
  - `src/zenith/cdp_guard.zig`：CDP（`serve`）可选 NetGuard 护栏装配（`--block-private-ip`、`--scope-host`、`--read-only` 解析校验与按需 `attach`/`detach`，默认无参数零开销直通）及标准 Playwright/Puppeteer 响应式 `Page.handleJavaScriptDialog` 对话框等待桥接（均含 0 泄漏单测）
  - `src/zenith/cdp_stealth.zig`：CDP `serve` 身份隐匿与 `Runtime.enable` 侧信道阻断（单一来源 Chrome `/json/version` 与 `Browser.getVersion`、`CDP.init` 默认挂载 Chrome 身份、`Emulation.setUserAgentOverride` 同步重算 `zenith_identity`/`platform`/`userAgentMetadata`、V8 Inspector 惰性自有属性 `Error`/`DOMException` 描述阻断 `err.stack`/`Error.prepareStackTrace` 探测并保留 `objectId` 及 0 泄漏单测）
  - `src/zenith/runner_hooks.zig`：动作/SPA 等待规则（`waitForAction`、`waitForSpaSettled`、`isMet` 任务分类与 300ms 纯渲染保持收口）、`Watchdog.Entry` 互斥锁保护的每 Context 超时收紧与 `WatchdogScope`、`Env` 终止原因原子状态（`TerminateReasonState`）及 `onNearHeapLimit` 弹性余量上限（含 0 泄漏单测）
  - `src/zenith/response_rules.zig`：按 URL 通配、方法与资源类型匹配的响应规则（`stub` 不出网伪造响应，`patch_json` 改写真实 JSON 响应）
  - `src/zenith/csp.zig`：完整 W3C CSP Level 3 策略状态与判定引擎（`script-src`/`script-src-elem`/`script-src-attr`/`default-src`/`base-uri`/`frame-ancestors`、HTTP `sandbox` 禁脚本与子框架继承、`nonce`、`sha256/384/512`、`'unsafe-inline'`/`'unsafe-eval'`/`'unsafe-hashes'`/`'strict-dynamic'`、多策略交集、`<meta>` CSP、`Report-Only`），以及 V8 原生 `AllowCodeGenerationFromStrings` / `SetModifyCodeGenerationFromStringsCallback` 弱符号桥接
  - `src/zenith/csp_parser.zig`：W3C CSP Level 3 指令/源列表解析与 URL/Host/Path/Scheme 规范化匹配器（自 `csp.zig` 拆出）
  - `src/zenith/csp_hooks.zig`：`Env`/`Context`/`ScriptManager`/`EventManagerBase`/`Base`/`Meta` 的 CSP 与 `eval` 门禁及 `__z_probe__` 挂载点统一实现与 0 泄漏 JS/DOM 单测
  - `src/zenith/frame_hooks.zig`：`Frame`/`Session`/`Image`/`resource_load` 的 CSP 响应头与策略/HTTP `sandbox` 继承、`init_scripts`、`javascript:` URL 导航检查及 `verify` 态图像/解析期 `<svg>` 与生命周期合成事件挂载点统一实现与 0 泄漏 JS/DOM 单测
  - `src/zenith/sink_observer.zig`：原生 DOM Sink 探针状态机（24 类 Sink 分类、调用栈截断、去重与上限、只读 `top.__z_probe__` 命中记录与路由历史追踪）
  - `src/zenith/sink_hooks.zig`：编译期 V8 绑定层 Sink/Timer CSP 统一插桩（`wrapMember` 覆盖 `Element`/`ShadowRoot`/`Document`/`Range`/`DOMParser`/`Location`/`Window`/`CrossOriginWindow`/`CrossOriginLocation`/`Node`/`Script`/`HTMLElement`）、`Frame.attributeChange`/`ScriptManager`/`Context` 漏斗回调、`Notification.frame_navigated_within_document` 路由订阅及 0 泄漏单测（含 B5 脚本断言）
  - `src/zenith/synthetic_events.zig`：`verify` 验证态图像资源无网合成事件决策（`decideImageAction`）与生命周期事件合成判定（`<svg onload>`、`<details open ontoggle>` 等）
  - `src/zenith/domxss_runner.zig`：两阶段动态 DOM XSS 探针编排器（Phase A Canary 污点回溯 + Phase B Payload 验证、多向量 URL 构造、`postMessage` 派发与探针 Token 匹配）
  - `src/zenith/snapshot_locator.zig`：目标定位器解析与校验（`@N`/`loc=id`/`loc=role`/`loc=css`/`loc=href`/`xpath=`/CSS）、`transient`/`permanent` 错误分层、空白/角色/标签一致性判定与 UTF-8 安全 JSON 写入
  - `src/zenith/snapshot.zig`：跨 `iframe` 紧凑语义树压缩、单行线性化、`@N` 全局唯一句柄、稳定定位器唯一性校验（含同名隐藏副本降级抑制）与目标解析
  - `src/zenith/snapshot_test.zig`：快照压缩、跨 `iframe` 句柄、唯一性自检与目标解析 0 泄漏单测
  - `src/zenith/visual_style.zig`：CSS 视觉样式提取与层叠排序引擎（CSS Backgrounds §2.11.2 `html`/`body` 画布背景传播、`color`/`opacity`/`text-align`/`text-decoration` 继承与经 `canvas_ffi.stepElementFont` 同源解析的 `font-weight`/`font-style`/`font-family`、行内折叠空格样式交集、盒模型背景色/实线边框/圆角/内边距解析及严格可传递整数元组 `PaintKey` CSS 2.1 Appendix E `z-index` 层叠排序）
  - `src/zenith/visual_style_test.zig`：画布背景传播、背景/边框/圆角/透明度、文字颜色/内边距/对齐、`z-index` 与 `opacity` 层叠上下文隔离及 RGBA PNG 解码断言 0 泄漏单测
  - `src/zenith/visual_regression_test.zig`：离线完整中文页面视觉回归端到端单测（覆盖简/繁/生僻字常规与粗体墨量、画布背景、圆角卡片、内边距与对齐、破损 `<img>` 占位与 `alt` 裁切、三类居中弹窗 `z-index` 叠层与 `getBoundingClientRect()` 几何精度及 `reader` 模式中文渲染 0 泄漏验证）
  - `src/zenith/agent_script.zig`：Agent 批脚本参数校验、独立 V8 上下文 JS SDK（55 个 `page.*` API + `console.*` 采集）与 `ScriptExecOutcome` 精简/全量（`include_trace`）JSON 序列化（含 `page_console`/`mutating_blocked`/`dialogs`/`downloads`/`warnings`）
  - `src/zenith/agent_script_test.zig`：Agent 批脚本、预算上限与 9 组通用 `page.*` 浏览器操作及状态持久化 0 泄漏端到端单测
  - `src/zenith/agent_exec.zig`：`agent-exec` CLI 子命令实现（默认 `--load-mode full` 与精简输出、`--full-output`/`--no-snapshot`/`--viewport`/`--accept-language`/`--header`/`--scope-host`/`--ignore-cert-errors`/`--timezone`/`--fingerprint-seed`/`--input-mode`、stdin heredoc / `-e` / `-f`、命名常驻会话 `--session` 与复接冲突告警、`--list-sessions`/`--close-session`/`--state-file`、`--unix-socket` 与独立进程模式，并向 `agent_cli.zig` 导出共享会话/RPC 辅助函数）
  - `src/zenith/agent_exec_test.zig`：`agent-exec` 参数序列化、精简/全量输出、初始化脚本与响应规则校验、状态文件持久化及命名会话复接冲突告警 0 泄漏单测
  - `src/zenith/agent_cli.zig`：23 个默认常驻会话（`default`）原子快捷子命令实现（`open`/`goto`/`snap`/`diff`/`read`/`click`/`fill`/`type`/`press`/`hover`/`select`/`check`/`scroll`/`wait`/`tabs`/`new-tab`/`switch-tab`/`close-tab`/`shot`/`logs`/`eval`/`status`/`close`，`open`/`goto` 支持 `--timezone`/`--fingerprint-seed`/`--input-mode`，动作命令默认输出增量 diff、全命令支持 `--json`、复接冲突告警并与 `agent-exec` 共享会话与 `@N` 句柄）
  - `src/zenith/agent_cli_test.zig`：23 个原子快捷子命令参数解析、帮助文案与常驻会话端到端交互流 0 泄漏单测
  - `src/zenith/session_store.zig`：命名常驻会话注册表（会话名校验、`0700` 目录、`<100` 字节 socket 路径、`0600` 原子元数据读写与过期清理、含 `timezone`/`fingerprint_seed`/`input_mode` 持久化与复接冲突检测、双 fork `setsid` 守护拉起透传 `--timezone`/优雅停机）与 `version=1` 状态文件（全量 Cookie Jar + 全源 `localStorage`/`sessionStorage`）原子持久化
  - `src/zenith/session_store_test.zig`：会话名/目录/Socket 路径、元数据原子持久化与复接冲突检测、守护进程 `--timezone` 参数装配及状态文件 `same_site`/`expires` 0 泄漏单测
  - `src/zenith/rpc_browser_ops.zig`：通用页面操作执行器（多页/弹窗切换、`.javascript_dialog_opening` 对话框规则与记录、`back`/`forward`/`reload`、PNG 截图、Markdown 导出、`<input type=file>` 上传、`.download_*` 下载捕获、Cookie/Storage 写删、状态保存加载与运行中只读切换）
  - `src/zenith/context_pool.zig`：1 Context = 1 独立 Browser/V8 Isolate OS 线程隔离池、`ProcessTimezone` 原生 ICU 时区绑定、`fingerprint_seed`/`input_mode` 透传、`WorkerRuntime` 状态管理、单调用 Watchdog 临时收紧与 `stalled`/`heap_limit` 单 Context 优雅自愈、以及 RPC 方法分发与 RSS 采样
  - `src/zenith/context_pool_test.zig`：`ContextPool` RSS 采样、`setReadOnly` 实时切换、`PageConsoleState` 512 环形缓冲与 Cookie `same_site`/`expires` 0 泄漏单测
  - `src/zenith/rpc_navigate.zig`：`Zenith.navigate`、`Zenith.eval` 执行器、共享导航与 `RpcTimings` 分段计时、CSP 聚合及 DOM 资产/跨 `iframe` 与弹窗递归 `message` 监听器采集
  - `src/zenith/rpc_snapshot.zig`：`Zenith.snapshot` 跨 `iframe`/Shadow DOM 实时语义树遍历与快照缓存
  - `src/zenith/rpc_actions.zig`：`Zenith.discoverEvents`、`Zenith.dispatchAction` 执行器及跨 `iframe` 目标解析与水合等待
  - `src/zenith/rpc_domxss.zig`：`Zenith.runDOMXSSProbe` 两阶段（Phase A Canary + Phase B Payload）动态 DOM XSS 探针编排执行器
  - `src/zenith/rpc_script.zig`：`Zenith.runScript` 独立 V8 Isolate 生命周期、`__zenith_invoke` 宿主桥接与最终 `ScriptExecOutcome` 汇总
  - `src/zenith/rpc_server.zig`：Unix Domain Socket (`0600`) NDJSON JSON-RPC 2.0 服务端（含 `--idle-timeout-ms` 空闲自动退出）
  - `src/zenith/PROTOCOL.md`：Zenith RPC / `agent-exec` 协议规范
- 对 Lightpanda 原生文件的修改仅限于必要的轻量挂载点，每处挂载点均标注 `// zenith-hook: <module>` 注释，便于审计与后续合并上游 WPT/DOM 兼容修复。
- 审计与上游同步命令：
  - 钩子台账核验：`python3 -I scripts/browser-hook-ledger.py --check`（快速检索：`grep -rn "zenith-hook:" src/ --exclude-dir=zenith`）
  - 上游改动面统计：`python3 -I scripts/browser-upstream-surface.py`
  - 上游同步演练/合入：`scripts/browser-upstream-sync.sh --dry-run <upstream-ref>` / `scripts/browser-upstream-sync.sh --apply <upstream-ref>`

## 上游挂载点清单（M1 + M2 + M3 + 精修 + W3C 加固 + 出网不变量加固 + 身份一致性 + 吞吐优化 + CDP 可选护栏与对话框兼容 + 原生 TLS/H2/HTTP 头序伪装 + 真软件 Canvas 2D 与共享字形度量 + 确定性指纹 Profile 与 WebAPI 表面全对齐 + 分级拟人输入 + CDP 身份隐匿与侧信道阻断 + P0 通用字体/Transform/WebRTC/破图占位 + 中文视觉截图与高频 CSS 布局修复 + 单轴横向裁剪、同源字体度量与解析期 `<svg onload>` 修复全量登记，共 100 个上游文件、719 处标注）

| 文件 | 钩子模块 | 行号 | 说明 |
| --- | --- | --- | --- |
| `src/lightpanda.zig` | `rpc` | L44 | 导出 `pub const zenith = @import("zenith/zenith.zig");` |
| `src/main.zig` | `rpc`, `agent_exec` | L67 | 在上游 `Config.parseArgs` 前单行调用 `lp.zenith.cli.run` 截获 `zenith-rpc` / `agent-exec`（含 `--check`、帮助与子命令分发） |
| `src/Config.zig` | `rpc`, `agent_exec`, `identity`, `net_guard` | L263, L490, L491, L492, L1215, L1532, L1730, L1941, L1949 | 公开 `CommonOptions` 供 `zenith/cli.zig` 复用共享选项；`serve` 新增 `--block-private-ip`/`--scope-host`/`--read-only` 可选护栏选项；`navigation_accept` 对齐 Chrome 导航 `Accept`；`validateUserAgent` 单行委托至 `lp.zenith.identity.validateUserAgent`（保留上游错误集签名以免改 CDP 生产分支）并同步单测 |
| `src/help.zon` | `net_guard` | L18 | 在 `serve` 帮助文本补充 `--block-private-ip`、`--read-only`、`--scope-host` 说明以同步 `completion` 单测 |
| `src/telemetry/telemetry.zig` | `telemetry` | L11 | `isDisabled` 恒返回 `true`：任何构建、任何环境变量下都不向 Lightpanda 上报、不生成安装 ID |
| `src/network/http.zig` | `tls_stealth` | L637 | 在 `Connection.sslCtxCallback` 单行调用 `lp.zenith.tls_stealth.configureSslCtx` 启用 Chrome TLS ClientHello 伪装 |
| `src/network/HttpClient.zig` | `cdp_stealth`, `identity`, `net_guard` | L177–L5963 (20 处) | 挂载 `zenith_identity`/`net_guard`/`context_cache` 字段，将 `serve` 默认 Chrome UA 委托至 `cdp_stealth.defaultUserAgent`，并将请求前护栏、缓存隔离、响应规则与录包、连接护栏与 `DnsShare` 复位、有序 Chrome HTTP 头/Cookie 发射、重定向与请求头注入回调委托至 `lp.zenith.net_hooks`（同步 `Transfer header layering` 单测改用非打印字符） |
| `src/network/cache/Cache.zig` | `net_guard` | L37 | `kind` 联合体新增单行变体 `memory: lp.zenith.MemoryCache` |
| `src/network/CorsStore.zig` | `net_guard` | L30, L40, L194 | `CorsStore.Key` 增加 `context_id: u64 = 0` 并通过 `lp.zenith.net_hooks.appendCorsContextKey` 与 `coversRequest` 凭据回退查询隔离跨 Context preflight 缓存 |
| `src/network/CorsGate.zig` | `net_guard` | L230, L445 | CORS preflight 查询与写入均通过 `lp.zenith.net_hooks` 透传当前 Context 的 `context_id` |
| `src/network/RobotsGate.zig` | `net_guard` | L53, L332, L378 | `RobotStore` 缓存键经 `lp.zenith.net_hooks` 按 `context_id` 隔离并在单测夹具初始化 `client.net_guard = null` |
| `src/Watchdog.zig` | `context_pool` | L50, L146 | `Watchdog.Entry` 新增可选 `timeout_ms: ?u32 = null` 并在 `scan` 中按单行 `entry.timeout_ms orelse timeout_ms` 覆盖全局超时；跨线程读写与 `WatchdogScope` 收拢至 `lp.zenith.runner_hooks` |
| `src/browser/Page.zig` | `fingerprint` | L157 | `getViewport` 单行调用 `lp.zenith.fingerprint.applyToViewport` 透传 `mobile` 与 `color_gamut_p3` 供媒体查询使用 |
| `src/browser/Session.zig` | `csp`, `fingerprint`, `human_input`, `init_scripts`, `sink_observer`, `synthetic_events` | L131, L132, L133, L134, L135, L136, L444 | 新增 `csp_enforce`、`sink_observer`、`load_mode`、`zenith_init_scripts`、`zenith_fingerprint` 与 `zenith_input_mode`（默认 `.auto`），`createPage` 单行委托 `lp.zenith.frame_hooks.runInitScripts` |
| `src/browser/StyleManager.zig` | `fonts`, `transform_rect`, `visual_style` | L261, L262, L3265, L3354, L3743, L4148, L5277, L6889, L6892, L6897, L6901, L7687 | 新增 `translate_rules`/`inline_translate_var` 标记与失效路径支持样式表及内联 `var()` `translate`/`transform` 布局失效，将 `font-family`/`font-style`/`font-weight` 纳入布局缓存失效，并暴露 `paddingSides` 供 `visual_style` 提取四边内边距 |
| `src/browser/Viewport.zig` | `fingerprint` | L28, L29 | 增补 `mobile` 与 `color_gamut_p3` 供 CSS MediaQuery 判断 `hover`/`pointer`/`color-gamut` |
| `src/browser/Runner.zig` | `context_pool`, `fingerprint` | L60, L257, L336, L375, L391, L936 | `WaitCondition` 新增单行 `zenith_wait` 字段并在 `_tick` 经 `lp.zenith.runner_hooks.isMet` 委托 `ActionWait`/`SpaWait` 判定及 3 处 `terminatePending()` 早退检查；同步 `Runner` rAF 单测等待时长以匹配 60Hz（16ms）节拍 |
| `src/browser/css/MediaQuery.zig` | `fingerprint` | L315, L466, L891, L929 | 补齐 MQ4/MQ5 缺失特征（`hover`/`any-hover`/`pointer`/`any-pointer`/`color`/`monochrome`/`color-gamut`/`display-mode`/`dynamic-range`/`forced-colors`/`inverted-colors`/`resolution`/`aspect-ratio`/`device-aspect-ratio`/`scripting`/`update`/`overflow-block`/`overflow-inline`/`prefers-reduced-transparency`）、修正 `device-width`/`device-height` 读屏尺寸并同步相关单测 |
| `src/browser/css/shorthands.zig` | `fonts` | L25, L233 | `font` 简写遇到 CSS 系统字体关键字（`caption`/`icon`/`menu`/`message-box`/`small-caption`/`status-bar`）时单行委托 `lp.zenith.canvas_ffi.systemFontLonghand` 解析至实际加载的 OS 无衬线 UI 字体族 |
| `src/browser/js/Env.zig` | `context_pool`, `csp`, `fingerprint`, `sink_observer` | L135–L1090 (13 处) | 支持每 Context 独立 `v8_max_heap_mb`；挂载 `terminate_reason` 并在 OOM/停顿终止路径委托 `runner_hooks`；注册原生 V8 CSP 代码生成回调；按 `fingerprint.shouldHideGlobalPrivacyControl` 从 `Navigator`/`WorkerNavigator` 原型隐藏 `globalPrivacyControl`；注册 `MemoryInfo`/`NetworkInformation`/`BatteryManager`/`MediaDevices`/`MediaDeviceInfo`/`SpeechSynthesis`/`SpeechSynthesisVoice`/`AnalyserNode` 类型 |
| `src/browser/js/Context.zig` | `csp`, `sink_observer` | L152, L154, L190, L900, L912 | 公开 `fromC`；保留运行期钩子安装标志位；在 `dynamicModuleCallback` 对动态 `import(specifier)` 单行委托 `lp.zenith.sink_hooks.recordDynamicImport` 与 `lp.zenith.csp_hooks.blockDynamicImport` |
| `src/browser/js/Snapshot.zig` | `fingerprint`, `sink_observer` | L355, L600, L642, L951, L1149 | 支持 WebIDL `window_alias` 挂载同引用全局别名（`webkitRTCPeerConnection`）；并在 `collectExternalReferences`、`attachClass` 与 `unforgeables` 三处统一调用 `wrapApiMember`（委托 `lp.zenith.sink_hooks.wrapMember`），以编译期零额外开销包装目标 DOM Sink 与字符串 `setTimeout`/`setInterval` CSP 回调并保证 V8 快照外部引用表完全一致 |
| `src/browser/js/bridge.zig` | `fingerprint` | L1395, L1396, L1397 | 在 `PageJsApis` 注册 `AnalyserNode`、`BiquadFilterNode` 与 `webrtc.zig`（`RTCPeerConnection` 等 5 个 WebRTC 类型） |
| `src/browser/js/js.zig` | `cdp_stealth` | L573, L587 | `v8_inspector__Client__IMPL__valueSubtype` 与 `descriptionForValueSubtype` 单行委托至 `lp.zenith.cdp_stealth`，在 `Runtime.enable` 下以惰性自有属性描述 `Error`/`DOMException`，阻断 `err.stack`/`Error.prepareStackTrace` 侧信道同时保留真实 `objectId` |
| `src/browser/Frame.zig` | `csp`, `init_scripts`, `sink_observer`, `synthetic_events` | L342–L3980 (16 处) | 挂载 `csp: CspState` 与 `_zenith_init_scripts_ran` 并将初始化/响应头/合成导航/`javascript:` URL/`verify` 合成事件（含解析期 `<svg>` 挂载回调 `onParserElementConnected`）/`<meta>` CSP 单行委托至 `lp.zenith.frame_hooks` / `lp.zenith.csp_hooks`；在 `attributeChange` 入口单行委托 `lp.zenith.sink_hooks.onAttributeChange` 统一捕获属性类 Sink |
| `src/browser/ScriptManager.zig` | `csp`, `sink_observer` | L285, L536, L538 | `addFromElement` 与 `addInlineScript` 单行委托 `lp.zenith.csp_hooks.blockRemoteScript` / `blockInlineScript`；动态插入的内联 `<script>`（`!from_parser`）单行委托 `lp.zenith.sink_hooks.onInlineScript` |
| `src/browser/EventManagerBase.zig` | `csp` | L643 | `Listener.compileHandler` `.handler_source` 分支单行委托 `lp.zenith.csp_hooks.blockScriptAttr` |
| `src/browser/frame/resource_load.zig` | `synthetic_events` | L49 | `verify` 模式下片段解析 `<img>` 单行委托 `lp.zenith.frame_hooks.handleVerifyFragmentImage` |
| `src/browser/frame/user_input.zig` | `area_click`, `human_input` | L243–L1888 (42 处) | 补齐 HTML `<area href>` 原生点击激活路径；全路径鼠标/指针/滚轮/拖拽事件填充真实 `screenX/Y`、`movementX/Y` 与按压 `pressure=0.5`，并在 `PointerButtons` 维护每标签光标记忆 |
| `src/browser/webapi/DedicatedWorkerGlobalScope.zig` | `fingerprint` | L90 | 将 Worker 侧 `requestAnimationFrame` 节拍从 5ms 调整为 16ms（~60Hz） |
| `src/browser/webapi/Element.zig` | `fingerprint`, `fonts`, `transform_rect` | L1735, L1889, L2152, L2316, L2332 | `getElementAxis` 接入标准 16×16 破损 `<img>` 占位尺寸；`boundingClientRectValuesForVisible` 单行委托 `lp.zenith.transform_rect.boundingRect`；`translateX` 委托 `lp.zenith.transform_rect.layoutTranslate` 统一内联与样式表平移；`LineCursor.offsetOf` 在行内流中同步行内元素间折叠空格宽度 |
| `src/browser/webapi/Event.zig` | `fingerprint` | L122, L304 | 新增 `.rtc_peer_connection_ice_event` 事件变体以支持 `RTCPeerConnectionIceEvent` |
| `src/browser/webapi/EventTarget.zig` | `fingerprint` | L97–L531 (24 处) | 新增 `.battery_manager`/`.media_devices`/`.network_information`/`.speech_synthesis`/`.rtc_data_channel`/`.rtc_peer_connection` 六个 `EventTarget` 子类分发项 |
| `src/browser/webapi/element/html/Image.zig` | `fingerprint`, `synthetic_events` | L59–L777 (15 处) | `verify` 模式下 `<img>` 动态 `src` 赋值单行委托 `lp.zenith.frame_hooks.handleVerifyImage`；按 HTML/Blink 规范实现已连接可见破损 `<img>` 的 `16×16` 占位盒（保持 `naturalWidth=0`/`complete=true`）与布局失效同步及单测 |
| `src/browser/webapi/element/html/Meta.zig` | `csp` | L41, L188, L196 | 保留 `_csp_applied` 标志并将 `<meta http-equiv="Content-Security-Policy">` 创建与属性变更单行委托至 `lp.zenith.csp_hooks.processMeta` / `onMetaAttributeChange` |
| `src/browser/webapi/element/html/Base.zig` | `csp` | L93 | `updateBaseURL` 应用前单行委托 `lp.zenith.csp_hooks.blockBaseUri` |
| `src/browser/webapi/Node.zig` | `script_children_changed` | L1679 | 在 `Node.setHTML` 按 WHATWG HTML §4.12.1.1 对已挂载未执行 `<script>` 触发准备执行 |
| `src/browser/webapi/Navigator.zig` | `fingerprint`, `identity` | L28–L415 (21 处) | 委托 `PluginArray`/`MimeTypeArray`/`appVersion`/`vendor`/`platform` 至 `identity_hooks`；按 `fingerprint.Profile` 接入 `hardwareConcurrency`/`deviceMemory`/`maxTouchPoints`，补齐 `pdfViewerEnabled`/`connection`/`getBattery()`/`mediaDevices` |
| `src/browser/webapi/NavigatorUAData.zig` | `identity` | L36, L41, L45, L49, L62 | `brands` / `mobile` / `platform` / `toJSON` / `getHighEntropyValues`（透传 `hints` 过滤）单行委托至 `lp.zenith.identity_hooks` |
| `src/browser/webapi/Performance.zig` | `fingerprint` | L40, L64, L818, L822 | 新增 `MemoryInfo` 与 `performance.memory`（经 `Isolate.getHeapStatistics()` 返回真实 V8 堆统计） |
| `src/browser/webapi/Permissions.zig` | `fingerprint` | L50 | 按 Chrome 规范实现 `Permissions.query`（未知权限名拒绝 `TypeError`，无 `userVisibleOnly: true` 的 `push` 拒绝 `NotSupportedError`，内置默认 `granted`/`prompt` 表并保留 CDP 覆盖） |
| `src/browser/webapi/PluginArray.zig` | `identity` | L22 | `registerTypes` 单行委托至 `lp.zenith.identity_hooks.PluginArray.registerTypes` |
| `src/browser/webapi/MimeTypeArray.zig` | `identity` | L22 | `registerTypes` 单行委托至 `lp.zenith.identity_hooks.MimeTypeArray.registerTypes` |
| `src/browser/webapi/Screen.zig` | `fingerprint` | L62–L101 (7 处) | 将 `availHeight`/`colorDepth`/`pixelDepth` 全部改为 WebIDL `bridge.accessor`、经 `fingerprint.availHeight` 保证 `availHeight <= height` 并补齐 `availLeft`/`availTop`/`isExtended` |
| `src/browser/webapi/StorageManager.zig` | `fingerprint` | L24, L40 | `estimate()` 改为返回普通 JS 字典对象（`{ quota, usage, usageDetails: {} }`）并经 `fingerprint.storageQuota` 输出非无痕大配额 |
| `src/browser/webapi/WorkerNavigator.zig` | `fingerprint`, `identity` | L24–L154 (9 处) | 透传 `exec` 读取 Context 派生身份并按 `fingerprint.Profile` 对齐 `hardwareConcurrency`/`deviceMemory`/`connection` |
| `src/browser/webapi/Window.zig` | `fingerprint`, `identity` | L69–L1512 (15 处) | 绑定 `window.chrome`、`window.clientInformation`、`window.speechSynthesis`；经 `fingerprint` 输出桌面真实 `outerWidth`/`outerHeight`/`screenX`/`screenY`/`screenLeft`/`screenTop`；将 `requestAnimationFrame` 节拍调整为 16ms（~60Hz） |
| `src/browser/webapi/event/MouseEvent.zig` | `human_input` | L56, L57, L72, L73, L115, L116, L202, L206, L289, L290 | 新增 `movementX`/`movementY` 字段、构造选项与 WebIDL accessor（`PointerEvent` 自动继承） |
| `src/browser/webapi/event/PointerEvent.zig` | `human_input` | L118, L119 | 在 `initWithTrusted` 透传 `opts.movementX`/`opts.movementY` 至底层 `MouseEvent` |
| `src/browser/webapi/net/WebSocket.zig` | `net_guard` | L261, L275, L289, L560, L575, L916 | WebSocket 建连作用域/连接护栏、按可信源过滤升级基线头（明文 `ws://` 不发送 `Sec-Ch-Ua*`）、`queueMessage` 只读拦截与发送录帧及 `receivedData` 接收录帧统一回调 `lp.zenith.net_hooks` |
| `src/server/Server.zig` | `cdp_stealth` | L1662, L3729, L3743 | 同步 `buildJSONVersionResponse` 与 `get /json/version` 单测断言对齐 Chrome 身份且零 `Lightpanda` 泄露 |
| `src/server/http.zig` | `cdp_stealth` | L1116 | `buildJSONVersionResponse` 单行委托至 `lp.zenith.cdp_stealth.buildJSONVersionResponse` 统一输出 Chrome `/json/version` |
| `src/server/cdp/CDP.zig` | `cdp_stealth`, `net_guard` | L113, L142, L143, L144, L160, L755 | 挂载 `net_guard` 字段并在 `init`/`deinit` 单行委托 `lp.zenith.cdp_guard.attach` / `detach`；`init` 与 `BrowserContext.deinit` 单行调用 `lp.zenith.cdp_stealth.attachDefaultIdentity` 默认挂载并复位 Chrome 身份 |
| `src/server/cdp/domains/browser.zig` | `cdp_stealth` | L31, L32, L34, L35, L37 | `Browser.getVersion` 常量统一引用 `lp.zenith.cdp_stealth` 与 `/json/version` 单源同步 |
| `src/server/cdp/domains/page.zig` | `cdp_guard` | L1062, L1080 | 在 `javascriptDialogOpening` 未经 `LP.handleJavaScriptDialog` 预置且客户端启用 `Page.enable` 时单行委托 `lp.zenith.cdp_guard.waitForJavaScriptDialogResponse` 支持 Playwright/Puppeteer 响应式 `Page.handleJavaScriptDialog` |
| `src/server/cdp/domains/network.zig` | `identity` | L1012 | 生产代码还原上游，同步 `setExtraHTTPHeaders` Mozilla UA 接受单测 |
| `src/server/cdp/domains/emulation.zig` | `cdp_stealth`, `identity` | L149, L176, L490, L532, L617, L752 | `setUserAgentOverride` 接收 `userAgentMetadata` 并单行委托 `lp.zenith.cdp_stealth.applyUserAgentOverride` 同步 `zenith_identity`/`platform`/`userAgentMetadata`；同步 Mozilla UA 接受与默认桌面 Chrome 屏幕尺寸单测 |
| `src/server/cdp/domains/lp.zig` | `cdp_stealth` | L889 | `cdp.lp: getPageStatus` 显式置空 `zenith_identity` 以继续测试 WebGL 关闭时的诊断计数路径 |
| `src/server/cdp/domains/log.zig` | `identity` | L365 | 同步 `Log.entryAdded` 单测改用时区/非打印字符拒绝用例 |
| `src/browser/PageGroup.zig` | `canvas2d` | L194, L336 | 挂载 `_zenith_canvases` 追踪列表并在 `deinit` 统一调用 `lp.zenith.canvas_ffi.destroyAll` 释放 Rust `Canvas2D` 句柄 |
| `src/browser/layout.zig` | `fonts`, `transform_rect` | L1135–L2970 (22 处) | `LineText`、`measureContentHeight` 与 `textLineHeight` 经 `lp.zenith.canvas_ffi.elementFontSpec` 透传元素字族/字重/斜体至共享字形度量并在 `contentWidth`/`LineText` 保留行内元素间折叠空格；`boxTop`/`boxTopFrom`/`positionedReach`/`originStep`/`placedInsets` 折入内联与样式表双向/百分比 `translate`/`transform` 偏移，并在 `Anchor` 补齐 `inset: 0; margin: auto` 纵向居中 |
| `src/browser/pdf.zig` | `fonts` | L1229 | 因内置 `NotoSansSC-VF.ttf` 已合法覆盖 `日本`，将 `missing glyphs keep their text` 单测样本调整为内置字库未覆盖的韩文 `한글` |
| `src/browser/screenshot.zig` | `visual_style` | L207–L2539 (114 处) | 扩展 `LpBox`/`LpRenderOpts`/`LpAbi` 契约并接入 `lp.zenith.visual_style`（`html`/`body` 画布背景传播、元素盒视觉样式、同源继承文字样式含等宽与行内空格样式交集、原子行内元素独立建盒、单轴横向裁剪 `BOX_CLIP_X` 与 CSS 2.1 Appendix E `z-index` 层叠排序） |
| `src/browser/text_measure.zig` | `fonts` | L22 | `width`、`substringWidth`、`charExtentWithFont`、`fontBox` 与 `LineWrap` 接入共享 Rust `fontique`/`parley`/`skrifa` 字形度量 |
| `src/browser/webapi/Range.zig` | `fingerprint`, `fonts` | L20, L989, L1003 | `Range.getClientRects` 经 `elementFontSpec` + `text_measure.layoutWithFont` 使用真实字族度量，并经 `lp.zenith.transform_rect.transformRectForElement` 应用所属元素及祖先 CSS 变换 |
| `src/browser/webapi/canvas/CanvasGradient.zig` | `canvas2d` | L24 | 保留线性/径向/锥形渐变参数与解析后的 RGBA 色标列表供 Rust Canvas 2D 着色器使用 |
| `src/browser/webapi/canvas/CanvasRenderingContext2D.zig` | `canvas2d` | L25 | 全量 2D 状态属性改为 WebIDL `bridge.accessor` 并接入真实 Rust Canvas 2D 绘图与回读后端（保留 `painted` 页面状态计数） |
| `src/browser/webapi/canvas/OffscreenCanvas.zig` | `canvas2d`, `fingerprint` | L31, L78, L118, L133 | `width`/`height` 变更重置 2D/WebGL 后端；在 `fingerprint.webglEnabled` 开启时启用 WebGL 1/2；`convertToBlob` 编码 2D 或 WebGL RGBA PNG 字节流 |
| `src/browser/webapi/canvas/OffscreenCanvasRenderingContext2D.zig` | `canvas2d` | L24 | 全量 Offscreen 2D 状态属性改为 WebIDL `bridge.accessor` 并接入真实 Rust Canvas 2D 绘图与回读后端 |
| `src/browser/webapi/canvas/Path2D.zig` | `canvas2d` | L24 | 在 `page_arena` 记录路径命令并解析 `roundRect` 圆角数组，供 Rust 路径回放与命中测试 |
| `src/browser/webapi/canvas/TextMetrics.zig` | `canvas2d` | L25 | 全部 12 项文本度量属性改为 WebIDL `bridge.accessor` 并直接承载共享字形度量结果 |
| `src/browser/webapi/canvas/WebGLRenderingContext.zig` | `fingerprint` | L31–L490 (14 处) | 挂载 `webgl.Framebuffer` 并接入 `bufferData`/`vertexAttribPointer`/`uniform2f`/`uniform2fv`/`clearColor`/`clear`/`viewport`/`shaderSource`/`drawArrays`/`drawElements`/`readPixels` |
| `src/browser/webapi/canvas/WebGL2RenderingContext.zig` | `fingerprint` | L31–L835 (17 处) | 挂载 `webgl.Framebuffer` 并接入 `bufferData`/`vertexAttribPointer`/`uniform2f`/`uniform2fv`/`clearColor`/`clear`/`viewport`/`shaderSource`/`draw*`/`readPixels` |
| `src/browser/webapi/canvas/context2d.zig` | `canvas2d` | L36 | 共享 2D 绘图状态栈、变换、路径、文本、渐变、`putImageData`/`getImageData`/`drawImage` 桥接至 `lp.zenith.canvas_ffi` |
| `src/browser/webapi/canvas/webgl.zig` | `fingerprint` | L97, L222, L350, L391, L395, L396, L923 | 替换全部 `Lightpanda` 占位串为 Chrome/ANGLE OS/GPU 参数表，对齐 `MAX_*_COMPONENTS`/`MAX_VERTEX_OUTPUT_COMPONENTS`/`MAX_FRAGMENT_INPUT_COMPONENTS`/`MAX_COMBINED_*_UNIFORM_COMPONENTS` 与向量上限，补齐 `getSupportedExtensions`/`getExtension`（含 S3TC/RGTC/BPTC 动态更新 `COMPRESSED_TEXTURE_FORMATS`）/规范 `getShaderPrecisionFormat`、`bufferData`/`vertexAttribPointer`/`uniform2f`/`uniform2fv`、`const_frag_color`、GPU 调试参数真实 IPC 节流及 4x MSAA 确定性软件 `Framebuffer` 与 `readPixels` |
| `src/browser/webapi/css/CSSStyleDeclaration.zig` | `fingerprint`, `fonts` | L20, L91, L98, L130, L1627, L1682 | `computed` 样式枚举完整 Chrome 计算长属性表、序列化计算 `.font` 简写，并将初始 `.font-family` 与 HTML UA 字体默认（`font-weight`/`font-style`/`font-family`）单行委托至 `lp.zenith.canvas_ffi` |
| `src/browser/webapi/css/FontFace.zig` | `fonts` | L26 | 支持可选第 3 参 `descriptors`、二进制/字符串 `source`、`local(...)` 真实字库探测、`load()`/`loaded` 返回 `*FontFace` 或拒绝 `NetworkError` 及全量 WebIDL accessor |
| `src/browser/webapi/css/FontFaceSet.zig` | `fonts` | L34 | `status` 改 WebIDL accessor、`ready` 返回 `*FontFaceSet`、`check`/`load` 真实校验字库与集合、补齐 Setlike 迭代与增删清接口 |
| `src/browser/webapi/element/html/Canvas.zig` | `canvas2d`, `fingerprint` | L41, L89, L137, L167, L179 | `width`/`height` 变更重置 2D/WebGL 后端；在 `fingerprint.webglEnabled` 开启时启用 WebGL 1/2；`toDataURL`/`toBlob` 编码 2D 或 WebGL RGBA PNG |
| `src/browser/webapi/element/svg/TextContent.zig` | `fonts` | L45 | 接入共享字形度量并补齐 `getExtentOfChar`/`getStartPositionOfChar`/`getEndPositionOfChar` |
| `src/browser/webapi/webaudio/AnalyserNode.zig` | `fingerprint` | L17 | 新增 W3C WebAudio `AnalyserNode`（环缓冲、Blackman 窗、基-2 FFT、平滑与 4 个 `get*Data` 方法及单测） |
| `src/browser/webapi/webaudio/AudioNode.zig` | `fingerprint` | L35, L36, L68, L69, L79, L80, L381, L382 | 注册 `.analyser` 与 `.biquad_filter` 节点类型并在 `pull` 链路派发 `AnalyserNode.process` 与 `BiquadFilterNode.process` |
| `src/browser/webapi/webaudio/BaseAudioContext.zig` | `fingerprint` | L40, L41, L129, L197, L308, L312, L510, L511 | 新增 `createAnalyser()` 与 `createBiquadFilter()`、在 `renderQuantum` 拉动旁路 `AnalyserNode` 并在 `deinit` 覆盖 `.analyser`/`.biquad_filter` 分支 |
| `src/browser/webapi/webaudio/BiquadFilterNode.zig` | `fingerprint` | L17 | 新增 W3C WebAudio `BiquadFilterNode`（8 种滤波器类型、RBJ 二阶 IIR 逐通道滤波、`getFrequencyResponse` 与单测） |
| `src/browser/webapi/webaudio/OfflineAudioContext.zig` | `fingerprint` | L282 | 在 `renderSome()` 复制每量子渲染通道后单行调用 `lp.zenith.fingerprint.applyAudioSeed` 接入确定性音频指纹种子（`seed == 0` 零开销位级不变） |
| `src/rust/render/lib.rs` | `canvas2d`, `fonts`, `visual_style` | L25–L2404 (144 处) | 导出 Rust 模块 `canvas2d` 与 `font_metrics`；内嵌字体基线 `FONTS` 追加开源 Liberation 3 族与官方 SIL OFL `NotoSansSC-VF.ttf`（`wght` 100–900）并启用 `skrifa` 变体坐标、字重缓存键、PDF 导出变体静态 TTF 实例化与文字 alpha 绘制；扩展 `LpBox`/`LpRenderOpts`/`LpAbi` 实现画布底色、背景色、圆角、实线边框、透明度、内边距、`text-align` 与单轴横向裁剪 `BOX_CLIP_X` 光栅化及注释对齐 |
| `src/browser/tests/canvas/canvas_rendering_context_2d.html` | `canvas2d` | L177, L234 | 同步真实字形 `measureText` 区间与真实 `isPointInPath` 命中测试断言 |
| `src/browser/tests/canvas/canvas_serialization.html` | `canvas2d` | L37, L90 | 同步真实尺寸敏感 PNG 序列化与 64x32 Blob 体积断言 |
| `src/browser/tests/canvas/offscreen_canvas.html` | `canvas2d` | L71, L124 | 同步真实 64x64 OffscreenCanvas Blob 体积与真实 `measureText` 断言 |
| `src/browser/tests/canvas/webgl.html` | `fingerprint` | L87 | 同步 Chrome/ANGLE WebGL 参数、`getShaderPrecisionFormat` 整型精度与非空扩展表断言 |
| `src/browser/tests/css/font_face.html` | `fonts` | L27, L88 | 移除旧 stub `testing.diverges`（`status === "unloaded"` 与未声明/缺失本地字体加载语义现与 Chrome 一致） |
| `src/browser/tests/css/font_face_set.html` | `fonts` | L97 | 移除旧 stub `testing.diverges`（未声明字族 `load()` 按规范返回空数组） |
| `src/browser/tests/css/media_at_rule_cascade.html` | `fingerprint` | L54 | `(hover: hover)` 现已按 MQ4 实现，不支持特征用例改测 `(unknown-feature: 1)` |
| `src/browser/tests/css/media_query_list.html` | `fingerprint` | L94 | `(hover: hover)` 现已按 MQ4 实现，补充正向断言并将未知特征用例改测 `(unknown-feature: 1)` |
| `src/browser/tests/element/html/image.html` | `fingerprint` | L293 | 补充未挂载与无/空 `src` 图像保持 `0×0` 尺寸的回归用例 |
| `src/browser/tests/element/position.html` | `fingerprint`, `fonts` | L450, L2034 | 同步 `translateX` 中 `rotate(45deg)` 与百分比 `translateX(-100%)` 断言至 W3C CSS Transforms 精确解，并同步 `textWidths` 对齐共享 `measureText` 真实宽度 |
| `src/browser/tests/element/svg/text.html` | `fonts` | L56 | 移除旧 `testing.diverges` 并按共享真实字形校验 SVG 文本长度与包围盒 |
| `src/browser/tests/navigator/navigator.html` | `fingerprint` | L231 | 移除 `getBattery` 旧 `testing.diverges`，改测解析返回 `BatteryManager` |
| `src/browser/tests/net/xhr.html` | `identity` | L1438 | 同步 `xhr_request_headers` 断言：Zenith 放开 `Mozilla` UA 禁令，仍校验 `Sec-Ch-Ua` 固定头不被覆盖 |
| `src/browser/tests/net/fetch.html` | `identity` | L531 | 同步 `fetch_header_layers` 断言：Zenith 放开 `Mozilla` UA 禁令，仍校验 `Sec-Ch-Ua` 固定头不被覆盖 |
