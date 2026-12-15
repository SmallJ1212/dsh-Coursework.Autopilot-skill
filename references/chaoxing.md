# 超星学习通（chaoxing）

作答页：`mooc1.chaoxing.com/mooc-ans/mooc2/work/dowork?courseId=...&workId=...&answerId=0&...`
详情页：`mooc1.chaoxing.com/mooc-ans/mooc2/work/view?courseId=...&workId=...`（已提交后）

## 页面结构

每题一个 `.questionLi`，内含：

| 元素 | 含义 |
|---|---|
| `input#answertype<qid>` | 题型：`0` 单选、`1` 多选、`2` 填空、`4` 简答/编程 |
| `input#answer<qid>` | 该题答案的隐藏域（选择题存字母，如 `C`；填空题由 `syncAnswer` 写入） |
| `.answerBg` + `span[data="A"]` | 选项，`onclick="addChoice(this)"` |
| `textarea#answerEditor<qid>1` | 填空题的 UEditor |
| `textarea#answer<qid>` | 简答/编程题的 UEditor |

题干在 `h3.mark_name` 里**能读到**（不是防抓取渲染），但**公式是图片**：

```
<p><img src="https://p.ananas.chaoxing.com/star4/<hash>/origin.png" width="500" height="95"></p>
```

下载图片要带 Referer，否则 403：

```powershell
Invoke-WebRequest -Uri $img -Headers @{ Referer = 'https://mooc1.chaoxing.com/mooc-ans/mooc2/work/dowork' } -OutFile '.\q16.png'
```

## 作答

```powershell
$qs = Get-CxQuestions                     # 题号/题型/qid/选项/图片
Set-CxAnswers -Answers $ans               # $ans[i] = @{ Letters=@('C') } 或 @{ Html='<p>…</p>' }
```

**选择题**：`span.closest('.answerBg').click()` → `addChoice` 把字母写进 `#answer<qid>`。
**填空/简答**：必须三步，少一步就白写：

```js
const ed = UE.getEditor('answer<qid>');   // 填空题是 'answerEditor<qid>1'
ed.setContent(html);
syncAnswer('<qid>', <type>);              // 关键：把编辑器内容同步回隐藏 textarea
ed.sync();
```

> `saveWork()` 内部会对每题调 `syncAnswer(qid, type)`，但只对类型 2/4/5… 生效；
> 手动写内容的场景必须自己调。

## 保存与提交

```powershell
Save-CxWork      # 点「暂时保存」→ 钩住 XHR → 期望 {"msg":"保存成功！","status":true}
Submit-CxWork    # 点「提交」→ 确定 → 跳到 work/view
```

保存成功 ≠ 提交。保存只是草稿（老师看不到、仍显示未提交），提交后才会进入批阅。

## 提交之后：正确答案对照（很有用）

`work/view` 页每题同时给出：

```
我的答案:C
:循环执行 4 次;
正确答案:C
:循环执行 4 次;
答案解析：…
```

所以提交后**先跑 `Get-CxReview` 逐题比对**，再决定要不要改。

## 改答案（重新提交）

详情页有「修改答案」，点它回到 `dowork`，**原有答案会保留**。
填空题是**严格文本比对**，等价写法也可能判错，例如：

| 我写的 | 标准答案 | 说明 |
|---|---|---|
| `j==i` | `i==j` | 等价但字面不同 |
| `i<=9` | `i<10` | 等价但字面不同 |
| `clrscr();` | 空 | 多写了 |

对策：拿到正确答案后**照抄字面**（连空格都对齐），再 `Save-CxWork` + `Submit-CxWork` 一次。

## 常见题型与判分

- 单选 8 题、填空 4 题、简答/编程 8 题这种组合很常见；
- 编程题一般要求「流程图 + 完整代码」，人工批阅，正确答案栏只是占位（`（1）代码`）；
- 编程题内容用纯文本 + `<br>` 排版即可（UEditor 里 `<p>` 分段、代码行用 `<br>`、缩进用 `&nbsp;`）；
- 交卷前用 `Get-CxQuestions` 复查每题的 `textareas[0]` 对应隐藏域长度非 0。

## 坑

- 页面有 `暂时保存` 与 `提交` 两个入口，**别点错**（按钮文字都只有一个词，按文字精确匹配）。
- 提交后页面会跳到 `work/view`，原本 `dowork` 的目标消失，后续操作要重新 `Select-CdpTarget -Match 'work/view'`。
- 作业通常允许多次提交（未批阅前），但一旦老师批阅就锁死。
