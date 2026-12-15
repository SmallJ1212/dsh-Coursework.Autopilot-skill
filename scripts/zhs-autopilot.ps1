# =====================================================================
#  zhs-autopilot.ps1  —  智慧树(知到)作业 自动作答工具包
#  依赖: 本机 Edge/Chrome 以 --remote-debugging-port=9222 启动, 且已登录
#  用法: 见 README.md; 仅通过 CDP 操作浏览器, 不接触账号密码
#  边界: 不处理任何验证码; 遇到验证码立即停止并返回 CAPTCHA
# =====================================================================

$script:CdpBase = 'http://127.0.0.1:9222'
$script:MsgId = 0
$script:ZPaused = New-Object System.Collections.ArrayList

# ---------- CDP 基础设施 ----------
function Z-CdpTargets {
    $r = Invoke-RestMethod "$script:CdpBase/json/list" -TimeoutSec 10
    foreach ($t in $r) { $t }
}

function Z-Connect {
    param([string]$WebSocketUrl, [int]$Attempts = 4)
    for ($i = 1; $i -le $Attempts; $i++) {
        $ws = [System.Net.WebSockets.ClientWebSocket]::new()
        $ws.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
        try {
            $ws.ConnectAsync([uri]$WebSocketUrl, [Threading.CancellationToken]::None).Wait(10000) | Out-Null
            if ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) { return $ws }
        } catch { }
        $ws.Dispose()
        Start-Sleep -Milliseconds (300 * $i)
    }
    throw "CDP 连接失败: $WebSocketUrl"
}

function Z-Send {
    param($Ws, [string]$Json)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Json)
    $Ws.SendAsync([ArraySegment[byte]]::new($bytes), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).Wait(15000) | Out-Null
}

function Z-Recv {
    param($Ws, [int]$TimeoutMs = 20000)
    $sb = [System.Text.StringBuilder]::new()
    $buf = [byte[]]::new(131072)
    do {
        $task = $Ws.ReceiveAsync([ArraySegment[byte]]::new($buf), [Threading.CancellationToken]::None)
        if (-not $task.Wait($TimeoutMs)) { throw 'CDP 接收超时' }
        $r = $task.Result
        if ($r.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'CDP 连接关闭' }
        [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count))
    } while (-not $r.EndOfMessage)
    $sb.ToString()
}

# 等待指定 id 的响应; 期间到达的 Fetch.requestPaused 进入缓冲队列(不会丢弃)
function Z-WaitId {
    param($Ws, [int]$Id, [int]$TimeoutMs = 20000)
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        try { $msg = (Z-Recv -Ws $Ws -TimeoutMs 20000) | ConvertFrom-Json } catch { return $null }
        if ($msg.id -eq $Id) {
            if ($msg.error) { throw "CDP 错误: $($msg.error.message)" }
            return $msg.result
        }
        if ($msg.method -eq 'Fetch.requestPaused') { [void]$script:ZPaused.Add($msg.params) }
    }
    return $null
}

function Z-Call {
    param($Ws, [string]$Method, $Params, [int]$TimeoutMs = 20000)
    $script:MsgId++
    $id = $script:MsgId
    $payload = [ordered]@{ id = $id; method = $Method }
    if ($null -ne $Params) { $payload['params'] = $Params }
    Z-Send -Ws $Ws -Json ($payload | ConvertTo-Json -Depth 20 -Compress)
    return (Z-WaitId -Ws $Ws -Id $id -TimeoutMs $TimeoutMs)
}

function Z-Fire {
    param($Ws, [string]$Method, $Params)
    $script:MsgId++
    $payload = [ordered]@{ id = $script:MsgId; method = $Method }
    if ($null -ne $Params) { $payload['params'] = $Params }
    Z-Send -Ws $Ws -Json ($payload | ConvertTo-Json -Depth 20 -Compress)
}

function Z-Eval {
    param($Ws, [string]$Expression, [int]$TimeoutMs = 30000)
    $res = Z-Call -Ws $Ws -Method 'Runtime.evaluate' -Params @{
        expression = $Expression; returnByValue = $true; awaitPromise = $false; userGesture = $true
    } -TimeoutMs $TimeoutMs
    if ($res.exceptionDetails) { throw "JS 异常: $($res.exceptionDetails.text)" }
    return $res.result.value
}

function Z-ClickAt {
    param($Ws, [int]$X, [int]$Y)
    Z-Call -Ws $Ws -Method 'Input.dispatchMouseEvent' -Params @{ type = 'mouseMoved'; x = $X; y = $Y } | Out-Null
    Z-Call -Ws $Ws -Method 'Input.dispatchMouseEvent' -Params @{ type = 'mousePressed'; x = $X; y = $Y; button = 'left'; clickCount = 1 } | Out-Null
    Z-Call -Ws $Ws -Method 'Input.dispatchMouseEvent' -Params @{ type = 'mouseReleased'; x = $X; y = $Y; button = 'left'; clickCount = 1 } | Out-Null
}

# ---------- Fetch 拦截 ----------
function Z-FetchOn {
    param($Ws, [string[]]$Patterns)
    $script:ZPaused.Clear()
    $pats = @()
    foreach ($p in $Patterns) { $pats += @{ urlPattern = $p; requestStage = 'Response' } }
    Z-Call -Ws $Ws -Method 'Fetch.enable' -Params @{ patterns = $pats } | Out-Null
}

function Z-Navigate {
    param($Ws, [string]$Url)
    # 后台标签页会被节流, SPA 可能不渲染; 导航前切到前台
    try { Z-Call -Ws $Ws -Method 'Page.bringToFront' -TimeoutMs 5000 | Out-Null } catch { }
    Z-Fire -Ws $Ws -Method 'Page.navigate' -Params @{ url = $Url }
    Start-Sleep -Milliseconds 400
}

# 泵事件, 收集匹配接口的全部响应体, 返回每个接口中最长的一条(分页/重试会多次调用)
function Z-PumpBodies {
    param($Ws, [string[]]$Patterns, [int]$TimeoutSec = 40)
    $bodies = @{}
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if ($script:ZPaused.Count -eq 0) {
            try { $msg = (Z-Recv -Ws $Ws -TimeoutMs 20000) | ConvertFrom-Json } catch { break }
            if ($msg.method -eq 'Fetch.requestPaused') { [void]$script:ZPaused.Add($msg.params) }
            continue
        }
        $p = $script:ZPaused[0]
        $script:ZPaused.RemoveAt(0)
        $hit = $Patterns | Where-Object { $p.request.url -like $_ } | Select-Object -First 1
        if ($hit) {
            try {
                $body = Z-Call -Ws $Ws -Method 'Fetch.getResponseBody' -Params @{ requestId = $p.requestId } -TimeoutMs 15000
                $txt = if ($body.base64Encoded) { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($body.body)) } else { $body.body }
                if (-not $bodies.ContainsKey($hit)) { $bodies[$hit] = New-Object System.Collections.ArrayList }
                [void]$bodies[$hit].Add($txt)
            } catch { }
        }
        try { Z-Call -Ws $Ws -Method 'Fetch.continueRequest' -Params @{ requestId = $p.requestId } -TimeoutMs 6000 | Out-Null } catch { }
    }
    $best = @{}
    foreach ($k in $bodies.Keys) { $best[$k] = ($bodies[$k] | Sort-Object -Property Length -Descending | Select-Object -First 1) }
    return $best
}

# ---------- 列表页: 读取未提交的作业 ----------
function Get-ZListItems {
    param($Ws)
    $js = @'
(() => {
  const lis = [...document.querySelectorAll('li')];
  const out = [];
  for (const l of lis) {
    const a = l.querySelector('a.jobExamComBtn');
    if (!a) continue;
    if ((a.innerText || '').trim() !== '开始答题') continue;   // 已提交条目是「申请重做/退回重做」
    const name = (l => {
      const el = l.querySelector('.examTit span.name') || l.querySelector('.examTit');
      if (!el) return '';
      return (el.textContent || '').replace(/\s+/g, ' ').trim();
    })(l);
    if (!name) continue;
    out.push({ name: name });
  }
  return JSON.stringify(out);
})()
'@
    $raw = Z-Eval -Ws $Ws -Expression $js
    $parsed = $raw | ConvertFrom-Json
    return $parsed
}

function Get-ZListTabs {
    return @(Z-CdpTargets | Where-Object { $_.type -eq 'page' -and $_.url -like '*stuExamWeb*' -and $_.url -like '*webExamList*' -and $_.url -notlike '*dohomework*' -and $_.url -notlike '*checkHomework*' })
}

function Get-ZBaseListUrl {
    param([string]$Url)
    if ($Url -match '(https://[^#]+stuExamWeb\.html#/webExamList)\?recruitId=([^&]+)') {
        return "$($Matches[1])?recruitId=$($Matches[2])"
    }
    return $null
}

# 在列表页上找到某个作业的「开始答题」按钮位置
function Z-GetStartRect {
    param($Ws, [string]$Name)
    $js = @"
(() => {
  const target = '$Name';
  const nameOf = li => {
    const el = li.querySelector('.examTit span.name') || li.querySelector('.examTit');
    return el ? (el.textContent || '').replace(/\s+/g, ' ').trim() : '';
  };
  const lis = [...document.querySelectorAll('li')].filter(l => l.querySelector('a.jobExamComBtn'));
  const li = lis.find(l => nameOf(l) === target);
  if (!li) return JSON.stringify({ err: 'not-found' });
  const a = li.querySelector('a.jobExamComBtn');
  a.scrollIntoView({ block: 'center' });
  const r = a.getBoundingClientRect();
  const x = Math.round(r.left + r.width / 2), y = Math.round(r.top + r.height / 2);
  const hit = document.elementFromPoint(x, y);
  const ok = !!(hit && (a === hit || a.contains(hit)));
  return JSON.stringify({ x: x, y: y, ok: ok, top: Math.round(r.top) });
})()
"@
    return (Z-Eval -Ws $Ws -Expression $js) | ConvertFrom-Json
}

function Z-CloseTab {
    param([string]$Id)
    try { Invoke-RestMethod -Method Put -Uri "$script:CdpBase/json/close/$Id" -TimeoutSec 10 | Out-Null } catch { }
}

# ---------- 主流程: 逐份打开作业并抓取试卷 ----------
function Get-ZPapers {
    param(
        [Parameter(Mandatory = $true)] [string]$OutDir,
        [string]$Only = ''
    )
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $manifest = @()
    $tabs = Get-ZListTabs
    if (@($tabs).Count -eq 0) { throw '没有找到作业列表页(请先在浏览器打开各门课的「作业考试」页面)' }

    foreach ($tab in $tabs) {
        $base = Get-ZBaseListUrl -Url $tab.url
        if (-not $base) { continue }
        $ws = Z-Connect -WebSocketUrl $tab.webSocketDebuggerUrl
        try {
            Z-Navigate -Ws $ws -Url 'about:blank'
            Z-Navigate -Ws $ws -Url $base
            # 等文档真正就绪, 避免在导航过程中取 DOM 触发 "Execution context destroyed"
            $deadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $deadline) {
                try { $rs = Z-Eval -Ws $ws -Expression 'document.readyState' } catch { $rs = '' }
                if ($rs -eq 'complete') { break }
                Start-Sleep -Milliseconds 600
            }
            Start-Sleep -Seconds 3
            # 列表有时会先渲染成"一整块"，等条目拆分完成再取
            $items = @()
            for ($k = 0; $k -lt 8; $k++) {
                $items = @(Get-ZListItems -Ws $ws)
                $bad = @($items | Where-Object { $_.name.Length -gt 20 -or $_.name -match '\s' })
                if ($items.Count -gt 0 -and $bad.Count -eq 0) { break }
                Start-Sleep -Milliseconds 1200
            }
        } finally { $ws.Dispose() }
        if ($Only) { $items = @($items | Where-Object { $_.name -like "*$Only*" }) }
        Write-Host "课程页 $($tab.url.Substring($tab.url.IndexOf('recruitId='))) : 待答 $($items.Count) 份"

        foreach ($it in $items) {
            $before = @(Z-CdpTargets | Where-Object { $_.type -eq 'page' } | ForEach-Object { $_.id })

            # 点击「开始答题」(需要真实鼠标事件, 合成的 click 打不开新标签页)
            $opened = $null
            for ($try = 0; $try -lt 2 -and -not $opened; $try++) {
                $ws = Z-Connect -WebSocketUrl $tab.webSocketDebuggerUrl
                try {
                    $rc = Z-GetStartRect -Ws $ws -Name $it.name
                    if ($rc.err) { break }
                    Z-ClickAt -Ws $ws -X $rc.x -Y $rc.y
                } finally { $ws.Dispose() }

                $deadline = (Get-Date).AddSeconds(18)
                while ((Get-Date) -lt $deadline -and -not $opened) {
                    $new = @(Z-CdpTargets | Where-Object { $_.type -eq 'page' -and $_.url -like '*dohomework*' -and $before -notcontains $_.id })
                    if ($new.Count -gt 0) { $opened = $new[0] } else { Start-Sleep -Milliseconds 500 }
                }
                if (-not $opened) { Start-Sleep -Milliseconds 1200 }
            }
            if (-not $opened) { Write-Host "FAIL $($it.name) : 没有打开答题页"; continue }

            # 抓取这份试卷
            $ws = Z-Connect -WebSocketUrl $opened.webSocketDebuggerUrl
            $paper = $null
            try {
                Z-FetchOn -Ws $ws -Patterns @('*student/doHomework*')
                Z-Navigate -Ws $ws -Url 'about:blank'
                Z-Navigate -Ws $ws -Url $opened.url
                $bodies = Z-PumpBodies -Ws $ws -Patterns @('*student/doHomework*') -TimeoutSec 30
                $paper = $bodies['*student/doHomework*']
            } catch { } finally { $ws.Dispose() }

            if (-not $paper) { Z-CloseTab -Id $opened.id; Write-Host "FAIL $($it.name) : 未取到试卷数据"; continue }

            $j = $paper | ConvertFrom-Json
            $eb = $j.rt.examBase
            $course = $eb.courseName
            $safe = ($it.name -replace '[\\/:*?"<>|]', '_')
            $file = Join-Path $OutDir ("{0}__{1}.json" -f ($course -replace '[\\/:*?"<>|]', '_'), $safe)
            [IO.File]::WriteAllText($file, $paper, [Text.Encoding]::UTF8)

            $manifest += [pscustomobject]@{
                course = $course; name = $it.name; url = $opened.url
                totalScore = $eb.totalScore; problemNum = $eb.problemNum; paperFile = $file
                openedAt = (Get-Date -Format 's')
            }
            Write-Host "OK $course / $($it.name)"
            Z-CloseTab -Id $opened.id
            Start-Sleep -Milliseconds 600
        }
    }

    $mf = Join-Path $OutDir 'manifest.json'
    [IO.File]::WriteAllText($mf, ($manifest | ConvertTo-Json -Depth 6), [Text.Encoding]::UTF8)
    Write-Host "manifest: $mf  ($($manifest.Count) 份)"
    return $mf
}

# ---------- 兜底: 从已打开的答题页抓题(手动点开 1~N 个作业后使用) ----------
function Get-ZPapersFromOpenTabs {
    param([Parameter(Mandatory = $true)] [string]$OutDir)
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $manifest = @()
    $tabs = @(Z-CdpTargets | Where-Object { $_.type -eq 'page' -and $_.url -like '*dohomework*' })
    if ($tabs.Count -eq 0) { throw '没有已打开的答题页' }
    $seen = @{}
    foreach ($opened in $tabs) {
        if ($seen.ContainsKey($opened.url)) { continue }
        $seen[$opened.url] = $true
        $ws = Z-Connect -WebSocketUrl $opened.webSocketDebuggerUrl
        $paper = $null
        try {
            Z-FetchOn -Ws $ws -Patterns @('*student/doHomework*')
            Z-Navigate -Ws $ws -Url 'about:blank'
            Z-Navigate -Ws $ws -Url $opened.url
            $bodies = Z-PumpBodies -Ws $ws -Patterns @('*student/doHomework*') -TimeoutSec 30
            $paper = $bodies['*student/doHomework*']
        } catch { } finally { $ws.Dispose() }
        if (-not $paper) { Write-Host "FAIL $($opened.url)"; continue }

        $j = $paper | ConvertFrom-Json
        $eb = $j.rt.examBase
        $course = $eb.courseName
        $safe = ($eb.name -replace '[\\/:*?"<>|]', '_')
        $file = Join-Path $OutDir ("{0}__{1}.json" -f ($course -replace '[\\/:*?"<>|]', '_'), $safe)
        [IO.File]::WriteAllText($file, $paper, [Text.Encoding]::UTF8)
        $manifest += [pscustomobject]@{
            course = $course; name = $eb.name; url = $opened.url
            totalScore = $eb.totalScore; problemNum = $eb.problemNum; paperFile = $file
            openedAt = (Get-Date -Format 's')
        }
        Write-Host "OK $course / $($eb.name)"
    }
    $mf = Join-Path $OutDir 'manifest.json'
    [IO.File]::WriteAllText($mf, ($manifest | ConvertTo-Json -Depth 6), [Text.Encoding]::UTF8)
    Write-Host "manifest: $mf  ($($manifest.Count) 份)"
    return $mf
}

# ---------- 题面导出 ----------
function Export-ZPaperText {
    param([string]$ManifestPath, [string]$OutFile)
    $mf = [IO.File]::ReadAllText($ManifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $sb = [System.Text.StringBuilder]::new()
    foreach ($m in $mf) {
        $j = [IO.File]::ReadAllText($m.paperFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $eb = $j.rt.examBase
        [void]$sb.AppendLine("### $($m.course) / $($m.name)   (共 $($eb.problemNum) 题, 满分 $($eb.totalScore))")
        $n = 0
        foreach ($part in $eb.workExamParts) {
            foreach ($q in $part.questionDtos) {
                $n++
                [void]$sb.AppendLine("$n. [$($q.questionType.name)] $($q.name)  ($($q.questionScore)分)")
                foreach ($o in $q.questionOptions) { [void]$sb.AppendLine("    $($o.id) | $($o.content)") }
            }
        }
        [void]$sb.AppendLine('')
    }
    [IO.File]::WriteAllText($OutFile, $sb.ToString(), [Text.Encoding]::UTF8)
    return $OutFile
}

# ---------- 作答 / 提交 ----------
function Test-ZCaptcha {
    param($Ws)
    try { return [bool](Z-Eval -Ws $Ws -Expression '(() => /请完成安全验证|滑块验证|请点击大写|安全验证/.test(document.body.innerText))()') } catch { return $false }
}

function Z-Goto {
    # 硬导航: 先到 about:blank 并确认落地, 再去目标页并确认 URL, 避免 SPA 只改 hash 不换页
    param($Ws, [string]$Url, [int]$TimeoutSec = 25)
    Z-Call -Ws $Ws -Method 'Page.navigate' -Params @{ url = 'about:blank' } -TimeoutMs 15000 | Out-Null
    $deadline = (Get-Date).AddSeconds(8)
    while ((Get-Date) -lt $deadline) {
        try { $h = Z-Eval -Ws $Ws -Expression 'location.href' } catch { $h = '' }
        if ($h -eq 'about:blank') { break }
        Start-Sleep -Milliseconds 250
    }
    Z-Call -Ws $Ws -Method 'Page.navigate' -Params @{ url = $Url } -TimeoutMs 15000 | Out-Null
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 700
        try { $h = Z-Eval -Ws $Ws -Expression 'location.href' } catch { $h = '' }
        if ($h -eq $Url) {
            try { $rs = Z-Eval -Ws $Ws -Expression 'document.readyState' } catch { $rs = '' }
            if ($rs -eq 'complete') { return $true }
        }
    }
    return $false
}

function Invoke-ZSubmit {
    param(
        [Parameter(Mandatory = $true)] [string]$ManifestPath,
        [Parameter(Mandatory = $true)] [string]$AnswersPath,
        [int]$DelaySec = 8,
        [switch]$DryRun,
        [string]$Only = ''
    )
    $mf = [IO.File]::ReadAllText($ManifestPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $ans = [IO.File]::ReadAllText($AnswersPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $results = @()

    foreach ($m in $mf) {
        if ($Only -and $m.name -notlike "*$Only*") { continue }
        $key = "$($m.course)/$($m.name)"
        $groups = $ans.$key
        if (-not $groups) { $results += [pscustomobject]@{ paper = $key; ok = $false; msg = 'no-answers' }; continue }

        $tab = Z-CdpTargets | Where-Object { $_.type -eq 'page' } | Select-Object -First 1
        if (-not $tab) { break }
        $ws = Z-Connect -WebSocketUrl $tab.webSocketDebuggerUrl
        $log = New-Object System.Collections.ArrayList
        try {
            $script:ZPaused.Clear()
            $navOk = Z-Goto -Ws $ws -Url $m.url
            if (-not $navOk) { $results += [pscustomobject]@{ paper = $key; ok = $false; msg = '导航失败' }; continue }

            $n = [int]$m.problemNum
            $safeName = ($m.name -replace "'", "\'")
            $titleJs = "(() => document.body.innerText.indexOf('$safeName') >= 0)()"
            $ready = $false
            $deadline = (Get-Date).AddSeconds(30)
            while ((Get-Date) -lt $deadline) {
                try {
                    $c = Z-Eval -Ws $ws -Expression 'document.querySelectorAll(".examPaper_subject").length'
                    $has = Z-Eval -Ws $ws -Expression $titleJs
                } catch { $c = -1; $has = $false }
                if ($c -eq $n -and $has) { $ready = $true; break }
                Start-Sleep -Milliseconds 700
            }
            if (-not $ready) { $results += [pscustomobject]@{ paper = $key; ok = $false; msg = '页面未渲染' }; continue }
            Start-Sleep -Milliseconds 800

            if (Test-ZCaptcha $ws) { $results += [pscustomobject]@{ paper = $key; ok = $false; msg = 'CAPTCHA' }; break }

            for ($i = 0; $i -lt $n; $i++) {
                $ids = @($groups[$i])
                if ($ids.Count -eq 0) { [void]$log.Add("q$($i+1):空"); continue }
                $payload = ($ids | ForEach-Object { "'" + $_ + "'" }) -join ','
                $js = @"
(() => {
  const ids = [$payload];
  const res = []; let block = null;
  for (const id of ids) {
    const inp = document.querySelector('input[value="' + id + '"]');
    if (!inp) { res.push(id + ':missing'); continue; }
    if (!block) { block = inp.closest('.examPaper_subject'); }
    if (!inp.checked) { inp.click(); }
    res.push(id + ':' + inp.checked);
  }
  if (block) { for (const c of block.querySelectorAll('input[type=checkbox]')) { if (c.checked && ids.indexOf(c.value) === -1) { c.click(); } } }
  return JSON.stringify(res);
})()
"@
                [void]$log.Add("q$($i+1):" + (Z-Eval -Ws $ws -Expression $js))
                Start-Sleep -Milliseconds 400
                if ($i -lt $n - 1) {
                    $nx = @'
(() => { const b = [...document.querySelectorAll('*')].find(e => e.children.length === 0 && e.textContent.trim() === '下一题'); if (!b) return 'missing'; b.click(); return 'ok'; })()
'@
                    [void]$log.Add('→' + (Z-Eval -Ws $ws -Expression $nx))
                    Start-Sleep -Milliseconds 900
                }
            }

            if ($DryRun) { $results += [pscustomobject]@{ paper = $key; ok = $true; msg = 'DRYRUN ' + ($log -join ' ') }; if ($DelaySec) { Start-Sleep -Seconds $DelaySec }; continue }

            $sub = @'
(() => { const b = [...document.querySelectorAll('*')].find(e => e.children.length === 0 && e.textContent.trim() === '提交作业'); if (!b) return 'missing'; b.click(); return 'ok'; })()
'@
            [void]$log.Add('提交:' + (Z-Eval -Ws $ws -Expression $sub))
            Start-Sleep -Milliseconds 1500
            $conf = @'
(() => {
  const b = [...document.querySelectorAll('div,span,button,a')].filter(e => e.children.length === 0 && e.textContent.trim() === '确定');
  if (!b.length) return 'no-dialog';
  b[b.length - 1].click();
  return 'ok';
})()
'@
            [void]$log.Add('确认:' + (Z-Eval -Ws $ws -Expression $conf))
            Start-Sleep -Milliseconds 3000

            $sc = @'
(() => {
  const t = document.body.innerText;
  const a = t.match(/本次获得的成绩是\s*([0-9.]+)\s*分/);
  const b = t.match(/得\s*分[:：]?\s*([0-9.]+)/);
  return JSON.stringify({ score: a ? a[1] : (b ? b[1] : null), done: /返回作业考试/.test(t) });
})()
'@
            $r = (Z-Eval -Ws $ws -Expression $sc) | ConvertFrom-Json
            $results += [pscustomobject]@{ paper = $key; ok = [bool]$r.done; score = $r.score; total = $m.totalScore; msg = ($log -join ' ') }
        } catch {
            $results += [pscustomobject]@{ paper = $key; ok = $false; msg = 'ERR ' + $_.Exception.Message }
        } finally { $ws.Dispose() }

        if ($DelaySec -gt 0) { Start-Sleep -Seconds $DelaySec }
    }
    return $results
}

# ---------- 成绩 ----------
function Get-ZScores {
    param([string]$ListUrl)
    $tab = Z-CdpTargets | Where-Object { $_.type -eq 'page' } | Select-Object -First 1
    if (-not $tab) { return @() }
    $ws = Z-Connect -WebSocketUrl $tab.webSocketDebuggerUrl
    try {
        $script:ZPaused.Clear()
        Z-Navigate -Ws $ws -Url 'about:blank'
        Z-Navigate -Ws $ws -Url $ListUrl
        Start-Sleep -Seconds 6
        $click = @'
(() => { const c = [...document.querySelectorAll('div,span,li,a')].filter(e => e.textContent.trim() === '已提交' && e.children.length <= 2); if (c.length) c[c.length-1].click(); return c.length; })()
'@
        Z-Eval -Ws $ws -Expression $click | Out-Null
        Start-Sleep -Seconds 4
        $dump = @'
(() => { const o = []; for (const l of document.querySelectorAll('li')) { const t = l.innerText.replace(/\n+/g,'|'); if (/单元测试|考试/.test(t) && /作业成绩/.test(t)) o.push(t.slice(0,42)); } return JSON.stringify(o); })()
'@
        return (Z-Eval -Ws $ws -Expression $dump) | ConvertFrom-Json
    } finally { $ws.Dispose() }
}
