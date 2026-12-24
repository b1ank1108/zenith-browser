# zenith-browser

`zenith-browser` 是基于 [Lightpanda Browser](https://github.com/lightpanda-io/browser) 按 90/10 隔离二开的自研轻量安全无头浏览器。引擎由 Zig 0.17.0、V8 15.5（预编译包 `v0.6.7` / `15.5.35.13`）、Rust（`html5ever`、`tiny-skia`、`parley`、`fontique`、`skrifa`、`png`）与 `libcurl`/BoringSSL 静态链接为单个可执行文件，不包含 Chromium，运行期仅依赖 `libc.so.6` 与 `libm.so.6`（Linux `ReleaseSmall` 产物约 `70 MiB`）。

与上游相比，本项目将全部自研逻辑收拢在 `src/zenith/` 独立目录中，面向通用 Web/SPA 自动化、安全观测与反检测场景提供常驻原子命令、`agent-exec` 批脚本、`zenith-rpc` JSON-RPC 服务端与隐匿版 CDP `serve` 四种使用入口，并默认永久关闭遥测。

## 核心能力

### 引擎原生反检测指纹

全部指纹对齐均在引擎与网络栈原生实现，0 JS 注入脚本、0 `zig-pkg/` 上游依赖补丁：

- **BoringSSL Chrome TLS**：启用扩展乱序、Chrome TLS 1.2/1.3 cipher 与 sigalg 顺序、GREASE、OCSP stapling、SCT、`h2` ALPS 新码点（`0x44cd`）与 `X25519MLKEM768` 混合后量子密钥组（`0x11ec`）。
- **Chrome HTTP/2**：在 `libcurl` 编译期通过 3 个 `nghttp2_*` 重定向宏发送 Chrome `SETTINGS`（1/2/4/6）、stream-0 `WINDOW_UPDATE=15663105`、伪头序 `m,a,s,p`（`:method`、`:authority`、`:scheme`、`:path`）与 Chrome 优先级规格。
- **有序 HTTP 请求头与单一来源身份**：按 Context 解析后的 `User-Agent` 与 `mobile` 统一推导 `Sec-Ch-Ua*`、Chrome 导航 `Accept`、`navigator.*`、`navigator.userAgentData`（含 `getHighEntropyValues` 过滤）、`window.chrome` 与桌面端内置 PDF `plugins`/`mimeTypes`。`Sec-Ch-Ua*` 仅向可信 HTTPS 与回环地址发送，明文 `ws://` 与跨协议降级重定向自动剥离。
- **Rust 软件 RGBA Canvas 2D 与共享字形度量**：由 `src/rust/render`（`tiny-skia` + `png`）实现真实 2D 绘图、脏矩形局部追踪与 RGBA PNG 序列化，与布局、`Range.getClientRects`、SVG 文本共享 `fontique`/`parley`/`skrifa` 字形度量，并实施单画布尺寸上限（`4096` / `2048×2048`）与单 `PageGroup` `64 MiB` 内存预算。
- **确定性 WebGL 1/2 与 WebAudio**：内置按操作系统区分的 ANGLE GPU 参数表、扩展表与 4x MSAA 确定性软件光栅化器（支持顶点缓冲与 `readPixels`）；提供 W3C `AnalyserNode`、`BiquadFilterNode` 与确定性 `audio_seed`（`seed=0` 零开销位级不变）。
- **完整 WebAPI 表面与确定性种子**：对齐 `Screen`、`Window`（桌面任务栏/工具栏几何）、`Navigator`、`WorkerNavigator`（隐藏 `globalPrivacyControl`）、`StorageManager.estimate()` 非无痕配额、`Permissions.query`、MQ4/MQ5 `MediaQuery` 与 60Hz `requestAnimationFrame`。传入 `--fingerprint-seed <UINT64>` 可跨重启复现同一硬件、屏幕、GPU、Canvas、WebGL 与 Audio 画像，不同种子自动差异化。

### 进程级原生 ICU 时区隔离

传入 `--timezone <IANA>`（如 `Europe/Vienna`、`Asia/Tokyo`、`UTC`）在进程级绑定原生 ICU 时区，Window 与 DedicatedWorker 的 `Date` / `Intl` 完全一致且无 JS 原型垫片痕迹。单进程内仅允许绑定单一时区，冲突时区、存在活跃宿主默认 Context 时尝试改绑或未知 IANA 标识均直接拒绝；跨任务需要使用不同时区时通过独立 `--session` 或独立 `zenith-rpc` 进程隔离。

### 分级拟人输入

通过 `--input-mode auto|fast|human` 控制鼠标与键盘行为。全路径事件均填充真实 `screenX/Y`、`movementX/Y` 与按压 `pressure=0.5`。在默认 `auto` 模式下，本地/私网目标及 `crawl`/`verify` 加载模式走 `fast` 直达路径；公网交互或显式指定 `human` 时启用每标签光标记忆、Bézier 最小加加速度轨迹、目标包围盒内微抖动与自然击键节奏。

### CDP `serve` 身份隐匿与可选护栏

- 默认挂载 Chrome 身份，`/json/version` 与 `Browser.getVersion` 单源同步，零 `Lightpanda` 标识泄露。
- `Emulation.setUserAgentOverride` 自动重算并同步 `platform`、`Sec-Ch-Ua*` 与 `userAgentMetadata`。
- `Runtime.enable` 下通过 V8 Inspector 惰性自有属性描述 `Error`/`DOMException`，阻断 `err.stack` 与 `Error.prepareStackTrace` 检测侧信道并保留真实 `objectId`。
- 兼容 Playwright/Puppeteer 响应式 `Page.handleJavaScriptDialog`。
- 默认无参数零开销直通（与标准 Chrome CDP 一致），访问不可信目标时可按需开启 `--block-private-ip`、`--scope-host <HOST>` 与 `--read-only`。

### 安全与自动化底座

- **每 Context 独立网络护栏**：支持 VHost `resolve_map` 与独立 `DnsShare`、`IpFilter` 私网/云元数据/硬 Bogon 阻断、`scope_hosts` 限域、可选 `--read-only`（拦截非安全 HTTP 方法含 `PROPFIND` 返回合成 204，并阻断 `WebSocket.send()` 记入 `mutating_blocked`），以及不触网的 `stub` 与改写 JSON 顶层字段的 `patch_json` 响应规则。
- **原生 W3C CSP Level 3 与 V8 `eval` 门禁**：完整支持 `script-src`/`script-src-elem`/`script-src-attr`/`default-src`/`base-uri`/`frame-ancestors`、`nonce`、`sha256/384/512`、`'strict-dynamic'`、`<meta>` CSP 与 `Report-Only`，并接入 V8 原生代码生成回调控制 `eval`/`Function`/字符串定时器。
- **24 类原生 DOM Sink 观测**：在编译期 V8 绑定层统一插桩 `innerHTML`、`outerHTML`、`document.write`、`DOMParser.parseFromString`、`location.*`、`script.src`、`dynamic_import`、`eval`、`Function` 等 24 类 Sink，采集截断调用栈、`frame_id` 与路由历史。
- **跨 iframe / Shadow DOM 语义快照与增量 Diff**：递归遍历主文档、已加载 `iframe` 与 Open/Closed Shadow DOM（深度上限 128 层），自动解析表单 `<label>` 与 ARIA 名称，默认将密码与敏感 `autocomplete` 字段值脱敏为 `***`，并输出带 `@N` 全局句柄的紧凑语义树与 `+`/`~`/`-` 增量 Diff。

## 实测性能与反检测基线

以下数据均来自实机测量（Linux `x86_64`，`ReleaseSmall` 二进制约 `70 MiB`）。

### 对比 Headless Chrome 158（`browserbench -smoke`）

测试条件：宿主负载预检 `load1=1.86`、可用内存 `4921.8 MiB`，同组抓取、CSP、DOM XSS 与稳定性用例对比。

| 指标 | `zenith-browser` | Headless Chrome 158 | 对比 |
|---|---:|---:|---|
| 延迟 `p50` / `p95` | `204.0 ms` / `342.1 ms` | `2263.0 ms` / `2392.4 ms` | `p50` 快 `11.1×` |
| 峰值 RSS | `60.84 MiB` | `1969.37 MiB` | 省内存 `32.4×` |
| 总 CPU 时间 | `0.680 s` | `15.100 s` | 省 CPU `22.2×` |
| `busy_loop` / `heap_bomb` 恢复 | `29 ms` / `32 ms`（`0` 孤儿进程） | — | 单 Context 自愈 |

同组功能核验：SPA 抓取 `4/4`、CSP `20/20` 与 Chrome 158 一致，DOM XSS 公开靶场 `6/6` + XSSMaze `4/4` 且 `0/4` 负样本误报。

### 公网指纹检测站与 Cloudflare 样本

测试条件：单机房双栈出口 IP、目标页面未修改。本项目仅对齐标准浏览器协议与 WebAPI，不做任何 CAPTCHA 或 Turnstile 挑战绕过。

| 测试目标 | 实测结果 | 备注 |
|---|---|---|
| **BrowserScan**（3 个真实 POST API 均 200） | 对齐 `Chrome/137.0.0.0` UA + 匹配出口时区：`100%` 真实性、`NoDetection`、`Incognito mode: No`（`0` 扣分）；默认 `Chrome/159.0.0.0` UA：`95%`、`NoDetection` | 默认 UA 仅因 BrowserScan 按引擎表面判定 Chrome 137–140 扣 `-5%` 版本差；`WebGL`、`WebGL Report`、`Audio`、`Client Rects` 均正常 |
| **CreepJS** | `0 / 187` API 原型谎言（0 corrupted）、`0% headless`、`0% stealth`、`0` 控制台报错、`23/23` 核心模块通过 | 存在 3 条内部语义/静态表差异（CSS `rotate` `getClientRects` 与 CreepJS 2023 冻结版本/WebGL 表） |
| **BrowserLeaks WebRTC** | `No Leak`，`Media Devices: True`（3 设备、空 label） | — |
| **Cloudflare 标准 HTTPS 443 样本（4 条）** | `4/4` 全部穿过边缘直达源站（`200 / 200 / 200 / 402`） | 同批 3 条非标准端口样本（`:8080`、`:8443`）返回 `403`；不做 CAPTCHA/Turnstile 绕过 |

## 快速开始：环境要求、构建与测试

### 工具链要求

- 操作系统：Linux（`x86_64` 或 `aarch64`）
- Zig：`0.17.0`
- Rust：Cargo（stable 工具链）
- 系统工具：`clang`、`make`、`curl`、`python3`

构建脚本会先调用 `make download-v8` 下载预编译 V8 归档（`v0.6.7` / `15.5.35.13`）至 `.lp-cache/`，跳过源码编译 V8。

### 独立克隆与构建

```bash
git clone git@github.com:b1ank1108/zenith-browser.git
cd zenith-browser

# 发布构建（默认 ReleaseSmall，x86_64 默认 cpu=x86_64_v2，产物输出至 ./bin/zenith-browser）
./scripts/build-browser.sh --release

# 开发调试构建、按过滤词运行单测或自定义输出路径
./scripts/build-browser.sh --dev
./scripts/build-browser.sh --test zenith.cli
ZENITH_BROWSER_CPU=baseline ./scripts/build-browser.sh --release -o /tmp/zenith-browser

# 二进制能力自检
./bin/zenith-browser zenith-rpc --check
# 输出示例：{"ok":true,"version":"...","protocol_version":1}
```

可用环境变量：

- `ZENITH_BROWSER_OUT`：覆写输出二进制路径（默认 `./bin/zenith-browser`，也可通过 `-o <path>` 指定）。
- `ZENITH_BROWSER_OPTIMIZE`：覆写发布优化等级（默认 `ReleaseSmall`）。
- `ZENITH_BROWSER_CPU`：覆写目标 CPU 架构（`x86_64` 默认 `x86_64_v2`，其余架构默认 `baseline`）。

### 单元测试与 90/10 审计门禁

```bash
# Zig 格式检查
make fmt

# Zenith 与 CDP 单元测试（含 0 内存泄漏校验）
make test F="zenith"
make test F="cdp"

# Rust Canvas 2D 与共享字形度量测试
cargo test --manifest-path src/rust/Cargo.toml -p lightpanda-render

# 90/10 上游挂载点台账与改动面审计
python3 -I scripts/browser-hook-ledger.py --check
python3 -I scripts/browser-upstream-surface.py
```

## 四种使用入口与速查示例

查看各子命令完整帮助：`./bin/zenith-browser open --help`、`./bin/zenith-browser agent-exec --help`、`./bin/zenith-browser zenith-rpc --help`、`./bin/zenith-browser serve --help`。

### 入口 1：23 条默认常驻原子命令

适合交互式探索、逐步调试与低 token 增量观测。命令默认复用名为 `default` 的后台常驻会话（默认空闲 15 分钟自动退出，默认 `--load-mode full` 且允许写请求）；所有交互动作命令执行后默认输出紧凑增量 Diff（`+`/`~`/`-`），全命令均支持 `--session <NAME>` 与 `--json`。复接已存活会话时，若传入与创建期不一致的参数（如 `--timezone`、`--fingerprint-seed`、`--input-mode`、`--load-mode`、`--proxy`），命令会在文本输出打印 `warning:` 并在 JSON 的 `warnings` 数组中告警。

| 分类 | 命令（共 23 条） | 说明 |
|---|---|---|
| 导航 | `open`、`goto` | 拉起或复用常驻会话并导航，默认输出紧凑快照；支持 `--timezone`、`--fingerprint-seed`、`--input-mode`、`--read-only`、`--allow-private-ip`、`--viewport`、`--proxy`、`--state-file` 等 |
| 观察与导出 | `snap`、`diff`、`read` | 拍语义快照、查看相对上次快照的增量 Diff、导出可读 Markdown（支持 `-i`、`--no-iframes`、`--scope`、`--viewport-only`） |
| 交互动作 | `click`、`fill`、`type`、`press`、`hover`、`select`、`check`、`scroll` | 自动等待（默认 `3000 ms`）并校验可见性，动作后输出增量 Diff（`--no-diff` 可跳过） |
| 等待 | `wait` | 等待毫秒、元素状态（`--state visible\|hidden\|attached\|detached`）、URL（`--url`）、文本（`--text`）、JS 条件（`--fn`）或网络空闲（`--network-idle`） |
| 多标签 | `tabs`、`new-tab`、`switch-tab`、`close-tab` | 列举、新建、切换（支持 `page-<id>`/`<id>`/`main`/`root`）与关闭标签页/弹窗 |
| 调试与截图 | `shot`、`logs`、`eval` | 导出 PNG 截图、读取 `console.*`/未捕获异常日志、在当前页求值 JS 表达式 |
| 会话管理 | `status`、`close` | 查看当前或全部会话状态；关闭会话并回收守护（支持 `--state-file <PATH>` 关闭前落盘或 `--all`） |

定位器支持 `@N`、`loc=id:<id>`、`loc=role:<role>[name="..."]`、`loc=text:"..."`、`loc=label:"..."`、`loc=placeholder:"..."`、`loc=href:<url>`、`loc=css:<sel>`、`xpath=<expr>` 与原始 CSS，均可跨 `iframe` 并穿透 Open/Closed Shadow DOM；多节点匹配时追加 `>> nth=k` 消歧。

```bash
# 打开页面并启动 default 常驻会话
./bin/zenith-browser open https://example.com --timezone Asia/Tokyo --fingerprint-seed 42 --input-mode auto

# 查看交互元素快照与增量交互
./bin/zenith-browser snap -i
./bin/zenith-browser fill 'loc=label:"Username"' demo_user
./bin/zenith-browser click 'loc=role:button[name="Sign In"]'
./bin/zenith-browser wait --url '*/dashboard*' --timeout-ms 10000

# 查看标签页、控制台日志，并在关闭前持久化 Cookie/Storage 状态
./bin/zenith-browser tabs --json
./bin/zenith-browser logs --level error
./bin/zenith-browser close --state-file /tmp/session-state.json
```

### 入口 2：`agent-exec` Code-based 批脚本

适合已知多步流程与自动化采集。通过 stdin heredoc（`<<'EOF'`）、`-e`/`--eval` 或 `-f`/`--file` 提交一段异步 JS（支持顶层 `await` 与 `return`），内置 55 个 `page.*` API，默认向 stdout 输出精简单行 JSON（传 `--full-output` 附带 `captured_requests`、`cookies`、`storage`、`sink_hits`、`csp_headers`、`csp_violations`、`ws_frames`）。传入 `--session default` 可与入口 1 共享同一后台会话与 `@N` 句柄。

常用参数：

| 参数 | 默认值 | 说明 |
|---|---|---|
| `-e, --eval <SCRIPT>` / `-f, --file <PATH>` / stdin | stdin | 批脚本来源（脚本上限 `1 MiB`） |
| `--url <URL>` | 空 | 执行脚本前先导航到的初始 URL |
| `--timeout-ms <INT>` | `30000` | 单次批脚本总超时预算（`100..600000`） |
| `--load-mode <MODE>` | `full` | 资源加载模式：`full`、`crawl` 或 `verify` |
| `--timezone <IANA>` | 宿主默认 | 进程级原生 ICU 时区标识 |
| `--fingerprint-seed <UINT64>` | `0` | 确定性指纹种子（`0` 为默认画像） |
| `--input-mode <MODE>` | `auto` | 分级拟人输入模式：`auto`、`fast` 或 `human` |
| `--read-only` / `--allow-private-ip` | `false` / `false` | 开启只读拦截 / 放行回环与 RFC1918 私网（云元数据始终阻断） |
| `--full-output` / `--no-snapshot` | `false` / `false` | 输出全量轨迹数组 / 跳过末尾快照 |
| `--viewport <WxH>` / `--mobile` | `1366x768` / `false` | 初始视口尺寸 / 移动端 Chrome 画像 |
| `--accept-language <VAL>` / `--header <K:V>` | `en-US,en;q=0.9` / 无 | 覆写语言头 / 额外请求头（可重复） |
| `--scope-host <HOST>` / `--proxy <URL>` | 无 | 限制出网域（可重复）/ 上游 HTTP 或 SOCKS 代理 |
| `--ignore-cert-errors` / `--no-ignore-cert-errors` | `true` | 忽略或严格校验 TLS 证书（亦支持 `=true\|false`） |
| `--init-script <PATH>` / `--response-rules <PATH>` | 无 | 跨 frame 前置 JS（可重复，总计 ≤ `256 KiB`）/ JSON 响应规则 |
| `--download-dir <PATH>` / `--state-file <PATH>` | 无 | 启用下载落盘目录 / 启动前加载并退出前原子保存状态文件 |
| `--session <NAME>` / `--list-sessions` / `--close-session <NAME>` | 空 | 复用或管理命名常驻会话（`--idle-timeout-ms` 默认 `900000`） |

55 个 `page.*` API 分组：

- **导航与多标签（10）**：`goto`、`back`、`forward`、`reload`、`url`、`title`、`newPage`、`pages`、`switchPage`、`closePage`
- **快照与导出（4）**：`snapshot`、`snapshotDiff`、`markdown`、`screenshot`
- **对话框与下载（3）**：`onDialog`、`dialogs`、`downloads`
- **交互与上传（15）**：`click`、`dblclick`、`rightClick`、`fill`、`type`、`press`、`hover`、`select`、`check`、`uncheck`、`setChecked`、`scroll`、`scrollIntoView`、`drag`、`setFiles`
- **等待原语（5）**：`waitFor`、`waitForFunction`、`waitForURL`、`waitForResponse`、`waitForNetworkIdle`
- **状态与护栏（10）**：`cookies`、`setCookie`、`deleteCookies`、`storage`、`setStorage`、`removeStorage`、`clearStorage`、`saveState`、`loadState`、`setReadOnly`
- **求值与观测（8）**：`evaluate`、`consoleLogs`、`networkLog`、`clearNetworkLog`、`mutatingBlocked`、`wsLog`、`sinkHits`、`csp`

可执行示例（离线 `data:` 页面，无外部网络依赖）：

```bash
./bin/zenith-browser agent-exec --no-snapshot --timezone UTC <<'EOF'
await page.goto("data:text/html,<title>Demo</title><button id='btn' onclick='this.textContent=\"Done\"'>Go</button>");
await page.click("loc=id:btn");
const label = await page.evaluate(() => document.getElementById("btn").textContent);
const tz = await page.evaluate(() => Intl.DateTimeFormat().resolvedOptions().timeZone);
return { title: await page.title(), label, tz };
EOF
```

### 入口 3：`zenith-rpc` Unix Socket NDJSON JSON-RPC 2.0 服务端

面向后端服务或高并发控制面接入。监听 `0600` 权限的绝对路径 Unix Domain Socket，每个 Context 绑定独立的 Browser/V8 Isolate 线程，就绪后向 stdout 刷出单行 JSON 握手信号。

```bash
./bin/zenith-browser zenith-rpc \
  --unix-socket /tmp/zenith-browser.sock \
  --max-contexts 4 \
  --v8-max-heap-mb 256 \
  --watchdog-ms 25000 \
  --timezone UTC \
  --idle-timeout-ms 0
```

就绪信号：

```json
{"ready":true,"socket":"/tmp/zenith-browser.sock","version":"...","protocol_version":1,"pid":12345}
```

协议提供 19 个 `Zenith.*` 方法（`health`、`createContext`、`disposeContext`、`navigate`、`eval`、`discoverEvents`、`dispatchAction`、`runDOMXSSProbe`、`snapshot`、`snapshotDiff`、`runScript`、`setReadOnly`、`saveState`、`loadState`、`newPage`、`pages`、`switchPage`、`closePage`、`consoleLogs`），完整字段契约、分段计时与错误码定义见 [src/zenith/PROTOCOL.md](src/zenith/PROTOCOL.md)。

### 入口 4：`serve` 标准 CDP 服务端

用于接入现有 Playwright 或 Puppeteer 脚本。默认监听 `127.0.0.1:9222`（也支持 `--unix-socket <ABS_PATH>`），默认附带 Chrome 身份与 `Runtime.enable` 侧信道保护，按需传入护栏参数即可限制出网范围与写操作：

```bash
# 启动标准 CDP 服务端（按需追加可选护栏）
./bin/zenith-browser serve \
  --host 127.0.0.1 \
  --port 9222 \
  --block-private-ip \
  --scope-host example.com \
  --read-only
```

Playwright 接入示例：

```js
import { chromium } from 'playwright-core';

const browser = await chromium.connectOverCDP('http://127.0.0.1:9222');
const context = await browser.newContext();
const page = await context.newPage();
await page.goto('https://example.com');
console.log(await page.title());
await browser.close();
```

Puppeteer 接入示例：

```js
import puppeteer from 'puppeteer-core';

const browser = await puppeteer.connect({
  browserWSEndpoint: 'ws://127.0.0.1:9222',
});
const context = await browser.createBrowserContext();
const page = await context.newPage();
await page.goto('https://example.com', { waitUntil: 'networkidle0' });
console.log(await page.title());
await context.close();
await browser.disconnect();
```

## 90/10 架构与上游同步

仓库以 Lightpanda `c0df2338`（`2026-12-20`）为迁入基线，按 90/10 边界隔离自研代码与上游代码：

- `src/zenith/`：47 个自研 Zig 模块与 [src/zenith/PROTOCOL.md](src/zenith/PROTOCOL.md)，承载 CLI 入口、身份/指纹引擎、TLS/HTTP2 伪装、Rust Canvas FFI 桥、进程级时区、拟人输入、CDP 护栏/隐匿、网络护栏、CSP、DOM Sink 观测、语义快照、`agent-exec` 宿主 SDK 与 `zenith-rpc` 线程池。
- `src/`（除 `src/zenith/`）：保持上游 Lightpanda 原貌，仅在 93 个文件中保留 391 处带 `// zenith-hook: <module>` 注释的轻量挂载点，不修改 `zig-pkg/` 上游依赖。
- `scripts/`：独立构建、审计与上游同步工具：
  - [scripts/build-browser.sh](scripts/build-browser.sh)：下载预编译 V8、生成内嵌 V8 snapshot 并构建开发/发布二进制或运行单测。
  - [scripts/browser-hook-ledger.py](scripts/browser-hook-ledger.py)：扫描 `src/` 全部 `zenith-hook:` 标注并与 [UPSTREAM.md](UPSTREAM.md) 台账逐项核验。
  - [scripts/browser-upstream-surface.py](scripts/browser-upstream-surface.py)：统计相对上游基线的改动文件与行级改动面。
  - [scripts/browser-upstream-sync.sh](scripts/browser-upstream-sync.sh)：基于 `git merge-tree` 的上游同步脚本，支持 `--dry-run` 预演与 `--apply` 三方合入。
  - [scripts/browser_upstream.py](scripts/browser_upstream.py)：上述审计脚本共享的上游缓存读取与钩子解析库。

跟进上游 Lightpanda 新提交的工作流：

```bash
# 1. 只读预演冲突文件与冲突块数量（不改动工作区）
./scripts/browser-upstream-sync.sh --dry-run <upstream-ref>

# 2. 工作区干净时三方合入上游变更
./scripts/browser-upstream-sync.sh --apply <upstream-ref>

# 3. 解决冲突、更新 UPSTREAM.md 基线 SHA 与挂载点台账后运行审计与单测
python3 -I scripts/browser-hook-ledger.py --check
python3 -I scripts/browser-upstream-surface.py
make fmt && make test F="zenith" && make test F="cdp"
```

详细挂载点清单与上游同步边界见 [UPSTREAM.md](UPSTREAM.md)，RPC 协议细节见 [src/zenith/PROTOCOL.md](src/zenith/PROTOCOL.md)。

## 许可证与致谢

- 本项目基于 [Lightpanda Browser](https://github.com/lightpanda-io/browser) 二次开发，保留原始版权声明。
- 本项目遵循 [AGPL-3.0-only](LICENSE) 许可证（见 [LICENSING.md](LICENSING.md)）。
- 所有遥测功能已在 [src/telemetry/telemetry.zig](src/telemetry/telemetry.zig) 中默认永久关闭（`isDisabled()` 恒返回 `true`），任何构建与环境变量下均不生成安装 ID、不向 Lightpanda 上报数据。
