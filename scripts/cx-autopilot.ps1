# cx-autopilot.ps1 — 超星学习通(chaoxing) 作业作答助手
# 依赖: 先加载同目录 cdp.ps1 (提供 Select-CdpTarget / Connect-Cdp / Invoke-CdpEval / Invoke-Cdp / Save-CdpScreenshot)
# 加载方式(执行策略禁止 . .\xx.ps1):
#   . ([scriptblock]::Create([IO.File]::ReadAllText('.\cdp.ps1', [Text.Encoding]::UTF8)))
#   . ([scriptblock]::Create([IO.File]::ReadAllText('.\cx-autopilot.ps1', [Text.Encoding]::UTF8)))
# 目标页: https://mooc1.chaoxing.com/mooc-ans/mooc2/work/dowork?...

function Assert-Cdp {
    if (-not (Get-Command Invoke-CdpEval -ErrorAction SilentlyContinue)) { throw 'cdp.ps1 未加载' }
}

# 读取题目清单: 每题的类型(0单选/2填空/4简答等)、qid、可编辑控件 id、题干纯文本
function Get-CxQuestions {
    Assert-Cdp
    $js = @'
(() => {
  const out = [];
  document.querySelectorAll('.questionLi').forEach((q, i) => {
    const h = q.querySelector('input[id^=answertype]');
    const qid = h ? h.id.replace('answertype', '') : '';
    const tas = [...q.querySelectorAll('textarea')].map(t => t.id);
    const opts = [...q.querySelectorAll('.answerBg')].map(o => {
      const s = o.querySelector('span[data]');
      return { letter: s ? s.getAttribute('data') : '?', text: (o.innerText || '').replace(/\s+/g, ' ').trim().slice(0, 80) };
    });
    const imgs = [...q.querySelectorAll('img')].map(im => ({ src: im.src, w: im.width, h: im.height }));
    out.push({
      n: i + 1, qid: qid, type: h ? h.value : '',
      stem: ((q.querySelector('h3') || {}).innerText || '').replace(/\s+/g, ' ').trim().slice(0, 300),
      textareas: tas, options: opts, images: imgs
    });
  });
  return JSON.stringify(out);
})()
'@
    return (Invoke-CdpEval -Expression $js -Match 'mooc2/work/dowork') | ConvertFrom-Json
}

# 单选/多选: 按字母点选(addChoice 会把结果写进隐藏域 #answer<qid>)
function Set-CxChoice {
    param([string]$Qid, [string[]]$Letters)
    Assert-Cdp
    $payload = ($Letters | ForEach-Object { "'" + $_ + "'" }) -join ','
    $js = @"
(() => {
  const qid = '$Qid';
  const letters = [$payload];
  const box = document.querySelector('#answertype' + qid) ? document.querySelector('#answertype' + qid).closest('.questionLi') : document.body;
  const res = [];
  for (const L of letters) {
    const span = box.querySelector('.answerBg span[data="' + L + '"]');
    if (!span) { res.push(L + ':miss'); continue; }
    span.closest('.answerBg').click();
    res.push(L + ':ok');
  }
  return JSON.stringify(res);
})()
"@
    return Invoke-CdpEval -Expression $js -Match 'mooc2/work/dowork'
}

# 填空/简答: 写入 UEditor 并同步回隐藏 textarea(syncAnswer 必须调用, 否则保存的是旧值)
function Set-CxText {
    param([string]$EditorId, [string]$Html, [string]$Qid, [int]$QType)
    Assert-Cdp
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Html))
    $js = @"
(() => {
  const bytes = Uint8Array.from(atob('$b64'), c => c.charCodeAt(0));
  const html = new TextDecoder('utf-8').decode(bytes);
  const ed = UE.getEditor('$EditorId');
  if (!ed) return 'no-editor';
  ed.setContent(html);
  if (typeof syncAnswer === 'function') { syncAnswer('$Qid', $QType); }
  try { ed.sync(); } catch (e) {}
  return 'ok:' + (document.getElementById('$EditorId') || {}).value.length;
})()
"@
    return Invoke-CdpEval -Expression $js -Match 'mooc2/work/dowork' -TimeoutMs 60000
}

# 全量写入: $Answers 为按题序的数组, 元素 {Letters=@('A')} 或 {Html='<p>..</p>'}
function Set-CxAnswers {
    param([Parameter(Mandatory = $true)] [array]$Answers)
    Assert-Cdp
    $qs = Get-CxQuestions
    $log = @()
    for ($i = 0; $i -lt $qs.Count; $i++) {
        $a = $Answers[$i]
        if (-not $a) { continue }
        $q = $qs[$i]
        if ($a.Letters) {
            $r = Set-CxChoice -Qid $q.qid -Letters $a.Letters
            $log += "Q$($q.n):$r"
        } elseif ($a.Html) {
            $ed = $q.textareas[0]
            $r = Set-CxText -EditorId $ed -Html $a.Html -Qid $q.qid -QType ([int]$q.type)
            $log += "Q$($q.n):$r"
        }
    }
    return $log
}

# 点「暂时保存」并用 XHR 钩子确认服务端真的收到了
function Save-CxWork {
    Assert-Cdp
    $hook = @'
(() => {
  if (!window.__xhrLog) {
    window.__xhrLog = [];
    const oOpen = XMLHttpRequest.prototype.open, oSend = XMLHttpRequest.prototype.send;
    XMLHttpRequest.prototype.open = function (m, u) { this.__m = m; this.__u = u; return oOpen.apply(this, arguments); };
    XMLHttpRequest.prototype.send = function (b) {
      const self = this;
      this.addEventListener('loadend', function () {
        try { window.__xhrLog.push({ u: String(self.__u).slice(0, 90), s: self.status, r: String(self.responseText || '').slice(0, 200) }); } catch (e) {}
      });
      return oSend.apply(this, arguments);
    };
  }
  window.__xhrLog.length = 0;
  const a = [...document.querySelectorAll('a')].find(x => (x.innerText || '').trim() === '暂时保存');
  if (!a) return 'no-btn';
  a.click();
  return 'clicked';
})()
'@
    Invoke-CdpEval -Expression $hook -Match 'mooc2/work/dowork' | Out-Null
    Start-Sleep -Seconds 5
    return Invoke-CdpEval -Expression 'JSON.stringify(window.__xhrLog)' -Match 'mooc2/work/dowork'
}

# 提交: 点「提交」-> 确定 -> 页面会跳到 work/view(作业详情)
function Submit-CxWork {
    Assert-Cdp
    Invoke-CdpEval -Expression "(() => { const a=[...document.querySelectorAll('a')].find(x=>(x.innerText||'').trim()==='提交'); if(!a) return 'no-btn'; a.click(); return 'clicked'; })()" -Match 'mooc2/work/dowork' | Out-Null
    Start-Sleep -Seconds 3
    $r = Invoke-CdpEval -Expression "(() => { const b=[...document.querySelectorAll('a,button,div,span')].filter(e=>e.children.length===0 && e.textContent.trim()==='确定'); if(!b.length) return 'no-confirm'; b[b.length-1].click(); return 'confirmed'; })()" -Match 'mooc2/work/dowork'
    Start-Sleep -Seconds 5
    return $r
}

# 提交后核对: 作业详情页会同时给出「我的答案」和「正确答案」
function Get-CxReview {
    Assert-Cdp
    $js = @'
(() => {
  const t = document.body.innerText;
  const blocks = t.split(/\n(?=\d+\.\s*\()/);
  const out = [];
  for (const b of blocks) {
    const no = (b.match(/^\s*(\d+)\./) || [])[1];
    const mine = (b.match(/我的答案[:：]\s*([\s\S]*?)(?=正确答案|答案解析|$)/) || [])[1];
    const right = (b.match(/正确答案[:：]\s*([\s\S]*?)(?=答案解析|$)/) || [])[1];
    if (!mine || !right) continue;
    const clean = s => s.replace(/\s+/g, '').replace(/；/g, ';');
    out.push({ n: Number(no), mine: mine.replace(/\s+/g, ' ').trim().slice(0, 60), right: right.replace(/\s+/g, ' ').trim().slice(0, 60), same: clean(mine) === clean(right) });
  }
  return JSON.stringify(out);
})()
'@
    return (Invoke-CdpEval -Expression $js -Match 'work/view') | ConvertFrom-Json
}
