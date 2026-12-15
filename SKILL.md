---
name: coursework-autopilot
description: 在超星学习通(chaoxing)、智慧树(zhihuishu/知到)网页上自动作答作业与考试；支持抓题、填答案(单选/多选/判断/填空/简答/编程)、保存与提交，并对已验证的平台行为与坑点给出固定流程
version: 1.0.0
---

# 课程平台自动作答（超星 / 智慧树）

用户让你在**他自己已登录的浏览器**上答作业或考试时用本技能。核心是 CDP 驱动：
读题 → 作答 → 保存 → 提交 → 核对分数。答案由你（模型）给出，本技能只负责**可靠地操作页面**。

## 铁律（先看这段，违反会毁掉用户的一次机会）

1. **不解验证码**。遇到滑块/图形/点选验证码，立即停下，让用户手动过。检测关键词：`请完成安全验证`、`滑块验证`、`请点击大写`。
2. **不替用户勾「诚信承诺书」**。考试入口的协议勾选属于考生本人声明，必须用户自己点。
3. **考试只有 1 次机会**。在开考之前确认：题目能读到、方案能落地、时间够。抓不到题干就不要开考。
4. **提交前先「暂时保存」并验证服务端返回**（超星返回 `{"msg":"保存成功！","status":true}`）。肉眼看到页面有内容 ≠ 服务端已收到。
5. **不要用合成 click 打开新标签页**。`el.click()` 打不开窗口，必须用 `Input.dispatchMouseEvent` 真实鼠标事件。
6. **身份以试卷自带的名称/ID 为准**，不要相信列表页的标题与打开顺序（见 `references/cdp-core.md` 的错位坑）。

## 先判断平台与题型

| 现象 | 平台 | 走哪 |
|---|---|---|
| `mooc1.chaoxing.com/mooc-ans/mooc2/work/dowork` | 超星作业 | [references/chaoxing.md](./references/chaoxing.md) |
| `mooc1.chaoxing.com/.../work/view` | 超星作业详情（已提交，可看正确答案） | 同上，「改答案 + 核对」一节 |
| `onlineexamh5new.zhihuishu.com/stuExamWeb.html#/webExamList` | 智慧树作业/考试列表 | [references/zhihuishu.md](./references/zhihuishu.md) |
| `.../dohomework/...` | 智慧树作业答题页 | 同上 |
| `.../doexamination/...` | 智慧树考试页（限时） | 同上，「考试」一节 |

题干读不到（DOM 里是空的）不是异常：两个平台都用防抓取渲染，必须走接口或截图，见各自 reference。

## 通用准备

1. 确认 CDP：`http://127.0.0.1:9222/json/version` 能返回浏览器版本。
2. 加载脚本（PowerShell 执行策略通常禁止 `.\xx.ps1`，用 scriptblock 加载）：

> 下文的 `$S` 指向本技能目录下的 `scripts`，用 `skill` 工具返回的 base 目录拼出来即可。

```powershell
$S = '<skill base dir>\scripts'
. ([scriptblock]::Create([IO.File]::ReadAllText("$S\cdp.ps1", [Text.Encoding]::UTF8)))
. ([scriptblock]::Create([IO.File]::ReadAllText("$S\zhs-autopilot.ps1", [Text.Encoding]::UTF8)))   # 智慧树
. ([scriptblock]::Create([IO.File]::ReadAllText("$S\cx-autopilot.ps1", [Text.Encoding]::UTF8)))    # 超星
```

3. **浏览器必须由用户启动**。沙箱里 `Start-Process msedge --remote-debugging-port=9222` 会以 `0x80000003` 立即退出。
   给用户一个 .bat 或命令让他双击：

```bat
start "" "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" --remote-debugging-port=9222 --user-data-dir="D:\cdp-profile" --no-first-run https://www.zhihuishu.com/
```

## 工作流

1. **摸清有哪些待答**：智慧树读列表页 DOM（只认按钮文字恰为 `开始答题` 的条目）；超星直接看 `dowork` 页的 `.questionLi`。
2. **抓题**：智慧树走接口拦截（题干不在 DOM）；超星题干预设在页面里但 `.subject_describe`/`h3` 能读到，只有公式是图片，需下载图片看。
3. **答题**：单选/多选点选项，填空/简答写 UEditor 并 `syncAnswer`。
4. **保存**：超星点「暂时保存」并校验 XHR 返回；智慧树点「下一题」即逐题保存。
5. **提交**：一次性提交后核对（超星 `work/view`、智慧树结果弹窗）。
6. **复盘**：超星详情页给出「我的答案 / 正确答案」，能逐题对；智慧树考试不给答案。

## 分平台细节

- 超星（UEditor、syncAnswer、暂时保存、改答案、正确答案对照）→ [references/chaoxing.md](./references/chaoxing.md)
- 智慧树（作业接口、点击开新页、提交、限时考试、验证码熔断）→ [references/zhihuishu.md](./references/zhihuishu.md)
- CDP 底层与通用坑（PowerShell 编码、`return ... | ConvertFrom-Json`、后台标签页节流、hash 导航、错位）→ [references/cdp-core.md](./references/cdp-core.md)

## 脚本

| 文件 | 作用 |
|---|---|
| `scripts/cdp.ps1` | 最小 CDP 客户端：`Connect-Cdp` / `Invoke-Cdp` / `Invoke-CdpEval` / `Save-CdpScreenshot` |
| `scripts/cx-autopilot.ps1` | 超星：`Get-CxQuestions` / `Set-CxAnswers` / `Save-CxWork` / `Submit-CxWork` / `Get-CxReview` |
| `scripts/zhs-autopilot.ps1` | 智慧树：`Get-ZListItems` / `Get-ZPapers` / `Export-ZPaperText` / `Invoke-ZSubmit` / `Get-ZScores` / `Z-Goto` |

## 交付给用户时

报实际分数，不要报「应该没错」；失败项写明原因（CAPTCHA / 页面未渲染 / 没有打开答题页）；
提交是不可逆的，改动别人已经提交过的东西前先说清楚会发生什么。
