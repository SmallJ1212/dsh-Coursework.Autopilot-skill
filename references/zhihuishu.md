# 智慧树 / 知到（zhihuishu）

列表页：`onlineexamh5new.zhihuishu.com/stuExamWeb.html#/webExamList?recruitId=...`
答题页：`#/webExamList/dohomework/{recruitId}/{studentExamId}/{examId}/{courseId}/{schoolId}/0`
考试页：`#/webExamList/doexamination/...`
复习页：`#/webExamList/checkHomework/...?meetCourseType=0&state=4`

## 列表页怎么读

- 每份作业是一个 `li`，里面 `a.jobExamComBtn`：
  - 未提交 → 按钮文字 `开始答题`
  - 已提交 → 按钮文字 `申请重做`（`a.recreation`），另有 `退回重做`（被老师退回，回到未提交）
- **只认按钮文字恰为 `开始答题` 的条目**，否则会把已提交的也算进来。
- 标题取 `.examTit span.name` 的 `textContent`。
- 列表接口 `/studentExam/gateway/t/v1/student/getStudentHomework` 走的是 worker，
  **页面级拦截抓不到**，所以别指望它——直接读 DOM。

## 抓题（题干不在 DOM）

`Fetch.enable` 拦 `*student/doHomework*`（Response 阶段），页面导航后取 body：

```powershell
$mf = Get-ZPapers -OutDir 'D:\zhs-run\papers'      # 逐份点「开始答题」→ 新标签页 → 拦截 → 存 json → 关标签页
Export-ZPaperText -ManifestPath $mf -OutFile 'D:\zhs-run\papers.txt'
```

`papers.txt` 每题的格式：`[题型] 题干` + `选项ID | 选项文本`。**答案按选项 ID 给**，因为
选项显示顺序每次随机，ID 稳定。

## 作答

```powershell
Invoke-ZSubmit -ManifestPath $mf -AnswersPath 'D:\zhs-run\answers.json' -DelaySec 10 [-DryRun] [-Only '第八章']
```

- 点选：`document.querySelector('input[value="<选项ID>"]').click()`（radio/checkbox 都有效），
  **幂等**：已选中就不再点，多选顺手把同题块里多余的 checkbox 取消。
- 每答完一题点 `下一题`（这一步触发 `saveStudentAnswer` 保存），最后一题直接点 `提交作业` → 确定。
- `-DelaySec` 建议 10 秒以上；**连续快速提交 7~8 份就会被风控弹验证码**。

## 提交与分数

- 提交后弹窗显示分数；但 B 类课程（国家安全教育）弹窗结构不同，`返回作业考试` 抓不到，
  会误报 FAIL —— 以「未提交列表里是否消失」和 `Get-ZScores` 为准。
- `Get-ZScores -ListUrl ...` 读「已提交」列表：`作业|分数|作业成绩|名称|…`。
- 已提交的每份都有 `申请重做`：**每次重做消耗一次机会（每份 3 次）**，重做的分数会**覆盖**原分数。
  重做要先点 `申请重做` → 确定，然后它回到未提交状态，再按正常流程作答。

## 考试（限时，只有 1 次机会）

流程：列表页点 `开始答题` → 计划：

1. 可能先弹「需要开启定位，请用知到 APP 扫码」→ 只能用户手机扫码，Agent 无法完成。
2. 然后是「重要提示 + 考试验证（图形验证码）+ 我已阅读并同意《在线考试诚信承诺书》+ 确认考试(5s)」。
   **验证码与承诺书必须用户本人完成**（弹层还常是封闭容器，取不到输入框和按钮）。
3. 用户点进去后考试开始计时。

考试页特征：`.examPaper_subject` 共 50 个（分 3 个 part），`.subject_describe` 里**没有文字**，
只能截图读题（见 `cdp-core.md` 的截图一节）。选项文字在 DOM 里，可先抓下来做「文本→ID」映射。

作答与提交同作业：点 `输入框` + `下一题`，最后 `提交考试` → 确定。交卷后提示
「试卷正在批阅中」，客观题随后出分，页面**不提供考试答案**。

> 实测参考：同一门劳动教育 50 题，18/50 能从历史作业题库按选项组合匹配到答案（判断题选项都是
> 「对/错」，组合会撞车，不可靠）；最终还是逐题截图 + 人工判断。

## 触发风控后的样子

「开始答题」点了没反应、`window.open` 收到 undefined、页面顶部/右上角出现验证挂件。
此时**不要反复点**，让用户手动过一次验证，再继续，并把 `-DelaySec` 调大。
