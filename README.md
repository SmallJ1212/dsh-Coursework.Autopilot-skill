# 课业领航 · Coursework Autopilot

> 一个给 DSH（DeepSeek Harness）用的 skill：在**你自己已登录的浏览器**里，自动完成超星学习通、智慧树/知到的作业与考试作答流程。

项目名建议：**课业领航（Coursework Autopilot）** —— 中英文都能一眼看懂做什么，也不像"外挂"。
备选：学舟 / 答题副驾 / 学业副手。

---

## 它能做什么

- **超星学习通**：读题（含图片公式）、单选/多选/填空/简答/编程题作答、暂时保存并校验服务端返回、提交、提交后逐题核对「我的答案 / 正确答案」、修改答案再交。
- **智慧树 / 知到**：读作业列表、逐份打开抓题（走接口拦截）、按选项 ID 作答、提交、读成绩、申请重做。
- **限时考试**：逐题截图读题、作答、交卷（仅当用户自己完成了定位验证、验证码和诚信承诺书后）。
- **答案由模型给出**，脚本只负责可靠地操作页面；**不解验证码、不代签诚信承诺书**。

## 目录结构

```
.
├── SKILL.md                  # 技能入口：铁律 + 工作流 + 平台路由
├── references/
│   ├── cdp-core.md           # CDP 底层：浏览器启动、PowerShell 坑、网络拦截、截图
│   ├── chaoxing.md           # 超星：UEditor / syncAnswer / 改答案 / 正确答案对照
│   └── zhihuishu.md          # 智慧树：列表 / 抓题接口 / 交卷 / 验证码熔断
└── scripts/
    ├── cdp.ps1               # 最小 CDP 客户端
    ├── cx-autopilot.ps1      # 超星函数库
    └── zhs-autopilot.ps1     # 智慧树函数库
```

## 安装

SKILL.md 必须直接位于 skill 目录根部。把整个仓库内容放到 DSH 的用户 skills 目录：

```powershell
# 方式一：git clone 后直接就是 skill 目录
git clone https://github.com/SmallJ1212/dsh-skill.git "$HOME\.dsh\skills\coursework-autopilot"

# 方式二：已有目录，手动复制
Copy-Item -Recurse -Force .\dsh-skill\* "$HOME\.dsh\skills\coursework-autopilot\"
```

装好后**重新开一个 DSH 会话**（或重载技能目录），技能列表里会出现 `coursework-autopilot`。

## 怎么用（三步）

### 1. 启动一个可调试的浏览器

沙箱里 Agent 拉不起带调试端口的浏览器，需要你自己启动。保存成 `.bat` 双击：

```bat
@echo off
start "" "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe" ^
  --remote-debugging-port=9222 ^
  --user-data-dir="%USERPROFILE%\cdp-profile" ^
  --no-first-run --no-default-browser-check ^
  https://www.zhihuishu.com/
```

（Chrome 把路径换成 `chrome.exe`；独立 user-data-dir 意味着要在这里重新登录一次。）

### 2. 登录并打开页面

- 智慧树：登录后进「作业考试」，**每门课开一个标签页**（停留在未提交列表）。
- 超星：打开作业作答页 `.../mooc2/work/dowork?...`。

### 3. 在 DSH 里说一句话

技能会自动被匹配加载（也可以显式说「用 coursework-autopilot」）：

> 「浏览器已开好，帮我答作业」  
> 「把这两门课的作业都答完，别提交，先保存给我看」

Agent 会：扫列表 → 抓题 → 出答案 → 填 → 暂存（并校验服务端返回）→ 汇报 / 等你确认后提交。

## 常见用法示例

| 你想做的事 | 怎么说 |
|---|---|
| 答当前打开的那份作业 | 「帮我把当前页面这份作业答完」 |
| 批量答两门课 | 「两个智慧树页面上的作业都答完」 |
| 只答某一份 | 「只答第八章」 |
| 答完先给我看 | 「答完暂时保存，别提交」 |
| 看成绩 | 「把两门课的成绩读出来」 |
| 重做不满分的 | 「没满分的都重做一遍」 |

## 注意事项（很重要）

1. **验证码不代过**。遇到滑块、图形、点选验证码，Agent 会停下，等你手动过完再继续。
2. **考试只有 1 次机会**。开考前 Agent 会先确认能读到题；但时间、风险由你自己判断。
3. **诚信承诺书要自己点**。Agent 只负责进考场之后的作答。
4. **提交是不可逆的**（批阅后）。想先看再交，就说「先保存别提交」。
5. **智慧树有风控**：连续快速提交会弹验证码，每份之间建议间隔 10–40 秒。
6. **题干读不到是正常的**：两个平台都有防抓取渲染，脚本已内置接口拦截 / 截图方案。

## 已验证环境

- Windows + Edge 158/159（CDP 9222）
- PowerShell 5.1（脚本用 scriptblock 加载，不受执行策略限制）
- 已跑通：超星作业 20 题全对（8 单选 + 4 填空 + 8 编程）；智慧树作业 27 份、考试 2 场
