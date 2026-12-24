<div align="center">

# zenith-browser

**专为 AI Agent 与安全自动化打造的超轻量反检测无头浏览器**

71 MiB 单可执行文件 · 无 Chromium · 零 JS 注入 · 内存比 Headless Chrome 省 32 倍

<p>
  <img src="https://img.shields.io/badge/Engine-Zig_0.17_%2B_V8_15.5_%2B_Rust-0f172a?style=flat-square" alt="Engine Zig 0.17 + V8 15.5 + Rust">
  <img src="https://img.shields.io/badge/Platform-Linux_x86__64_%7C_arm64-334155?style=flat-square" alt="Platform Linux x86_64 | arm64">
  <img src="https://img.shields.io/badge/Binary-71_MiB_单二进制-0e7490?style=flat-square" alt="71 MiB 单二进制">
  <img src="https://img.shields.io/badge/BrowserScan-100%25_真实性_%7C_未检出_Bot-047857?style=flat-square" alt="BrowserScan 100% 真实性">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0--only-d97706?style=flat-square" alt="AGPL-3.0-only 许可"></a>
</p>

<p>
  <a href="README.md"><strong>English</strong></a> &nbsp;|&nbsp; <strong>🌐 简体中文</strong>
</p>

<p>
  <a href="#为什么选择-zenith-browser">核心对比</a> ·
  <a href="#公网反检测实测">反检测实测</a> ·
  <a href="#性能与内存基准">性能基准</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#四种使用入口">四种入口</a> ·
  <a href="#9010-架构与上游同步">90/10 架构</a> ·
  <a href="#演进路线">演进路线</a> ·
  <a href="#许可证与致谢">许可证</a>
</p>

</div>

---

**`zenith-browser`** 是基于 [Lightpanda Browser](https://github.com/lightpanda-io/browser) 按严格 **90/10 隔离边界**二开的单二进制安全无头浏览器。静态链接 Zig `0.17.0`、预编译 V8 `15.5.35.13`、Rust（`html5ever`、`tiny-skia`、`parley`、`fontique`、`skrifa`、`png`）与 `libcurl`/BoringSSL，运行期仅依赖 `libc.so.6` 与 `libm.so.6`——无需 Chromium、无需 X11/GTK、零遥测上报。

全部自研能力收拢在 `src/zenith/` 独立目录中，原生提供 Chrome 级 TLS/HTTP2/WebAPI 反检测指纹、进程级 ICU 时区隔离、分级拟人输入、无侧信道 CDP `serve`、原生 W3C CSP Level 3 + 24 类 DOM Sink 观测，以及极省 token 的 AI Agent 交互闭环。

<p align="center">
  <img src="docs/assets/stealth-verification.png" width="100%" alt="zenith-browser 在 BrowserScan、CreepJS、BrowserLeaks WebRTC 与 Cloudflare 上的真机实测结果">
</p>

## 为什么选择 zenith-browser

| 维度 | **zenith-browser (`AGPL-3.0`)** | Headless Chrome / Playwright | Chromium 反检测改核分支 |
| :--- | :--- | :--- | :--- |
| **运行开销** | **71 MiB** 单二进制 · 峰值 **60.8 MiB** RSS（仅依赖 `libc`+`libm`） | `400+ MiB` 安装包 · 峰值 **1,969 MiB** RSS（重 `32.4×`） | `400–600+ MiB` 安装包 · 峰值 `1–2 GiB` RSS |
| **反检测实现** | **100% 引擎原生**（BoringSSL TLS、Chrome H2、Rust Canvas 2D/真字体、mDNS WebRTC、WebGL ANGLE、原生 ICU 时区）· **0 JS 注入、0 `zig-pkg/` 补丁** | 原生指纹易检出（`webdriver`、`Runtime.enable`、字体/WebGL/无头特征泄露） | 维护重型 C++ Chromium 补丁集，编译耗时数小时 |
| **AI Agent 顺手度** | 内置 **23 条常驻原子命令**（增量 `+`/`~`/`-` Diff）+ **55 个 `page.*` 批脚本** + **19 方法 Unix RPC** + **CDP** | 依赖外部封装库；整页快照冗长费 token | 偏桌面多账号 GUI / REST 管理 |
| **安全观测与护栏** | 每 Context SSRF/云元数据 `IpFilter`、`scope_hosts`、`--read-only`（同步阻断写 HTTP 与 `WebSocket.send()`）、原生 CSP L3 与 24 类 DOM Sink | 需自建外置 MITM 代理与易被绕过的 JS Hook 脚本 | 侧重防关联，缺少安全测绘与 DOM Sink 观测 |
| **故障隔离与自愈** | 1 Context = 1 独立 OS 线程 / V8 Isolate；死循环/OOM `29–32 ms` 恢复、`0` 孤儿进程 | 渲染进程崩溃易牵连或遗留僵尸 Chrome 进程树 | 按配置目录起独立重进程 |

### 核心能力

- **引擎原生反检测栈（`0` JS 注入、`0` `zig-pkg/` 补丁）**
  - **BoringSSL Chrome TLS**：启用扩展乱序、Chrome TLS 1.2/1.3 cipher 与 sigalg 顺序、GREASE、OCSP stapling、SCT、`h2` ALPS 新码点（`0x44cd`）与后量子混合密钥组 `X25519MLKEM768`（`0x11ec`）。
  - **Chrome HTTP/2 与有序请求头**：在 `build.zig` 通过 3 个 `nghttp2_*` 重定向宏发送 Chrome `SETTINGS`（`1/2/4/6`）、stream-0 `WINDOW_UPDATE=15663105` 与 `m,a,s,p` 伪头序；`Sec-Ch-Ua*` 仅限可信 HTTPS 与回环地址，明文 `ws://` 与 HTTPS→HTTP 降级重定向自动剥离。
  - **Rust 软件 RGBA Canvas 2D、真实桌面字体与 CSS Transform 几何**：基于 `tiny-skia` + `png` 实现真 2D 光栅化、脏矩形局部追踪、Blink 对齐整数像素 `TextMetrics` 包围盒与内存预算护栏；内嵌开源 DejaVu + Liberation Sans/Serif/Mono Regular 基线字体并自动扫描 `/usr/share/fonts`，将 CSS 系统字体关键字（`caption`/`menu`/`message-box`/`status-bar` 等）解析至实际加载的 OS 无衬线 UI 字体；按 W3C CSS Transforms Level 1/2 实现 `getBoundingClientRect()` / `getClientRects()` / `Range` 四角投影包围盒与标准已连接破损 `<img>` `16×16` 占位盒。
  - **零泄露 mDNS WebRTC、WebGL 1/2、WebAudio 与完整 WebAPI 表面**：引擎原生实现 W3C WebRTC 1.0（`RTCPeerConnection`、`webkitRTCPeerConnection`、`RTCDataChannel`、`RTCSessionDescription`、`RTCIceCandidate`、`RTCPeerConnectionIceEvent`），遵循 RFC 8829 产出 Chrome 对齐 SDP 能力与 RFC 6762 `<uuid>.local` mDNS 候选，结构性零真实 UDP/STUN 外发与零 IP 泄露；按操作系统提供 ANGLE GPU 参数/扩展表、按需动态 `COMPRESSED_TEXTURE_FORMATS`、4× MSAA 软件三角形光栅化、W3C `AnalyserNode` + `BiquadFilterNode` + 确定性 `audio_seed`、桌面任务栏/工具栏窗口几何、非无痕 `StorageManager.estimate()`、MQ4/MQ5 `MediaQuery`、60 Hz `requestAnimationFrame` 与确定性 `--fingerprint-seed <UINT64>`。
- **进程级原生 ICU 时区隔离（`--timezone <IANA>`）**：在进程级绑定原生 ICU 时区，Window 与 `DedicatedWorker` 的 `Date`/`Intl` 完全一致且零 JS 原型痕迹；同进程拒绝冲突时区，多时区并发通过独立会话或独立进程严格隔离。
- **分级拟人输入（`--input-mode auto|fast|human`）**：全路径填充真实 `screenX/Y`、`movementX/Y` 与按压 `pressure=0.5`；默认 `auto` 对本地/私网与 `crawl`/`verify` 走 `fast` 零额外延迟，对公网交互或显式 `human` 启用每标签光标记忆、最小加加速度 Bézier 轨迹、目标微抖动与自然击键节奏。
- **隐匿版 CDP `serve` 与可选护栏**：默认挂载 Chrome 身份并同步 `/json/version`、`Browser.getVersion` 与 `Emulation.setUserAgentOverride`；在 `Runtime.enable` 下以 V8 Inspector 惰性自有属性描述 `Error`/`DOMException`，零触发 `err.stack` / `Error.prepareStackTrace` 侧信道且保留真实 `objectId`；按需支持 `--block-private-ip`、`--scope-host`、`--read-only`。
- **安全与 SPA 观测底座**：每 Context 独立 `NetGuard`（VHost `resolve_map` + 隔离 `DnsShare`、SSRF/云元数据 `IpFilter`、`stub`/`patch_json` 响应规则）、原生 W3C CSP Level 3 + V8 `eval` 门禁、编译期 V8 绑定层 24 类 DOM Sink 观测，以及跨 `iframe` / Open+Closed Shadow DOM 的紧凑语义树（密码与敏感字段默认脱敏 `***`）。

---

## 公网反检测实测

以下结果均基于**未修改的公网检测页面**实机采集（`Linux x86_64`，`ReleaseSmall` 二进制 `1.1.0-dev.10+5986f4c`，单机房双栈出口 IP）。本项目仅对齐标准浏览器协议与 WebAPI，**不做任何 CAPTCHA 或 Cloudflare Turnstile 挑战绕过**。

| 检测站 | 实测结果 | 口径与边界说明 |
| :--- | :--- | :--- |
| **BrowserScan**（`browserscan.net`，3/3 POST API 均 `200`） | **对齐 `Chrome/137` UA + 匹配出口时区**：**`100%` 真实性 · `Bot Detection: NoDetection` · 非无痕**（`0` 扣分）<br>**默认 `Chrome/159` UA**：**`95%` · `NoDetection`** | 默认 `Chrome/159` 唯一扣分为 `-5% Different browser version`（BrowserScan 按引擎表面判定为 Chrome 137–140）。`WebGL`、`WebGL Report`、`Audio` 与 `Client Rects` 全部正常。 |
| **CreepJS**（`abrahamjuliot.github.io/creepjs`） | **`0 / 187` API 原型谎言 · `0` 行为谎言（`domRectLied=false`、`canvasLied=false`、`navLied=false`、`workerLied=0`）· `0% headless` · `0% stealth` · `0` 控制台报错** | 真实系统 UI 字体（`platform hints: "DejaVu Sans"`），`Fonts` 命中 `DejaVu Sans`、`Liberation Mono`、`Noto Color Emoji`、`Ubuntu`，WebRTC 产出合法 `.local` mDNS 候选；仅剩 2 条来自 CreepJS 2023 冻结 CSS/Window 版本表与 `Chrome/159` 代差。 |
| **BrowserLeaks WebRTC**（`browserleaks.com/webrtc`） | **`RTCPeerConnection: True` · `RTCDataChannel: True` · `No Leak`（无泄露）** · `Media Devices: True`（3 设备、空 label） | RFC 6762 mDNS 隐私模式，零真实 UDP/STUN 外发；`Local IP Address: -`、`Public IP Address: -`，Window 与 Worker 原生 ICU 时区一致。 |
| **Sannysoft**（`bot.sannysoft.com`） | **`0` 失败项（`57` 行检测 · `31` 项绿灯通过 · `Broken Image Dimensions: 16×16 passed`）** | 全部自动化/无头/WebDriver/Chrome/破图占位检测均 0 告警、0 失败。 |
| **Cloudflare 标准 HTTPS 443 样本（4 条）** | **`4/4` 全部穿过边缘直达源站**（`200` / `200` / `200` / `402` 源站响应） | 同批 3 条非标准端口样本（`:8080`、`:8443`）返回 `403 Access denied`；未执行任何挑战绕过。 |

<details>
<summary><strong>透明附录：<code>zenith-browser</code> 原生 <code>page.screenshot()</code> 实拍 CreepJS 样图</strong></summary>

`zenith-browser` 定位为超轻量非 Chromium 无头内核，当前内置 `page.screenshot()` 为极简排版渲染（完整 CSS 背景/卡片光栅化与内嵌 Noto Sans CJK 字体规划在[演进路线](#演进路线)中）。下图为 `./bin/zenith-browser` 未经修饰的原生截图输出（可见实时 mDNS `.local` WebRTC host 候选与对齐的 `America/New_York` 时区）：

<p align="center">
  <img src="docs/assets/creepjs-native-shot.png" width="85%" alt="zenith-browser 原生 layout 截图实拍 CreepJS">
</p>

</details>

---

## 性能与内存基准

基于 `browserbench -smoke`（Linux `x86_64`，宿主负载预检 `load1=1.86`、可用内存 `4,921.8 MiB`）与 **Headless Chrome 158** 在同一组 SPA 抓取、W3C CSP 与故障恢复语料下同机实测：

<p align="center">
  <img src="docs/assets/benchmark-vs-chrome.svg" width="100%" alt="zenith-browser 对比 Headless Chrome 158 性能与内存基准图">
</p>

| 指标 | `zenith-browser` | Headless Chrome 158 | 对比 |
| :--- | ---: | ---: | :--- |
| **中位延迟（`p50`）/ `p95`** | `204.0 ms` / `342.1 ms` | `2,263.0 ms` / `2,392.4 ms` | **`p50` 快 `11.1×`** |
| **峰值内存（`RSS`）** | `60.84 MiB` | `1,969.37 MiB` | **省内存 `32.4×`** |
| **总 CPU 时间** | `0.680 s` | `15.100 s` | **省 CPU `22.2×`** |
| **故障恢复（死循环 / 堆炸弹）** | `29 ms` / `32 ms`（`0` 孤儿进程） | `1,096 ms` / `1,050 ms` | 单 Context 秒级自愈 |
| **功能一致性** | `4/4` SPA 抓取 · `20/20` W3C CSP | `4/4` SPA 抓取 · `20/20` W3C CSP | 100% 持平 |

---

## 快速开始

### 环境要求

- **操作系统**：Linux（`x86_64` 或 `aarch64`）
- **工具链**：Zig `0.17.0`、Rust Cargo（`stable`）、`clang`、`make`、`curl`、`python3`
- **可选宿主机桌面字体**：二进制已内嵌 DejaVu + Liberation Sans/Serif/Mono Regular 开源基线；在宿主机/容器安装常见开源桌面字体包（`fonts-liberation fonts-dejavu-core fonts-freefont-ttf fonts-crosextra-carlito fonts-crosextra-caladea`）可自动丰富 `/usr/share/fonts` 真实字库。

构建脚本会先通过 `make download-v8` 拉取预编译 V8（`v0.6.7` / `15.5.35.13`）至 `.lp-cache/`，无需从源码编译 V8。

### 独立克隆、构建与自检

```bash
git clone git@github.com:b1ank1108/zenith-browser.git
cd zenith-browser

# 发布构建（默认 ReleaseSmall，x86_64 默认 -Dcpu=x86_64_v2，输出 ./bin/zenith-browser）
./scripts/build-browser.sh --release

# 开发调试构建、过滤单测或指定输出路径
./scripts/build-browser.sh --dev
./scripts/build-browser.sh --test zenith.cli
ZENITH_BROWSER_CPU=baseline ./scripts/build-browser.sh --release -o /tmp/zenith-browser

# 二进制健康自检
./bin/zenith-browser zenith-rpc --check
# {"ok":true,"version":"...","protocol_version":1}
```

### 单元测试与 90/10 审计门禁

```bash
make fmt
make test F="zenith"
make test F="cdp"
cargo test --manifest-path src/rust/Cargo.toml -p lightpanda-render
python3 -I scripts/browser-hook-ledger.py --check
python3 -I scripts/browser-upstream-surface.py
```

---

## 四种使用入口

<p align="center">
  <img src="docs/assets/cli-agent-demo.png" width="100%" alt="zenith-browser 常驻原子命令与 agent-exec 批脚本终端实操演示">
</p>

完整参数均可通过 `--help` 查看（`open --help`、`agent-exec --help`、`zenith-rpc --help`、`serve --help`）。

### 1. 默认常驻原子命令（23 条）

面向边探边做的 AI Agent 与交互式排障。自动拉起或复用 `default` 后台常驻会话（空闲 15 分钟自动退出，默认 `--load-mode full` 且允许写请求）；交互命令默认输出极省 token 的增量语义 Diff（`+`/`~`/`-`），全命令支持 `--session <NAME>` 与 `--json`，复接会话若参数与创建期冲突会显式告警。

| 分类 | 命令（共 23 条） | 核心参数与能力 |
| :--- | :--- | :--- |
| **导航** | `open`、`goto` | `--timezone`、`--fingerprint-seed`、`--input-mode`、`--read-only`、`--allow-private-ip`、`--viewport`、`--proxy`、`--state-file` |
| **观察与导出** | `snap`、`diff`、`read` | 跨 `iframe` 与 Shadow DOM 语义树、增量 Diff、Markdown 导出（`-i`、`--scope`、`--viewport-only`） |
| **交互动作** | `click`、`fill`、`type`、`press`、`hover`、`select`、`check`、`scroll` | 自动等待（默认 `3000 ms`）、可见性校验、增量 Diff 输出（可传 `--no-diff`） |
| **等待** | `wait` | 毫秒等待、`--state visible\|hidden\|attached\|detached`、`--url`、`--text`、`--fn`、`--network-idle` |
| **多标签/弹窗** | `tabs`、`new-tab`、`switch-tab`、`close-tab` | 多标签页与 `window.open` 弹窗切换管理（`page-<id>` / `<id>` / `main` / `root`） |
| **导出与调试** | `shot`、`logs`、`eval` | PNG 截图、`console.*` 与未捕获异常日志、页面 JS 求值 |
| **会话管理** | `status`、`close` | 状态查询、关闭前原子落盘状态（`--state-file`）与优雅停机（`--all`） |

定位器（`@N`、`loc=id:`、`loc=role:`、`loc=text:`、`loc=label:`、`loc=placeholder:`、`loc=href:`、`loc=css:`、`xpath=`、原始 CSS 及 `>> nth=k`）均支持跨 `iframe` 并穿透 Open/Closed Shadow DOM。

### 2. Code-based 批脚本（`agent-exec` · 55 个 `page.*` API）

一次提交多步异步 JS 流程（支持 stdin heredoc、`-e`、`-f`，上限 `1 MiB`，顶层 `await` + `return`）。通过 `--session` 与入口 1 共享会话和 `@N` 句柄；stdout 默认输出精简单行 JSON（传 `--full-output` 附带全量网络、Cookie、Storage、DOM Sink、CSP 与 WebSocket 轨迹）。

- **导航与多标签（10）**：`goto`、`back`、`forward`、`reload`、`url`、`title`、`newPage`、`pages`、`switchPage`、`closePage`
- **快照与导出（4）**：`snapshot`、`snapshotDiff`、`markdown`、`screenshot`
- **对话框与下载（3）**：`onDialog`、`dialogs`、`downloads`
- **交互与上传（15）**：`click`、`dblclick`、`rightClick`、`fill`、`type`、`press`、`hover`、`select`、`check`、`uncheck`、`setChecked`、`scroll`、`scrollIntoView`、`drag`、`setFiles`
- **等待原语（5）**：`waitFor`、`waitForFunction`、`waitForURL`、`waitForResponse`、`waitForNetworkIdle`
- **状态与护栏（10）**：`cookies`、`setCookie`、`deleteCookies`、`storage`、`setStorage`、`removeStorage`、`clearStorage`、`saveState`、`loadState`、`setReadOnly`
- **求值与观测（8）**：`evaluate`、`consoleLogs`、`networkLog`、`clearNetworkLog`、`mutatingBlocked`、`wsLog`、`sinkHits`、`csp`

```bash
./bin/zenith-browser agent-exec --no-snapshot --timezone UTC --fingerprint-seed 2026 <<'EOF'
await page.goto("data:text/html,<title>Demo</title><button id='btn' onclick='this.textContent=\"Done\"'>Go</button>");
await page.click("loc=id:btn");
const label = await page.evaluate(() => document.getElementById("btn").textContent);
const tz = await page.evaluate(() => Intl.DateTimeFormat().resolvedOptions().timeZone);
return { title: await page.title(), label, tz };
EOF
```

### 3. Unix Socket NDJSON RPC 服务端（`zenith-rpc`）

面向后端进程池与高并发调度接入。监听 `0600` 权限 Unix Domain Socket，1 Context = 1 独立 OS 线程 / V8 Isolate：

```bash
./bin/zenith-browser zenith-rpc \
  --unix-socket /tmp/zenith-browser.sock \
  --max-contexts 4 \
  --v8-max-heap-mb 256 \
  --watchdog-ms 25000 \
  --timezone UTC
```

完整 JSON-RPC 2.0 协议（`health`、`createContext`、`disposeContext`、`navigate`、`eval`、`discoverEvents`、`dispatchAction`、`snapshot`、`snapshotDiff`、`runScript`、`setReadOnly`、`saveState`、`loadState`、`newPage`、`pages`、`switchPage`、`closePage`、`consoleLogs` 等）、分段计时与错误码契约详见 [src/zenith/PROTOCOL.md](src/zenith/PROTOCOL.md)。

### 4. 标准 CDP 服务端（`serve` · Playwright / Puppeteer）

开箱即用的标准 CDP 接口（`127.0.0.1:9222` 或 `--unix-socket`），默认启用 Chrome 身份与 `Runtime.enable` 栈侧信道保护，按需挂载安全护栏：

```bash
./bin/zenith-browser serve --host 127.0.0.1 --port 9222 \
  --block-private-ip --scope-host example.com --read-only
```

```js
import { chromium } from 'playwright-core';

const browser = await chromium.connectOverCDP('http://127.0.0.1:9222');
const page = await (await browser.newContext()).newPage();
await page.goto('https://example.com');
console.log(await page.title());
await browser.close();
```

---

## 90/10 架构与上游同步

以 Lightpanda `c0df2338`（`2026-12-20`）为基线，全部改动受机器门禁严格约束在 90/10 隔离边界内：

```text
zenith-browser/
├── src/zenith/                 # 49 个自研 Zig 模块 + PROTOCOL.md（单文件均 <= 1,500 行）
├── src/rust/render/            # 软件 RGBA Canvas 2D（tiny-skia/png）+ 内嵌 DejaVu/Liberation 与共享字形度量
├── src/                        # 上游 Lightpanda 内核（97 文件、432 处审计标注 `// zenith-hook:`，0 zig-pkg 补丁）
├── scripts/
│   ├── build-browser.sh        # 可移植发布/调试构建与过滤单测脚本
│   ├── browser-hook-ledger.py  # 机器校验全仓 `// zenith-hook:` 与 UPSTREAM.md 台账一致
│   ├── browser-upstream-surface.py # 统计相对上游基线的行级改动面
│   ├── browser-upstream-sync.sh    # 基于 git merge-tree 的三方上游同步（--dry-run / --apply）
│   └── browser_upstream.py     # 上游缓存与挂载点解析公共库
├── UPSTREAM.md                 # 完整上游基线与挂载点台账
└── docs/assets/                # 自包含基准对比图与实测视觉资产
```

跟进上游 Lightpanda 新版本：

```bash
./scripts/browser-upstream-sync.sh --dry-run <upstream-ref>
./scripts/browser-upstream-sync.sh --apply <upstream-ref>
python3 -I scripts/browser-hook-ledger.py --check && make fmt && make test F="zenith"
```

详细模块清单与挂载点台账见 [UPSTREAM.md](UPSTREAM.md)，协议细节见 [src/zenith/PROTOCOL.md](src/zenith/PROTOCOL.md)。

---

## 演进路线

- **视觉截图与复杂 CSS 绘制完善**：内嵌开源 Noto Sans CJK 字体以支持完整中英文高质量 PNG 截图，并进一步完善 `page.screenshot()` 的背景/卡片光栅化表现。
- **预编译发布包**：提供 Linux `x86_64` / `arm64` 预编译单二进制与 SHA-256 校验清单。

---

## 许可证与致谢

- 本项目基于 [Lightpanda Browser](https://github.com/lightpanda-io/browser) 二次开发，保留全部原始版权声明。
- 遵循 **[AGPL-3.0-only](LICENSE)** 许可证（见 [LICENSING.md](LICENSING.md)）。
- 遥测功能已在 [src/telemetry/telemetry.zig](src/telemetry/telemetry.zig) 中永久关闭（`isDisabled()` 恒返回 `true`），任何构建与环境下均不生成安装 ID 或上报数据。
- **合规声明**：本项目面向授权 Web 自动化、安全研究、SPA 测绘与 AI Agent 工作流，使用者须遵守所在地法律法规及目标站点服务条款。
