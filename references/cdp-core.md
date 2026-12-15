# CDP 底层与通用坑

## 浏览器侧

- 只连 `http://127.0.0.1:9222`。`/json/version` 验活，`/json/list` 列目标。
- **必须由用户启动浏览器**：Agent 在沙箱里 `Start-Process msedge … --remote-debugging-port=9222` 会立刻以
  `0x80000003` 退出（`cmd /c start`、`--no-sandbox`、换端口、换 user-data-dir 都不行）。
  给用户 `.bat` 让他双击，然后轮询端口。
- 用户已有的常规 Edge 进程会吞掉新参数（同 user-data-dir 会转交给已有实例），所以要么先全关，
  要么用独立 `--user-data-dir`（代价：要重新登录）。

## PowerShell 侧（踩过的都在这）

```powershell
# 1. 执行策略禁止 . .\x.ps1 —— 用 scriptblock 载入
. ([scriptblock]::Create([IO.File]::ReadAllText("$p", [Text.Encoding]::UTF8)))

# 2. 读文件一律显式 UTF-8，否则中文变乱码、引号被吃掉、JSON.parse 报 "Bad control character"
$txt = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)

# 3. 函数里不要写 return (...) | ConvertFrom-Json —— 管道会先把 return 结果送进 ConvertFrom-Json，
#    数组被压成一个元素（16 条变 1 条）。正确写法：
$raw = Invoke-CdpEval ...
$parsed = $raw | ConvertFrom-Json
return $parsed

# 4. 字符串里内嵌 JS 别用双引号转义堆叠，用单引号 here-string + 占位符替换
$tpl = @'
... const ids = [%IDS%]; ...
'@
$js = $tpl -replace '%IDS%', $payload

# 5. 中文/长内容用 base64 传进页面，避开所有引号问题
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
# JS: Uint8Array.from(atob(B64), c => c.charCodeAt(0)) → new TextDecoder('utf-8').decode(bytes)
```

## 页面侧

- **后台标签页会被节流**，SPA 可能只渲染一半或完全不渲染。每次导航前 `Page.bringToFront`。
  现象：同一段读取代码单独跑正常，放进循环就只拿到 1 个元素。
- **只改 hash 的导航不会换页**（`Page.navigate` 到同文档不同 hash，SPA 可能不重新渲染）。
  固定做法 `Z-Goto`：先 `about:blank` 并确认落地，再进目标 URL，并校验 `location.href == 目标`。
- **新开标签页的按钮必须用真实鼠标事件**：`Input.dispatchMouseEvent`（mouseMoved → mousePressed → mouseReleased）。
  `el.click()` 能触发普通 Vue 事件，但 `window.open` 会被弹窗拦截器挡掉，表现为「点了没反应」。
  多点几次后被拦时，开一个**全新标签页**再点（老标签页的 Vue 事件绑定会失效）。
- **`innerText` 依赖布局**：页面刚加载时块级元素可能还没换行，`innerText` 会把整个列表拼成一行。
  取标题用 `textContent`（如 `.examTit span.name`），不要用 `innerText` + 按行切。
- **合成事件与真实事件的差别**：勾选框/单选框用 `input.click()` 有效（会触发 change）；
  但"打开新页面"的按钮必须真实鼠标。

## 网络数据

- 页面级 `fetch`/`XHR` 钩子经常抓不到（某些站走 Service Worker 或 JSONP），
  **用 CDP `Fetch.enable`（requestStage=Response）+ `Fetch.getResponseBody`** 才稳。
- 同一接口可能被调用多次（分页/重试），返回体第二条可能只是 `{"next":-1}`。
  **收集所有响应，取最长的那条**。
- `Fetch.enable` 是**会话级**的：换一次 WebSocket 就没了；`getResponseBody` 必须在同一连接里取。
- 收到 `Fetch.requestPaused` 后必须 `Fetch.continueRequest`，否则页面会卡死。
  事件泵要缓冲暂停事件，不能在等命令响应时把它们丢掉。
- 超时会把 `ClientWebSocket` 弄坏（下一次 Receive/Send 直接抛异常）：
  Receive 只用一次性的长超时（15–20s），超时即判定失败并重连，不要短超时轮询。

## 身份错位（最贵的一个坑）

批量点击「开始答题」打开 15 个页面时，**列表里的名字和实际打开的页面会错位**
（点第 5 项，开出来的可能是第 4 项）。对策：

1. 抓到页面后，用**页面自己带的名称**（`examBase.name` / 详情页标题）回填清单，不要用列表名；
2. 名字对不上就关掉重试；
3. 批量结果按真实名称去重，发现重复说明有漏抓。

## 截图取题

题干被防抓取渲染（DOM 为空）时：

- 用 `Page.captureScreenshot` 的 `clip` 参数裁到当前题块（`getBoundingClientRect` + padding），
  单张 20–40KB，模型可读；
- **逐题 `下一题` 顺序截图**最可靠；用答题卡数字跳题会失败（多个元素共用同一文本，点错）。
- 截图前确认当前题号（`.subject_num`），跳题失败会导致整批重复同一张图。
