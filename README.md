<div align="center">

# zenith-browser

**Lightweight, Anti-Detect Headless Browser Built for AI Agents & Security Automation**

Single 71 MiB native binary · Zero Chromium · Zero JS injection · 32× less memory than Headless Chrome

<p>
  <img src="https://img.shields.io/badge/Engine-Zig_0.17_%2B_V8_15.5_%2B_Rust-0f172a?style=flat-square" alt="Engine Zig 0.17 + V8 15.5 + Rust">
  <img src="https://img.shields.io/badge/Platform-Linux_x86__64_%7C_arm64-334155?style=flat-square" alt="Platform Linux x86_64 | arm64">
  <img src="https://img.shields.io/badge/Binary-71_MiB_Single_Executable-0e7490?style=flat-square" alt="71 MiB Single Binary">
  <img src="https://img.shields.io/badge/BrowserScan-100%25_Authentic_%7C_No_Bot-047857?style=flat-square" alt="BrowserScan 100% Authentic">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-AGPL--3.0--only-d97706?style=flat-square" alt="AGPL-3.0-only License"></a>
</p>

<p>
  <strong>🌐 English</strong> &nbsp;|&nbsp; <a href="README.zh-CN.md"><strong>简体中文</strong></a>
</p>

<p>
  <a href="#why-zenith-browser">Why zenith-browser</a> ·
  <a href="#live-anti-detect-verification">Stealth Verification</a> ·
  <a href="#performance-benchmarks">Benchmarks</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#four-interfaces">Interfaces</a> ·
  <a href="#9010-architecture--upstream-sync">90/10 Architecture</a> ·
  <a href="#roadmap">Roadmap</a> ·
  <a href="#license--acknowledgments">License</a>
</p>

</div>

---

**`zenith-browser`** is a single-binary headless browser forked from [Lightpanda Browser](https://github.com/lightpanda-io/browser) under a strict **90/10 isolation boundary**. Statically linking Zig `0.17.0`, prebuilt V8 `15.5.35.13`, Rust (`html5ever`, `tiny-skia`, `parley`, `fontique`, `skrifa`, `png`), and `libcurl`/BoringSSL, it requires only `libc.so.6` and `libm.so.6` at runtime — no Chromium, no X11/GTK, no browser profile bloat, and zero telemetry.

All custom capabilities live under `src/zenith/`, delivering native Chrome-aligned TLS/HTTP2/WebAPI stealth, process-level ICU timezone isolation, tiered humanized input, side-channel-free CDP `serve`, W3C CSP Level 3 + 24 DOM Sink observability, and token-efficient AI Agent workflows.

<p align="center">
  <img src="docs/assets/stealth-verification.png" width="100%" alt="zenith-browser live public stealth verification across BrowserScan, CreepJS, BrowserLeaks WebRTC, and Cloudflare">
</p>

## Why zenith-browser

| Capability | **zenith-browser (`AGPL-3.0`)** | Headless Chrome / Playwright | Chromium Anti-Detect Forks |
| :--- | :--- | :--- | :--- |
| **Runtime Footprint** | **71 MiB** single binary · **60.8 MiB** peak RSS (`libc` + `libm` only) | `400+ MiB` install · **1,969 MiB** peak RSS (`32.4×` heavier) | `400–600+ MiB` install · `1–2 GiB` peak RSS |
| **Anti-Detect Implementation** | **100% engine-native** (BoringSSL TLS, Chrome H2, Rust Canvas 2D/Fonts, mDNS WebRTC, WebGL ANGLE, ICU TZ) · **0 JS patches**, **0 `zig-pkg/` forks** | Stock fingerprint (`webdriver`, `Runtime.enable`, font/WebGL/headless leaks) | Heavy C++ Chromium patches; long multi-hour rebuilds |
| **AI Agent Ergonomics** | Built-in **23 persistent atomic CLI commands** (incremental `+`/`~`/`-` diff) + **55 `page.*` batch SDK** + **19-method Unix RPC** + **CDP** | External wrapper libraries; verbose full-DOM snapshots | Primarily desktop GUI / REST profile managers |
| **Security & Isolation** | Per-context SSRF/metadata `IpFilter`, `scope_hosts`, `--read-only` (blocks mutating HTTP & `WebSocket.send()`), native W3C CSP L3 & 24 DOM Sinks | Requires external MITM proxy + fragile page-injected JS hooks | Focused on multi-account privacy, not security observability |
| **Fault Containment** | 1 Context = 1 isolated OS thread/V8 Isolate; `29–32 ms` busy-loop/OOM recovery, `0` orphan processes | Shared renderer crashes or zombie Chrome trees | Heavy per-profile OS processes |

### Core Pillars

- **Engine-Native Anti-Detect Stack (`0` JS Injection, `0` `zig-pkg/` Patches)**
  - **BoringSSL Chrome TLS**: Extension permutation, Chrome TLS 1.2/1.3 cipher & sigalg ordering, GREASE, OCSP stapling, SCT, `h2` ALPS (`0x44cd`), and post-quantum `X25519MLKEM768` (`0x11ec`).
  - **Chrome HTTP/2 & Ordered Headers**: Compile-time `nghttp2_*` redirection in `build.zig` emitting Chrome `SETTINGS` (`1/2/4/6`), stream-0 `WINDOW_UPDATE=15663105`, and `m,a,s,p` pseudo-header ordering; `Sec-Ch-Ua*` strictly gated to trustworthy HTTPS/loopback and stripped on plaintext `ws://` and HTTPS→HTTP downgrades.
  - **Rust Software RGBA Canvas 2D, Real Desktop Fonts & CSS Transform Geometry**: Real 2D rasterization (`tiny-skia` + `png`) with dirty-rect tracking, integer-pixel `TextMetrics` bounds, per-canvas (`4096` / `2048×2048`) and per-`PageGroup` (`64 MiB`) memory guards; bundles open-source DejaVu + Liberation Sans/Serif/Mono Regular TTFs alongside live `/usr/share/fonts` discovery and resolves CSS system font keywords (`caption`/`menu`/`message-box`/`status-bar`) to real loaded OS sans-serif fonts; W3C CSS Transforms Level 1/2 2D/3D quad projection in `getBoundingClientRect()` / `getClientRects()` / `Range` and standard `16×16` connected broken-`<img>` placeholder boxes.
  - **Zero-Leak mDNS WebRTC, WebGL 1/2, WebAudio & WebAPI Surface**: Native W3C WebRTC 1.0 (`RTCPeerConnection`, `webkitRTCPeerConnection`, `RTCDataChannel`, `RTCSessionDescription`, `RTCIceCandidate`, `RTCPeerConnectionIceEvent`) implementing RFC 8829 SDP capabilities and RFC 6762 `<uuid>.local` mDNS host candidates with structurally zero UDP/STUN sockets and zero IP leakage; OS-matched ANGLE GPU parameter/extension tables, dynamic `COMPRESSED_TEXTURE_FORMATS`, 4× MSAA software triangle rasterization, W3C `AnalyserNode` + `BiquadFilterNode` + seeded `OfflineAudioContext` (`audio_seed`), desktop screen/window geometry, non-incognito `StorageManager.estimate()`, MQ4/MQ5 `MediaQuery`, 60 Hz `requestAnimationFrame`, and deterministic `--fingerprint-seed <UINT64>`.
- **Process-Level Native ICU Timezone Isolation (`--timezone <IANA>`)**: Binds native ICU timezone across Window and `DedicatedWorker` with zero JS prototype hooks; rejects conflicting timezone requests in the same process so multi-timezone concurrency stays strictly isolated by process/session.
- **Tiered Humanized Input (`--input-mode auto|fast|human`)**: Populates realistic `screenX/Y`, `movementX/Y`, and `pressure=0.5` everywhere. Default `auto` stays `fast` on localhost/private targets and `crawl`/`verify` modes, while applying per-tab cursor memory, minimum-jerk Bézier trajectories, target micro-jitter, and natural keystroke timing on public interactive pages or explicit `human`.
- **Stealth CDP `serve` & Optional Guardrails**: Defaults to aligned Chrome identity across `/json/version`, `Browser.getVersion`, and `Emulation.setUserAgentOverride`; blocks `Runtime.enable` `err.stack` / `Error.prepareStackTrace` side channels via lazy V8 Inspector own-property inspection while preserving real `objectId`; supports optional `--block-private-ip`, `--scope-host`, and `--read-only`.
- **Security & SPA Observability**: Per-context `NetGuard` (VHost `resolve_map` + isolated `DnsShare`, cloud-metadata/SSRF `IpFilter`, `stub`/`patch_json` response rules), native W3C CSP Level 3 + V8 `eval` gate, 24 compile-time V8-bound DOM Sink observers, and cross-iframe / Open+Closed Shadow DOM compact semantic trees with sensitive-field masking (`***`).

---

## Live Anti-Detect Verification

Measured on unmodified public detectors (`Linux x86_64`, `ReleaseSmall` binary `1.1.0-dev.10+5986f4c`, single datacenter dual-stack IP). `zenith-browser` aligns standard browser protocols and WebAPIs and **never implements CAPTCHA or Cloudflare Turnstile bypasses**.

| Detector | Observed Result | Notes & Scope |
| :--- | :--- | :--- |
| **BrowserScan** (`browserscan.net`, 3/3 POST APIs `200`) | **Aligned `Chrome/137` UA + matching exit TZ**: **`100%` Authenticity · `Bot Detection: NoDetection` · `Incognito: No`** (`0` deductions)<br>**Default `Chrome/159` UA**: **`95%` · `NoDetection`** | Only deduction on default `Chrome/159` is `-5% Different browser version` (BrowserScan infers Chrome 137–140 from engine surface). `WebGL`, `WebGL Report`, `Audio`, and `Client Rects` all pass. |
| **CreepJS** (`abrahamjuliot.github.io/creepjs`) | **`0 / 187` API prototype lies · `0` behavior lies (`domRectLied=false`, `canvasLied=false`, `navLied=false`, `workerLied=0`) · `0% headless` · `0% stealth` · `0` console errors** | Real loaded system UI font (`platform hints: "DejaVu Sans"`), `Fonts` (`DejaVu Sans`, `Liberation Mono`, `Noto Color Emoji`, `Ubuntu`), and mDNS `.local` WebRTC host candidate. Only 2 remaining version-table diffs come from CreepJS's frozen 2023 CSS/Window tables vs `Chrome/159`. |
| **BrowserLeaks WebRTC** (`browserleaks.com/webrtc`) | **`RTCPeerConnection: True` · `RTCDataChannel: True` · `No Leak`** · `Media Devices: True` (3 devices, `n/a` labels) | RFC 6762 mDNS-only privacy mode with zero UDP/STUN egress; `Local IP Address: -`, `Public IP Address: -`, Window/Worker ICU timezone aligned. |
| **Sannysoft** (`bot.sannysoft.com`) | **`0` failed checks (`57` rows · `31` passed · `Broken Image Dimensions: 16×16 passed`)** | All bot/headless/WebDriver/Chrome/broken-image checks pass with zero warnings or failures. |
| **Cloudflare HTTPS 443 Samples (4 targets)** | **`4/4` passed Cloudflare edge to origin** (`200` / `200` / `200` / `402` origin responses) | Non-standard port probes (`:8080`, `:8443`) returned `403 Access denied`; no challenge bypass attempted. |

<details>
<summary><strong>Transparent Native Renderer Sample (<code>zenith-browser</code>'s own <code>page.screenshot()</code> on CreepJS)</strong></summary>

`zenith-browser` is a lightweight non-Chromium headless engine. Its built-in `page.screenshot()` currently performs minimalist text-and-box layout (full CSS backgrounds/cards and bundled Noto Sans CJK fonts are tracked in the [Roadmap](#roadmap)). Below is an unmodified native capture from `./bin/zenith-browser` showing the live mDNS `.local` WebRTC candidate and aligned ICU timezone:

<p align="center">
  <img src="docs/assets/creepjs-native-shot.png" width="85%" alt="Unmodified zenith-browser native layout screenshot on CreepJS showing live mDNS .local WebRTC candidate and America/New_York timezone">
</p>

</details>

---

## Performance Benchmarks

Measured via `browserbench -smoke` on Linux `x86_64` (`load1=1.86`, `4,921.8 MiB` available RAM) against **Headless Chrome 158** over the same SPA crawl, W3C CSP, and fault-recovery suite:

<p align="center">
  <img src="docs/assets/benchmark-vs-chrome.svg" width="100%" alt="zenith-browser vs Headless Chrome 158 benchmark comparison">
</p>

| Metric | `zenith-browser` | Headless Chrome 158 | Delta |
| :--- | ---: | ---: | :--- |
| **Median Latency (`p50`) / `p95`** | `204.0 ms` / `342.1 ms` | `2,263.0 ms` / `2,392.4 ms` | **`11.1×` faster (`p50`)** |
| **Peak Memory (`RSS`)** | `60.84 MiB` | `1,969.37 MiB` | **`32.4×` less RAM** |
| **Total CPU Time** | `0.680 s` | `15.100 s` | **`22.2×` less CPU** |
| **Fault Recovery (`busy_loop` / `heap_bomb`)** | `29 ms` / `32 ms` (`0` orphans) | `1,096 ms` / `1,050 ms` | Per-Context self-healing |
| **Functional Parity** | `4/4` SPA Crawl · `20/20` W3C CSP | `4/4` SPA Crawl · `20/20` W3C CSP | Exact parity |

---

## Quick Start

### Requirements

- **OS**: Linux (`x86_64` or `aarch64`)
- **Toolchain**: Zig `0.17.0`, Rust Cargo (`stable`), `clang`, `make`, `curl`, `python3`
- **Optional Host Desktop Fonts**: The binary already embeds DejaVu + Liberation Sans/Serif/Mono Regular; installing standard Linux font packages (`fonts-liberation fonts-dejavu-core fonts-freefont-ttf fonts-crosextra-carlito fonts-crosextra-caladea`) enriches real `/usr/share/fonts` font discovery automatically.

The build script automatically fetches prebuilt V8 (`v0.6.7` / `15.5.35.13`) into `.lp-cache/` via `make download-v8` — no V8 source compile required.

### Clone, Build & Verify

```bash
git clone git@github.com:b1ank1108/zenith-browser.git
cd zenith-browser

# Release build (ReleaseSmall, x86_64 defaults to -Dcpu=x86_64_v2, outputs ./bin/zenith-browser)
./scripts/build-browser.sh --release

# Dev build, filtered Zig unit tests, or custom output path
./scripts/build-browser.sh --dev
./scripts/build-browser.sh --test zenith.cli
ZENITH_BROWSER_CPU=baseline ./scripts/build-browser.sh --release -o /tmp/zenith-browser

# Binary health check
./bin/zenith-browser zenith-rpc --check
# {"ok":true,"version":"...","protocol_version":1}
```

### Unit Tests & 90/10 Audit Gates

```bash
make fmt
make test F="zenith"
make test F="cdp"
cargo test --manifest-path src/rust/Cargo.toml -p lightpanda-render
python3 -I scripts/browser-hook-ledger.py --check
python3 -I scripts/browser-upstream-surface.py
```

---

## Four Interfaces

<p align="center">
  <img src="docs/assets/cli-agent-demo.png" width="100%" alt="zenith-browser persistent atomic CLI and agent-exec batch execution terminal demo">
</p>

Run `--help` on any entry point for full flags (`open --help`, `agent-exec --help`, `zenith-rpc --help`, `serve --help`).

### 1. Persistent Atomic CLI (23 Commands)

Built for exploratory AI Agents and interactive debugging. Automatically starts or reuses the background `default` session (15-minute idle timeout, `--load-mode full`, mutating requests enabled by default). Every interaction outputs a token-saving incremental semantic diff (`+`/`~`/`-`), supports `--session <NAME>` and `--json`, and warns explicitly when reattaching with conflicting creation flags.

| Group | Commands (23) | Highlights |
| :--- | :--- | :--- |
| **Navigation** | `open`, `goto` | `--timezone`, `--fingerprint-seed`, `--input-mode`, `--read-only`, `--allow-private-ip`, `--viewport`, `--proxy`, `--state-file` |
| **Observation** | `snap`, `diff`, `read` | Cross-iframe & Shadow DOM semantic tree, incremental diff, Markdown export (`-i`, `--scope`, `--viewport-only`) |
| **Interaction** | `click`, `fill`, `type`, `press`, `hover`, `select`, `check`, `scroll` | Auto-wait (`3000 ms` default), visibility check, incremental diff output (`--no-diff` optional) |
| **Waiting** | `wait` | Sleep ms, `--state visible\|hidden\|attached\|detached`, `--url`, `--text`, `--fn`, `--network-idle` |
| **Tabs & Popups** | `tabs`, `new-tab`, `switch-tab`, `close-tab` | Multi-tab and `window.open` management (`page-<id>` / `<id>` / `main` / `root`) |
| **Export & Debug** | `shot`, `logs`, `eval` | PNG capture, `console.*` / exception logs, JS evaluation |
| **Lifecycle** | `status`, `close` | Session inspection, state persistence (`--state-file`), clean daemon shutdown (`--all`) |

Locators (`@N`, `loc=id:`, `loc=role:`, `loc=text:`, `loc=label:`, `loc=placeholder:`, `loc=href:`, `loc=css:`, `xpath=`, raw CSS, plus `>> nth=k`) traverse `iframe`s and Open/Closed Shadow DOM seamlessly.

### 2. Code-Based Batch Execution (`agent-exec` · 55 `page.*` APIs)

Submit multi-step async JS scripts via stdin heredoc (`<<'EOF'`), `-e`, or `-f` (up to `1 MiB`, top-level `await` + `return`). Shares sessions and `@N` handles with the Atomic CLI via `--session`. Emits compact single-line JSON by default (`--full-output` adds full network, cookies, storage, DOM sink, CSP, and WebSocket traces).

- **Navigation & Tabs (10)**: `goto`, `back`, `forward`, `reload`, `url`, `title`, `newPage`, `pages`, `switchPage`, `closePage`
- **Snapshots & Export (4)**: `snapshot`, `snapshotDiff`, `markdown`, `screenshot`
- **Dialogs & Downloads (3)**: `onDialog`, `dialogs`, `downloads`
- **Actions & Upload (15)**: `click`, `dblclick`, `rightClick`, `fill`, `type`, `press`, `hover`, `select`, `check`, `uncheck`, `setChecked`, `scroll`, `scrollIntoView`, `drag`, `setFiles`
- **Waits (5)**: `waitFor`, `waitForFunction`, `waitForURL`, `waitForResponse`, `waitForNetworkIdle`
- **State & Guardrails (10)**: `cookies`, `setCookie`, `deleteCookies`, `storage`, `setStorage`, `removeStorage`, `clearStorage`, `saveState`, `loadState`, `setReadOnly`
- **Eval & Telemetry (8)**: `evaluate`, `consoleLogs`, `networkLog`, `clearNetworkLog`, `mutatingBlocked`, `wsLog`, `sinkHits`, `csp`

```bash
./bin/zenith-browser agent-exec --no-snapshot --timezone UTC --fingerprint-seed 2026 <<'EOF'
await page.goto("data:text/html,<title>Demo</title><button id='btn' onclick='this.textContent=\"Done\"'>Go</button>");
await page.click("loc=id:btn");
const label = await page.evaluate(() => document.getElementById("btn").textContent);
const tz = await page.evaluate(() => Intl.DateTimeFormat().resolvedOptions().timeZone);
return { title: await page.title(), label, tz };
EOF
```

### 3. Unix Socket NDJSON RPC (`zenith-rpc`)

Designed for backend pools and high-concurrency orchestrators. Listens on a `0600` Unix Domain Socket with 1 Context = 1 dedicated OS thread/V8 Isolate:

```bash
./bin/zenith-browser zenith-rpc \
  --unix-socket /tmp/zenith-browser.sock \
  --max-contexts 4 \
  --v8-max-heap-mb 256 \
  --watchdog-ms 25000 \
  --timezone UTC
```

Full JSON-RPC 2.0 contract (`health`, `createContext`, `disposeContext`, `navigate`, `eval`, `discoverEvents`, `dispatchAction`, `snapshot`, `snapshotDiff`, `runScript`, `setReadOnly`, `saveState`, `loadState`, `newPage`, `pages`, `switchPage`, `closePage`, `consoleLogs`, and more), stage timings, and error codes are documented in [src/zenith/PROTOCOL.md](src/zenith/PROTOCOL.md).

### 4. Standard CDP Server (`serve` · Playwright / Puppeteer)

Drop-in CDP endpoint (`127.0.0.1:9222` or `--unix-socket`) with Chrome identity, `Runtime.enable` stack-trace stealth, and optional security guardrails:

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

## 90/10 Architecture & Upstream Sync

Forked from Lightpanda `c0df2338` (`2026-12-20`) with machine-enforced separation:

```text
zenith-browser/
├── src/zenith/                 # 49 self-contained Zig modules + PROTOCOL.md (every file <= 1,500 lines)
├── src/rust/render/            # Software RGBA Canvas 2D (tiny-skia/png) + bundled DejaVu/Liberation & shared font metrics
├── src/                        # Upstream Lightpanda core (97 files, 432 audited `// zenith-hook:` markers, 0 zig-pkg patches)
├── scripts/
│   ├── build-browser.sh        # Portable release/dev build & filtered test runner
│   ├── browser-hook-ledger.py  # Machine audit of every `// zenith-hook:` line against UPSTREAM.md
│   ├── browser-upstream-surface.py # Line-level diff measurement vs upstream base commit
│   ├── browser-upstream-sync.sh    # 3-way git merge-tree upstream sync (--dry-run / --apply)
│   └── browser_upstream.py     # Shared upstream cache & hook parser
├── UPSTREAM.md                 # Full hook ledger & upstream tracking baseline
└── docs/assets/                # Self-contained README benchmark & verification visuals
```

Syncing with newer upstream Lightpanda commits:

```bash
./scripts/browser-upstream-sync.sh --dry-run <upstream-ref>
./scripts/browser-upstream-sync.sh --apply <upstream-ref>
python3 -I scripts/browser-hook-ledger.py --check && make fmt && make test F="zenith"
```

See [UPSTREAM.md](UPSTREAM.md) for the complete module inventory and hook ledger, and [src/zenith/PROTOCOL.md](src/zenith/PROTOCOL.md) for the RPC contract.

---

## Roadmap

- **Visual Screenshot & CSS Paint Polish**: Bundle open-source Noto Sans CJK fonts for crisp multilingual PNG rendering and expand CSS background/card visual rasterization in `page.screenshot()`.
- **Prebuilt Release Artifacts**: Automated Linux `x86_64` / `arm64` static release binaries with SHA-256 checksums.

---

## License & Acknowledgments

- Built upon [Lightpanda Browser](https://github.com/lightpanda-io/browser); all original copyright notices are preserved.
- Licensed under **[AGPL-3.0-only](LICENSE)** (see [LICENSING.md](LICENSING.md)).
- Telemetry is permanently disabled in [src/telemetry/telemetry.zig](src/telemetry/telemetry.zig) (`isDisabled()` always returns `true`); no installation IDs or usage reports are ever transmitted.
- **Intended Use**: Designed for authorized web automation, security research, SPA crawling, and AI Agent workflows. Users are responsible for complying with applicable laws and target site Terms of Service.
