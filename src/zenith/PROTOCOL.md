# Zenith-Browser Unix Socket NDJSON RPC 协议契约（`Zenith.*` v1）

## 传输层
- **CLI 启动**：
  `zenith-browser zenith-rpc --unix-socket <abs_path> [--max-contexts 4] [--v8-max-heap-mb 256] [--watchdog-ms 25000] [--idle-timeout-ms 0] [--timezone <IANA>] [--log-level warn]`
  - `--idle-timeout-ms`：默认 `0`（不自动退出）；`> 0` 时在无活跃 RPC 请求持续满该时长后自动优雅退出并删除 socket 文件（供命名会话后台守护复用）。
  - `--timezone`：可选 IANA 时区标识（如 `Europe/Vienna`、`Asia/Tokyo`、`UTC`）；启动即绑定该进程的原生 ICU 时区，单进程内全部 Context 的 Window 与 Worker 一致且拒绝冲突时区；未知 IANA 标识在启动时立即报错退出。
- **Socket 权限**：监听 Unix Domain Socket，权限 `0600`（启动前清理同路径残留 socket 文件）。
- **就绪信号**：Socket 监听成功后立刻向 `stdout` 输出单行 JSON 并 flush：
  `{"ready":true,"socket":"<abs_path>","version":"<ver>","protocol_version":1,"pid":<int>}`
- **帧格式**：NDJSON（每条 JSON-RPC 2.0 消息为单行 UTF-8 JSON，以 `\n` 结尾，单行上限 `16 MiB`）。
- **连接模型**：支持单连接串行或多连接并发（每条连接可复用发起多次请求；每个 `context_id` 绑定独立 Browser/V8 Isolate 线程，互不阻塞）。

## 信封格式
- 请求：`{"jsonrpc":"2.0","id":1,"method":"Zenith.<name>","params":{...}}`
- 成功响应：`{"jsonrpc":"2.0","id":1,"result":{...}}`
- 错误响应：`{"jsonrpc":"2.0","id":1,"error":{"code":-32001,"message":"...","kind":"transient|permanent|stalled|heap_limit|invalid_params|context_not_found|internal"}}`

## 分段计时

`Zenith.navigate`、`Zenith.discoverEvents` 和 `Zenith.dispatchAction` 的 `result.timings` 按次返回非负毫秒数，保留微秒精度。五个阶段互斥，之和小于或等于 `total`。未归类的工作（如参数解析、导航初始化、DOM 采集）只计入 `total`。

| 字段 | 计时范围 |
|---|---|
| `total` | Context 线程从进入方法处理器到写入 `timings` 前的单调时钟耗时。排队、计时字段自身的编码、JSON-RPC 信封和传输耗时不计入。 |
| `network_wait` | 采样区间任一端有在途、排队或延迟的 HTTP 请求，或区间内新增了非 `stub` 响应记录时，计入该区间的非 CPU 时间。并发请求共用同一段等待。 |
| `idle_wait` | 相邻两轮事件循环之间，若无上述 HTTP 活动、无新增响应、轮首无 V8 后台任务且下一轮仍有定时任务，计入扣除线程 CPU 后等待任务就绪的时间。 |
| `parse` | 主文档 Navigation Timing 的 `responseEnd` 到 `domInteractive` 与采样区间的交集，最多计入该区间的线程 CPU 时间。包括解析期间同步执行的脚本。缺少时间点时为 0。 |
| `js_exec` | 同步动作派发（含定位）及有任务活动的事件循环轮次中，扣除 `parse` 后的线程 CPU 时间。轮首有就绪宏任务或 V8 前台任务、轮内产生任务或收到响应均视为有任务活动。包含微任务和同轮原生回调。 |
| `serialize` | 从初始化结果 JSON 写入器到写完原有字段的墙钟耗时，包括 `discoverEvents` 逐项生成选择器和 XPath 的时间。 |

导航和动作在每轮事件循环开始时及导航或动作函数返回时采样，动作另在派发前采样。每段的线程 CPU 时间以同段墙钟为上限，差值为非 CPU 时间。按轮估算时，线程被系统抢占的时间可能计入等待，`js_exec` 无法单独分离 V8 指令耗时。`discoverEvents` 不驱动事件循环，前四个分段（网络、空等、解析、JS）均为 0。

## 方法列表（全小写 `snake_case` 字段）

### 1. `Zenith.health`
- Params: `{}`
- Result: `{"version":"...","protocol_version":1,"active_contexts":0,"max_contexts":4,"rss_bytes":0,"pid":0}`

### 2. `Zenith.createContext`
- Params:
  - `user_agent` (string, optional; 允许含 `Mozilla`，空则按 `mobile` 选用内置现代桌面/移动 Chrome 稳定版 UA（与 `internal/browserua/chrome_stable.go` 单一来源同步）；`Sec-Ch-Ua`/`Sec-Ch-Ua-Mobile`/`Sec-Ch-Ua-Platform`、`navigator.platform`/`appVersion`/`vendor`、`navigator.userAgentData` 与 `getHighEntropyValues`、`window.chrome`、`navigator.plugins`/`mimeTypes` 全部由解析后的 UA 与 `mobile` 推导，单一来源)
  - `accept_language` (string, optional; 默认 `"en-US,en;q=0.9"`)
  - `mobile` (bool, default false)
  - `viewport_width` (int, default 1366), `viewport_height` (int, default 768)
  - `proxy_url` (string, optional)
  - `resolve_map` (`[{"host":"...","port":443,"ip":"..."}]`, optional)
  - `scope_hosts` (`["..."]`, optional; 非空时仅允许匹配主机/子域出网，含非法或无法归一化条目时 `createContext` 返回 `invalid_params`，绝不放宽为无限制)
  - `allow_private_ip` (bool, default false; true 时放行 loopback/RFC1918 私网，但仍在 socket 层硬拦截云元数据与硬 Bogon CIDR `169.254.0.0/16,100.100.100.200/32,0.0.0.0/8,fe80::/10,fd00:ec2::254/128`)
  - `allow_mutating` (bool, default true; 显式设为 false 时拦截全部 RFC 9110 非安全方法（含 PROPFIND）返回合成 204 并记录，`WebSocket.send()` 发送帧不出网、以 `method="WS_SEND"` 记入 `mutating_blocked`；运行中可通过 `Zenith.setReadOnly` 切换)
  - `download_dir` (string, optional; 设置后开启浏览器下载落盘至该目录并记录下载事件，不设时按默认禁止落盘)
  - `load_mode` (`"crawl"|"verify"|"full"`, default `"crawl"`)
  - `csp_enforce` (bool, default true)
  - `sink_observe` (bool, default true)
  - `ignore_cert_errors` (bool, default true)
  - `v8_max_heap_mb` (int, optional)
  - `watchdog_ms` (int, optional)
  - `timezone` (string, optional; IANA 时区标识如 `"Europe/Vienna"`、`"Asia/Tokyo"`、`"UTC"`。单 `zenith-rpc` 进程绑定单一原生 ICU 时区并同步 Window 与 Worker：省略或空串继承进程已绑定时区，未绑定时使用宿主默认时区；首次传入非空时区且无活跃宿主默认 Context 时完成进程级 ICU 绑定；与进程已绑定时区冲突、存在活跃宿主默认 Context 时尝试绑定、或传入非法/未知 IANA 标识均返回 JSON-RPC `-32602` / `kind="invalid_params"`)
  - `fingerprint_seed` (uint64, default `0`; 确定性指纹种子，非 `0` 时按 `(seed, identity)` 派生一致的硬件/屏幕/GPU/存储/Canvas/WebGL/Audio 画像)
  - `input_mode` (`"auto"|"fast"|"human"`, default `"auto"`; 分级拟人输入模式：`auto` 对本地/私网及 `crawl`/`verify` 走 `fast`，公网交互或 `human` 启用 Bézier 轨迹与自然击键节奏；非法取值返回 `-32602` / `kind="invalid_params"`)
  - `headers` (`map[string]string`, optional)
  - `header_origins` (`["https://example.com"]`, optional; 非空时仅向归一化 origin 匹配的请求附加 `headers`，跨源重定向自动剥离，含非法或无法归一化条目时 `createContext` 返回 `invalid_params`，绝不放宽为无限制；为空时对当前 Context 全部请求附加)
  - `cookies` (`[{"name":"","value":"","domain":"","path":"/","url":"","secure":false,"http_only":false,"same_site":"strict|lax|none","expires":1700000000}]`, optional; `same_site` 不区分大小写，`none` 须配 `secure: true`；`expires` 为有限 Unix 秒级时间戳，已过期条目自动跳过，非法值返回 `invalid_params`)
  - `init_scripts` (`["..."]`, optional; 每个 frame（含 iframe）的主世界在页面任何脚本之前按数组顺序执行；总长度上限 `256 KiB`)
  - `response_rules` (array, optional; 按数组顺序取第一条命中的规则，命中后在 `api_requests` 条目上标记 `rule`)：
    ```json
    [{
      "url_pattern": "https://app.test/api/*",
      "methods": ["GET", "POST"],
      "resource_types": ["xhr", "fetch"],
      "action": "stub|patch_json",
      "status": 200,
      "content_type": "application/json",
      "body": {"code": 0},
      "set_if_present": {"code": 0},
      "merge": {"data": {}}
    }]
    ```
    - `url_pattern` (string, 必填)：匹配完整 URL，区分大小写；`*` 匹配任意长度（含空）字符，不支持正则
    - `methods` (`[string]`, optional)：不区分大小写，支持 `*`；缺省或空数组匹配任意方法
    - `resource_types` (`[string]`, optional)：取值为 `document|xhr|script|fetch|stylesheet|eventsource|image|audio|video|text_track|worker|beacon|download`，支持 `*`；缺省为 `["xhr","fetch"]`，空数组匹配任意类型
    - `action` (必填)：`stub` 不出网，直接以 `status`（默认 200）、`content_type`（默认 `application/json`）、`body` 构造响应，只读模式下被 stub 的 POST/PUT/DELETE/PATCH 不进 `mutating_blocked`；`patch_json` 照常出网，响应体为 JSON 对象且不超过 `2 MiB` 时改写顶层字段后交给页面，否则原样放行
    - `body` (string | object | array, optional, 仅 `stub`)：字符串原样作为响应体，其他 JSON 值序列化后作为响应体；缺省为空
    - `set_if_present` (object, optional, 仅 `patch_json`)：只覆盖响应中已存在的顶层键
    - `merge` (object, optional, 仅 `patch_json`)：无条件写入顶层键（在 `set_if_present` 之后应用）
    - `status` (int `100..599`, optional)：`stub` 的响应状态码；`patch_json` 仅在改写生效时替换状态码
    - 非法 JSON、未知 `action`、字段类型不符时 `createContext` 返回 `invalid_params`
- Result: `{"context_id":"ctx-1"}`

### 3. `Zenith.disposeContext`
- Params: `{"context_id":"ctx-1"}`
- Result: `{"ok":true,"rss_bytes":0}`

### 4. `Zenith.navigate`
- Params: `{"context_id":"ctx-1","url":"https://...","wait_mode":"spa|balanced|fast","timeout_ms":12000,"max_html_bytes":524288,"reset_capture":true}`
- Result:
  ```json
  {
    "ok": true,
    "final_url": "",
    "fragment": "",
    "status": 200,
    "title": "",
    "html": "",
    "csp_headers": [],
    "has_message_listener": false,
    "message_listener_sources": [],
    "links": [],
    "script_urls": [],
    "forms": [{"action":"","method":"GET","inputs":[]}],
    "api_requests": [{"method":"GET","url":"","status":200,"content_type":"","resource_type":"","request_headers":{},"response_headers":{},"body_snippet":"","post_data":"","rule":"stub|patch_json","failed":true,"error_text":"net::ERR_BLOCKED_BY_CORS"}],
    "mutating_blocked": [{"method":"POST","url":"","content_type":"","headers":{},"body_snippet":"","source":""}],
    "sink_hits": [{"sink":"","snippet":"","stack":"","frame_id":""}],
    "csp_violations": [{"directive":"","blocked_uri":"","sample":"","policy":""}],
    "route_history": [],
    "timings": {"network_wait":2.5,"parse":0.45,"js_exec":1.2,"idle_wait":0,"serialize":0.3,"total":5.1}
  }
  ```
- `api_requests[].rule`：命中 `response_rules` 时为该规则的 `action`（`stub` 或 `patch_json`），未命中时省略该字段；`page.networkLog()` 返回的条目格式相同
- `api_requests[].failed` / `error_text`：请求失败、超时、被 CORS 或 `scope_hosts` 阻断时返回 `failed: true` 与 `error_text`（如 `net::ERR_BLOCKED_BY_CORS`、`net::ERR_BLOCKED_BY_CLIENT`、`net::ERR_CONNECTION_REFUSED`、`net::ERR_ABORTED`），`status` 为 `0` 且不泄露跨源响应体；成功响应省略这两个字段；内部请求（如 CORS preflight / `robots.txt`）与已记入 `mutating_blocked` 的写取消不重复记入

### 5. `Zenith.eval`
- Params: `{"context_id":"ctx-1","expression":"...","timeout_ms":5000}`
- Result: `{"ok":true,"value":null,"error":""}`

### 6. `Zenith.discoverEvents`
- Params: `{"context_id":"ctx-1","max_events":40}`
- Result: `{"events":[{"id":"","selector":"","xpath":"","tag":"","text":"","href":"","event":"","action":"","source":"","bucket":"","attrs":{},"bounds":{"x":0,"y":0,"w":0,"h":0}}],"timings":{"network_wait":0,"parse":0,"js_exec":0,"idle_wait":0,"serialize":0.03,"total":0.1}}`

### 7. `Zenith.dispatchAction`
- Params:
  ```json
  {
    "context_id": "ctx-1",
    "action": "click|dblclick|right_click|fill|type|submit|hover|press|select|check|uncheck|set_checked|scroll|scroll_into_view|drag",
    "target": "",
    "value": "",
    "dest_target": "",
    "wait_ms": 1500,
    "auto_wait_ms": 0,
    "checked": true,
    "x": 0,
    "y": 0,
    "delta_x": 0,
    "delta_y": 0
  }
  ```
  - 全部定位器（`@N`、`loc=id:`、`loc=role:`、`loc=href:`、`loc=text:`、`loc=label:`、`loc=placeholder:`、`loc=css:`、`xpath=`、原始 CSS 及后缀 `>> nth=k`）均跨 `iframe` 并穿透 Open/Closed Shadow DOM
  - `click` / `dblclick` / `right_click` / `check` / `uncheck` / `set_checked` / `drag` 校验目标可见性并自动滚入视口；`fill` 支持 `contenteditable` 富文本编辑区；`select` 支持按 `option.value` 或可见文本/`label` 匹配；`auto_wait_ms > 0` 时对延迟渲染或尚未可见的目标轮询动态刷新快照直至就绪或超时
- Result: `{"ok":true,"error_kind":"","error_code":"","error":"","before_url":"","after_url":"","scroll_x":0,"scroll_y":0,"new_apis":[],"new_links":[],"new_sink_hits":[],"new_mutating":[],"timings":{"network_wait":0,"parse":0,"js_exec":0.8,"idle_wait":300,"serialize":0.02,"total":301}}`（`error_code`、`scroll_x`、`scroll_y` 仅在有值时输出）

### 8. `Zenith.runDOMXSSProbe`
- Params:
  ```json
  {
    "context_id": "ctx-1",
    "url": "",
    "vector": "query|raw_search|fragment|fragment_kv|postmessage|window_name|pathname|referer",
    "param": "",
    "canary": "",
    "payloads": [{"sink":"","payload":"","token":""}],
    "per_case_timeout_ms": 3500,
    "postmessage_mode": false,
    "postmessage_templates": []
  }
  ```
- Result:
  ```json
  {
    "sink_hits": [],
    "probe_confirmed": false,
    "matched_token": "",
    "matched_payload": "",
    "matched_sink": "",
    "snippet": "",
    "stack": "",
    "csp_violations": [],
    "csp_raw": ""
  }
  ```

### 9. `Zenith.snapshot`
- Params: `{"context_id":"ctx-1","interactive_only":false,"max_bytes":65536,"include_iframes":true,"scope":"","viewport_only":false}`
  - 递归遍历主文档、已加载 `iframe` 与 Open/Closed Shadow DOM（深度上限 `128` 层），解析 `<label for>`、包裹 `<label>`、`aria-labelledby` 与 `<input type=...>`，对 `type="password"` 及敏感 `autocomplete` 字段值默认脱敏为 `***`
  - `scope` (string, optional)：限定子树快照范围，支持 `@N`、`loc=id:`、`loc=css:` 或 CSS 选择器；`viewport_only` (bool, default false)：仅输出当前视口内的可见语义节点
- Result:
  ```json
  {
    "url": "",
    "title": "",
    "content": "",
    "refs": [{"ref":"@1","frame_id":"main","backend_node_id":1,"role":"","name":"","stable_locator":""}]
  }
  ```

### 10. `Zenith.runScript`
- Params: `{"context_id":"ctx-1","script":"","timeout_ms":30000,"interactive_only":false,"include_iframes":true,"include_trace":false,"include_snapshot":true,"max_snapshot_bytes":65536}`
  - 预算约束：`script` 上限 `1 MiB`；`timeout_ms` 默认 `30000`、最小 `100`、上限 `600000`；脚本内 `page.waitFor(ms)` 与 `waitForNetworkIdle({ idleMs })` 上限 `120000`
  - 精简默认契约：`include_trace` 默认 `false`，仅返回精简字段，省略 `captured_requests`、`cookies`、`storage`、`sink_hits`、`csp_headers`、`csp_violations`、`ws_frames`；传入 `include_trace: true` 返回全量轨迹；`include_snapshot` 默认 `true`，传入 `false` 时跳过末尾快照并省略 `snapshot` 字段
- Result（默认精简输出；带 `*` 的字段仅在 `include_trace: true` 时返回）：
  ```json
  {
    "ok": true,
    "result": null,
    "logs": [],
    "page_console": [{"level":"log|warning|error","source":"console_api|javascript|exception|rejection","text":"","url":"","line":0,"timestamp":0}],
    "mutating_blocked": [{"method":"POST","url":"","content_type":"","headers":{},"body_snippet":"","source":""}],
    "snapshot": "",
    "captured_requests*": [{"method":"GET","url":"","status":200,"content_type":"","resource_type":"","request_headers":{},"response_headers":{},"body_snippet":"","rule":"stub|patch_json","failed":true,"error_text":""}],
    "cookies*": [],
    "storage*": {"local_storage":{},"session_storage":{}},
    "sink_hits*": [],
    "csp_headers*": [],
    "csp_violations*": [],
    "ws_frames*": [{"url":"wss://...","direction":"send|recv","type":"text|binary","data":"","truncated":false}],
    "dialogs": [{"type":"alert|confirm|prompt","message":"","url":"","accepted":true,"prompt_text":""}],
    "downloads": [{"guid":"","url":"","filename":"","path":"","received_bytes":0,"total_bytes":0,"state":"completed|canceled|failed"}],
    "warnings": [],
    "error_kind": "",
    "error": ""
  }
  ```
- 脚本内 `page.*` SDK：
  - 导航与多页：`goto(url, opts?)`、`back(opts?)`、`forward(opts?)`、`reload(opts?)`、`url()`、`title()`、`newPage(url?, opts?)`、`pages()`、`switchPage(pageId)`、`closePage(pageId?)`
  - 快照与导出：`snapshot({ interactiveOnly?, maxBytes?, includeIframes?, scope?, viewportOnly? })`、`snapshotDiff(opts?)`、`markdown(opts?)`、`screenshot(opts?)`
  - 交互动作（统一经自动等待执行，默认 `auto_wait_ms = 3000` 或 `opts.timeoutMs` 受剩余脚本预算裁剪）：`click(target, opts?)`、`dblclick(target, opts?)`、`rightClick(target, opts?)`、`fill(target, value, opts?)`、`type(targetOrText, maybeText?, opts?)`、`press(targetOrKey, maybeKey?, opts?)`、`hover(target, opts?)`、`select(target, value, opts?)`、`check(target, opts?)`、`uncheck(target, opts?)`、`setChecked(target, checked, opts?)`、`scroll(targetOrOpts?, opts?)`、`scrollIntoView(target, opts?)`、`drag(src, dst, opts?)`、`setFiles(target, paths)`
  - 等待原语：`waitFor(targetOrMs, { state?: "visible"|"hidden"|"attached"|"detached", timeoutMs? })`（对 `loc=role:`/`href:`/`text:`/`label:`/`placeholder:` 轮询动态刷新快照）、`waitForFunction(fnOrExpr, argOrOpts?, opts?)`、`waitForURL(pattern, opts?)`（子串或 `*` 通配）、`waitForResponse(pattern, { status?, method?, timeoutMs? })`、`waitForNetworkIdle({ idleMs?: 300, timeoutMs? })`
  - 计算、对话框、状态与观测：`evaluate(fnOrExpr, arg?)`、`onDialog(opts)`、`dialogs()`、`downloads()`、`cookies()`、`setCookie(cookie)`、`deleteCookies(filter?)`、`storage()`、`setStorage(kind, key, value)`、`removeStorage(kind, key)`、`clearStorage(kind)`、`saveState(path)`、`loadState(path)`、`setReadOnly(readOnly)`、`consoleLogs({ level?, clear? })`、`networkLog()`、`clearNetworkLog()`、`mutatingBlocked()`、`wsLog()`、`sinkHits()`、`csp()`
- `ws_frames`：当前 Context 内 WebSocket 完整消息按时间顺序录入，最多 `512` 条；`data` 为文本消息原文或二进制消息的 base64，截断到 `8 KiB`（截断时 `truncated` 为 true）；`page.wsLog()` 返回同一数组
- `dialogs`：当前脚本周期内触发的 `alert`/`confirm`/`prompt` 记录；通过 `page.onDialog({ accept, promptText, once? })` 预置应答，默认行为为 `alert` 自动关闭、`confirm` 返回 `false`、`prompt` 返回 `null`
- `downloads`：当前 Context 内通过 `download_dir` 触发并落盘的下载记录；`page.downloads()` 返回同一数组

### 11. `Zenith.setReadOnly`
- Params: `{"context_id":"ctx-1","read_only":true}`
- Result: `{"ok":true,"allow_mutating":false}`
- 作用：在不销毁 Context 的前提下实时切换该 Context `NetGuard` 的只读拦截状态（`allow_mutating = !read_only`），供多轮会话在只读侦察与模拟登录/表单提交之间动态切换。

### 12. `Zenith.saveState`
- Params: `{"context_id":"ctx-1","path":"/abs/path/state.json"}`
- Result: `{"ok":true,"path":"/abs/path/state.json","cookies":2,"origins":1}`
- 作用：导出当前 Context `cookie_jar` 全量未过期 Cookie 与 `storage_shed` 全量非空源的 `local_storage`/`session_storage`，按 `{"version":1,"cookies":[{name,value,domain,path,secure,http_only,same_site?,expires?}],"origins":{"https://...":{"local_storage":{...},"session_storage":{...}}}}` 原子写入（临时文件 + `rename`，权限 `0600`）；显式指定 `SameSite` 的 Cookie 输出小写 `same_site`（`"strict"|"lax"|"none"`），未显式指定的默认 Lax Cookie 省略 `same_site`；持久化 Cookie 保留 `expires`（Unix 秒级时间戳），会话 Cookie 省略 `expires`。

### 13. `Zenith.loadState`
- Params: `{"context_id":"ctx-1","path":"/abs/path/state.json"}`
- Result: `{"ok":true,"path":"/abs/path/state.json","cookies":2,"origins":1}`
- 作用：校验并加载 `version=1` 状态文件，全量还原 Cookie Jar（含 `http_only`、`same_site` 不区分大小写、`expires` 与子域 Cookie，并跳过已过期条目）与各源 `localStorage`/`sessionStorage`；文件格式、版本或 `SameSite=None` 缺少 `secure=true` 等不合法输入时拒绝并返回 `invalid_params`，不破坏当前会话状态。

### 14. `Zenith.snapshotDiff`
- Params: `{"context_id":"ctx-1","interactive_only":false,"max_bytes":65536,"include_iframes":true,"scope":"","viewport_only":false}`
- Result:
  ```json
  {
    "url": "",
    "title": "",
    "fallback_full": false,
    "content": "+ button \"Added\" [@2]\n~ button \"Count 1\" [@1]\n",
    "added": 1,
    "changed": 1,
    "removed": 0
  }
  ```
- 作用：采集当前页面快照并与同 Context 上一次缓存快照计算紧凑增量 Diff（`+`/`~`/`-`），同时刷新快照缓存与 `@N` 句柄；首次快照、URL 变更或大面积重渲染（>50% 节点变动）时自动回退为全量紧凑快照并置 `fallback_full: true`。

### 15. `Zenith.newPage`
- Params: `{"context_id":"ctx-1","url":"https://...","wait_mode":"balanced","timeout_ms":30000}`（`url` 可选，省略时打开 `about:blank`）
- Result: `{"ok":true,"id":"page-2","url":"https://...","title":"","status":200}`
- 作用：在当前 Context 内新建独立标签页并设为当前活动页，可选立即导航到目标 URL。

### 16. `Zenith.pages`
- Params: `{"context_id":"ctx-1"}`
- Result: `{"pages":[{"id":"page-1","url":"https://...","title":"","is_active":true,"is_popup":false}]}`
- 作用：列出当前 Context 内全部存活标签页与 `window.open` 弹窗及其活动状态。

### 17. `Zenith.switchPage`
- Params: `{"context_id":"ctx-1","page_id":"page-2"}`（支持 `"page-<id>"`、`"<id>"`、`"main"`/`"root"`）
- Result: `{"ok":true,"id":"page-2","url":"https://...","title":""}`（目标不存在或已关闭时返回 `{"ok":false,"error_kind":"permanent","error_code":"page_not_found","error":"..."}`）

### 18. `Zenith.closePage`
- Params: `{"context_id":"ctx-1","page_id":"page-2"}`（`page_id` 省略时关闭当前活动页）
- Result: `{"ok":true,"closed_id":"page-2","active_id":"page-1"}`（尝试关闭最后一个存活页时返回 `{"ok":false,"error_kind":"permanent","error_code":"cannot_close_root","error":"..."}`）

### 19. `Zenith.consoleLogs`
- Params: `{"context_id":"ctx-1","clear":false,"level":""}`（`level` 可选过滤，如 `"log"`、`"warn"`/`"warning"`、`"error"`）
- Result: `{"entries":[{"level":"error","source":"exception","text":"Uncaught Error: ...","url":"https://...","line":12,"timestamp":0}]}`
- 作用：读取当前 Context 捕获的页面 `console.*` 日志及未捕获异常/Promise Rejection（环形缓冲上限 `512` 条），`clear: true` 时读取后清空缓冲。
