#Requires -Version 5.1
# Minimal Chrome DevTools Protocol client for an Edge/Chrome instance that was
# started with --remote-debugging-port=9222.
# Dot-source this file, then use: Get-CdpTargets / New-CdpTab / Invoke-CdpEval

$script:CdpBase = 'http://127.0.0.1:9222'

function Get-CdpTargets {
    # PowerShell 5.1's Invoke-RestMethod emits a JSON array as ONE object, so the
    # array has to be enumerated by hand or pipeline filtering silently breaks.
    $r = Invoke-RestMethod "$script:CdpBase/json/list" -TimeoutSec 10
    foreach ($t in $r) { $t }
}

function Get-CdpVersion {
    Invoke-RestMethod "$script:CdpBase/json/version" -TimeoutSec 10
}

# Opens a new tab. Returns the target object (has .id and .webSocketDebuggerUrl).
function New-CdpTab {
    param([string]$Url = 'about:blank')
    Invoke-RestMethod -Method Put -Uri ("$script:CdpBase/json/new?" + [uri]::EscapeDataString($Url)) -TimeoutSec 15
}

function Close-CdpTab {
    param([string]$TargetId)
    try {
        Invoke-RestMethod -Method Put -Uri "$script:CdpBase/json/close/$TargetId" -TimeoutSec 10 | Out-Null
        $true
    } catch { $false }
}

# Picks the page target whose URL matches -or the first page if -Match is omitted.
function Select-CdpTarget {
    param([string]$Match)
    $pages = @(Get-CdpTargets | Where-Object { $_.type -eq 'page' })
    if ($Match) { $pages = @($pages | Where-Object { $_.url -like "*$Match*" }) }
    if ($pages.Count -eq 0) { throw "No page target matching '$Match'" }
    $pages[0]
}

function Connect-Cdp {
    param([string]$WebSocketUrl, [int]$Attempts = 4)
    $last = $null
    for ($i = 1; $i -le $Attempts; $i++) {
        $ws = [System.Net.WebSockets.ClientWebSocket]::new()
        $ws.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
        try {
            $ws.ConnectAsync([uri]$WebSocketUrl, [Threading.CancellationToken]::None).Wait(10000) | Out-Null
            if ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) { return $ws }
            $last = "state=$($ws.State)"
        } catch {
            $e = $_.Exception
            $inner = while ($e.InnerException) { $e = $e.InnerException; $e.Message }
            $last = ($inner | Select-Object -Last 1)
        }
        $ws.Dispose()
        Start-Sleep -Milliseconds (250 * $i)
    }
    throw "CDP websocket connect failed after $Attempts attempts: $last"
}

function Send-CdpFrame {
    param($Ws, [string]$Json)
    $bytes = [Text.Encoding]::UTF8.GetBytes($Json)
    $seg = [ArraySegment[byte]]::new($bytes)
    $Ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).Wait(15000) | Out-Null
}

function Receive-CdpFrame {
    param($Ws, [int]$TimeoutMs = 20000)
    $sb = [System.Text.StringBuilder]::new()
    $buf = [byte[]]::new(131072)
    do {
        $task = $Ws.ReceiveAsync([ArraySegment[byte]]::new($buf), [Threading.CancellationToken]::None)
        if (-not $task.Wait($TimeoutMs)) { throw 'CDP receive timeout' }
        $r = $task.Result
        if ($r.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'CDP socket closed' }
        [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count))
    } while (-not $r.EndOfMessage)
    $sb.ToString()
}

# Sends a raw CDP command and waits for the matching reply, skipping events.
function Invoke-Cdp {
    param($Ws, [string]$Method, $Params, [int]$TimeoutMs = 25000)
    # DevTools requires an integer id; a string id is rejected with -32600.
    $script:CdpMsgId = [int]$script:CdpMsgId + 1
    $id = $script:CdpMsgId
    $payload = [ordered]@{ id = $id; method = $Method }
    if ($null -ne $Params) { $payload['params'] = $Params }
    Send-CdpFrame -Ws $Ws -Json ($payload | ConvertTo-Json -Depth 30 -Compress)

    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        $raw = Receive-CdpFrame -Ws $Ws -TimeoutMs 8000
        $msg = $raw | ConvertFrom-Json
        if ($msg.id -eq $id) {
            if ($msg.error) { throw "CDP error [$Method]: $($msg.error.message)" }
            return $msg.result
        }
        if ($msg.error -and -not $msg.id) { throw "CDP protocol error [$Method]: $($msg.error.message)" }
    }
    throw "CDP timeout waiting for $Method"
}

# Evaluates JS in the page and returns the deserialized value.
# -Await makes it wait for a returned Promise.
function Invoke-CdpEval {
    param(
        [string]$Expression,
        [string]$Match,
        [switch]$Await,
        [int]$TimeoutMs = 30000,
        $Ws
    )
    $ownWs = $false
    if (-not $Ws) {
        $target = Select-CdpTarget -Match $Match
        $Ws = Connect-Cdp -WebSocketUrl $target.webSocketDebuggerUrl
        $ownWs = $true
    }
    try {
        $p = @{
            expression    = $Expression
            returnByValue = $true
            awaitPromise  = [bool]$Await
            userGesture   = $true
        }
        $res = Invoke-Cdp -Ws $Ws -Method 'Runtime.evaluate' -Params $p -TimeoutMs $TimeoutMs
        if ($res.exceptionDetails) {
            throw "JS exception: $($res.exceptionDetails.text) $($res.exceptionDetails.exception.description)"
        }
        return $res.result.value
    } finally {
        if ($ownWs -and $Ws) { $Ws.Dispose() }
    }
}

# Convenience: evaluate an expression that returns a JSON string, then parse it.
function Invoke-CdpJson {
    param([string]$Expression, [string]$Match, [switch]$Await, [int]$TimeoutMs = 30000)
    $raw = Invoke-CdpEval -Expression $Expression -Match $Match -Await:$Await -TimeoutMs $TimeoutMs
    if ($null -eq $raw -or $raw -eq '') { return $null }
    if ($raw -is [string]) { return ($raw | ConvertFrom-Json) }
    return $raw
}

function Save-CdpScreenshot {
    param([string]$Path, [string]$Match, [switch]$FullPage)
    $target = Select-CdpTarget -Match $Match
    $ws = Connect-Cdp -WebSocketUrl $target.webSocketDebuggerUrl
    try {
        if ($FullPage) {
            $metrics = Invoke-Cdp -Ws $ws -Method 'Page.getLayoutMetrics'
            $h = [int][math]::Ceiling($metrics.cssContentSize.height)
            $w = [int][math]::Ceiling($metrics.cssContentSize.width)
            $shot = Invoke-Cdp -Ws $ws -Method 'Page.captureScreenshot' -Params @{
                format = 'png'; captureBeyondViewport = $true
                clip = @{ x = 0; y = 0; width = $w; height = $h; scale = 1 }
            } -TimeoutMs 60000
        } else {
            $shot = Invoke-Cdp -Ws $ws -Method 'Page.captureScreenshot' -Params @{ format = 'png' } -TimeoutMs 60000
        }
        [System.IO.File]::WriteAllBytes($Path, [Convert]::FromBase64String($shot.data))
        $Path
    } finally { $ws.Dispose() }
}
