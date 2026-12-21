<#
.SYNOPSIS
  Drives headless Chrome over the DevTools protocol to run the site's browser
  checks: true mobile/desktop viewports, screenshots, in-page assertions and
  a record of every network request (used by the consent tests).

.DESCRIPTION
  Reads a JSON scenario file (see scripts/qa/scenarios.json) and writes a JSON
  result file. Each scenario:
    { "name": "...", "url": "...", "width": 375, "height": 812, "mobile": true,
      "fresh": true,                # clear cookies + storage for the origin first
      "javascript": true,           # false = run with JavaScript disabled
      "reducedMotion": true,        # true = prefers-reduced-motion: reduce, false = no-preference,
                                    # omitted = the machine's setting (Windows Server: reduce)
      "waitMs": 2500,
      "steps": [ "js expression run before the checks, e.g. a click" ],
      "screenshot": "path.png",     # optional, viewport screenshot
      "fullPage": false,
      "dpr": 1,                     # device pixel ratio (srcset picks by it)
      "checks": { "label": "js expression returning a value" },
      "expect": { "label": expected value },   # optional; compared as JSON
      "blockUrls": [ "*example.com*" ],        # optional, added to the file-wide list
      "noCache": false,             # true = load with the browser cache disabled
      "throttle": { "latencyMs": 150, "downloadKbps": 1600, "uploadKbps": 750, "cpu": 4 },
                                    # optional DevTools network/CPU throttling (lab only)
      "allowConsoleErrors": false }
  The file is either an array of scenarios or
    { "blockHosts": [ "example.com", ... ], "blockUrls": [ "*host*", ... ],
      "helpers": "js", "scenarios": [ ... ] }
  blockHosts (and their subdomains) fail DNS for the whole browser, iframes
  included; blockUrls apply to every scenario's page (Network.setBlockedURLs).
  Together they keep a test from reaching a live form endpoint, analytics, CRM
  or scheduler. "helpers" runs after each page load and again before checks.
  Results include each check's value, the URLs requested by the page (so a test
  can assert that no third party was contacted), the bytes transferred, and
  console errors. A check
  whose value differs from "expect", or a console error, is a failure: the
  script lists failures and exits 1.

  Windows PowerShell 5.1 or PowerShell 7; Chrome or Edge must be installed.
  Never submits forms or books appointments: scenarios only read the page.

.EXAMPLE
  powershell -File scripts/qa/browser-check.ps1 -Scenarios scripts/qa/scenarios.json -Out qa-results.json -BaseUrl http://127.0.0.1:8080
#>
param(
  [Parameter(Mandatory = $true)][string]$Scenarios,
  [Parameter(Mandatory = $true)][string]$Out,
  [string]$BaseUrl = 'https://corstar.com',
  [string]$Chrome = '',
  [int]$Port = 9333,
  [string]$ShotDir = ''          # when set, every scenario saves <ShotDir>\<name>.png
)
$ErrorActionPreference = 'Stop'

if (-not $Chrome) {
  $Chrome = @(
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe",
    "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe"
  ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}
if (-not $Chrome) { throw 'Chrome or Edge not found.' }

$file = Get-Content -Raw -Encoding UTF8 $Scenarios | ConvertFrom-Json
$globalBlock = @()
$helpers = ''
$blockHosts = @()
if ($file -is [array]) { $list = $file }
else {
  $list = @($file.scenarios)
  if ($file.blockUrls) { $globalBlock = @($file.blockUrls) }
  if ($file.helpers) { $helpers = [string]$file.helpers }
  if ($file.blockHosts) { $blockHosts = @($file.blockHosts) }
}

$chromeArgs = @(
  '--headless=new', '--disable-gpu', '--hide-scrollbars', '--no-first-run',
  '--no-default-browser-check', "--remote-debugging-port=$Port")
if ($blockHosts.Count) {
  # Browser-wide: unlike Network.setBlockedURLs this also covers cross-site
  # iframes, which Chrome runs in their own process.
  foreach ($h in $blockHosts) { if ($h -notmatch '^[A-Za-z0-9.-]+$') { throw "blockHosts: '$h' is not a host name" } }
  $rules = ($blockHosts | ForEach-Object { "MAP $_ ~NOTFOUND, MAP *.$_ ~NOTFOUND" }) -join ', '
  $chromeArgs += ('"--host-resolver-rules=' + $rules + '"')
}
$profileDir = Join-Path ([IO.Path]::GetTempPath()) ("corstar-qa-" + [guid]::NewGuid().ToString('N'))
$chromeArgs += @("--user-data-dir=$profileDir", 'about:blank')
$proc = Start-Process -FilePath $Chrome -PassThru -ArgumentList $chromeArgs

function Get-Json($url) {
  for ($i = 0; $i -lt 40; $i++) {
    try { return Invoke-RestMethod -Uri $url -TimeoutSec 2 } catch { Start-Sleep -Milliseconds 250 }
  }
  throw "DevTools endpoint did not answer: $url"
}

$targets = Get-Json "http://127.0.0.1:$Port/json/list"
$page = $targets | Where-Object { $_.type -eq 'page' } | Select-Object -First 1
$ws = New-Object System.Net.WebSockets.ClientWebSocket
$ws.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
$ws.ConnectAsync([Uri]$page.webSocketDebuggerUrl, [Threading.CancellationToken]::None).Wait()

$script:nextId = 0
$script:events = New-Object System.Collections.ArrayList

function Receive-Message {
  $buffer = New-Object byte[] 1048576
  $ms = New-Object IO.MemoryStream
  do {
    $seg = New-Object ArraySegment[byte] -ArgumentList @(, $buffer)
    $task = $ws.ReceiveAsync($seg, [Threading.CancellationToken]::None)
    if (-not $task.Wait(30000)) { throw 'DevTools receive timed out' }
    $ms.Write($buffer, 0, $task.Result.Count)
  } while (-not $task.Result.EndOfMessage)
  $text = [Text.Encoding]::UTF8.GetString($ms.ToArray())
  return ($text | ConvertFrom-Json)
}

function Send-Command([string]$method, $params = @{}) {
  $script:nextId++
  $id = $script:nextId
  $payload = @{ id = $id; method = $method; params = $params } | ConvertTo-Json -Depth 20 -Compress
  $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
  $seg = New-Object ArraySegment[byte] -ArgumentList @(, $bytes)
  $ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [Threading.CancellationToken]::None).Wait()
  while ($true) {
    $msg = Receive-Message
    if ($msg.PSObject.Properties.Name -contains 'id' -and $msg.id -eq $id) {
      if ($msg.PSObject.Properties.Name -contains 'error') { throw "$method failed: $($msg.error.message)" }
      return $msg.result
    }
    [void]$script:events.Add($msg)
  }
}

function Drain-Events([int]$ms) {
  # Collect events for a while without sending anything: a harmless command
  # round-trip every 250 ms pulls queued events off the socket.
  $deadline = (Get-Date).AddMilliseconds($ms)
  while ((Get-Date) -lt $deadline) {
    [void](Send-Command 'Runtime.evaluate' @{ expression = '1'; returnByValue = $true })
    Start-Sleep -Milliseconds 250
  }
}

function Invoke-Js([string]$expr) {
  $r = Send-Command 'Runtime.evaluate' @{ expression = $expr; returnByValue = $true; awaitPromise = $true }
  if ($r.PSObject.Properties.Name -contains 'exceptionDetails') {
    return "JS ERROR: " + $r.exceptionDetails.exception.description
  }
  # The comma keeps arrays intact: PowerShell would otherwise unroll an empty
  # or one-item array into $null or its single element.
  return , $r.result.value
}

$results = @()
$failures = New-Object System.Collections.ArrayList
function To-Json($v) { return (ConvertTo-Json -InputObject $v -Compress -Depth 10) }
[void](Send-Command 'Page.enable')
[void](Send-Command 'Network.enable')
[void](Send-Command 'Runtime.enable')
# A page driven over DevTools is not the focused window, so :focus and
# :focus-visible styles would never apply. Make it behave like the active tab.
[void](Send-Command 'Emulation.setFocusEmulationEnabled' @{ enabled = $true })

try {
  foreach ($s in $list) {
    $url = if ($s.url -match '^https?://') { $s.url } else { $BaseUrl.TrimEnd('/') + '/' + $s.url.TrimStart('/') }
    $origin = ([Uri]$url).GetLeftPart([UriPartial]::Authority)
    $width = if ($s.width) { [int]$s.width } else { 1440 }
    $height = if ($s.height) { [int]$s.height } else { 900 }
    $mobile = [bool]$s.mobile
    $dpr = if ($s.dpr) { [double]$s.dpr } else { 1 }
    $wait = if ($s.waitMs) { [int]$s.waitMs } else { 2500 }

    if ($s.fresh -ne $false) {
      [void](Send-Command 'Network.clearBrowserCookies')
      [void](Send-Command 'Storage.clearDataForOrigin' @{ origin = $origin; storageTypes = 'all' })
    }
    [void](Send-Command 'Emulation.setDeviceMetricsOverride' @{ width = $width; height = $height; deviceScaleFactor = $dpr; mobile = $mobile })
    [void](Send-Command 'Emulation.setTouchEmulationEnabled' @{ enabled = $mobile })
    [void](Send-Command 'Emulation.setScriptExecutionDisabled' @{ value = ($s.javascript -eq $false) })
    # true = reduce, false = no-preference, absent = the machine's own setting
    # (Windows Server reports "reduce" because its animations are off by default).
    $motion = if ($null -eq $s.reducedMotion) { '' } elseif ($s.reducedMotion) { 'reduce' } else { 'no-preference' }
    [void](Send-Command 'Emulation.setEmulatedMedia' @{ features = @(@{ name = 'prefers-reduced-motion'; value = $motion }) })
    $block = @($globalBlock) + @($s.blockUrls | Where-Object { $_ })
    [void](Send-Command 'Network.setBlockedURLs' @{ urls = @($block) })
    [void](Send-Command 'Network.setCacheDisabled' @{ cacheDisabled = [bool]$s.noCache })
    if ($s.throttle) {
      # DevTools throttling: kilobits per second converted to bytes per second.
      $t = $s.throttle
      [void](Send-Command 'Network.emulateNetworkConditions' @{
          offline = $false; latency = [double]$t.latencyMs
          downloadThroughput = [double]$t.downloadKbps * 1000 / 8
          uploadThroughput = [double]$t.uploadKbps * 1000 / 8 })
      [void](Send-Command 'Emulation.setCPUThrottlingRate' @{ rate = $(if ($t.cpu) { [double]$t.cpu } else { 1 }) })
    } else {
      [void](Send-Command 'Network.emulateNetworkConditions' @{ offline = $false; latency = 0; downloadThroughput = -1; uploadThroughput = -1 })
      [void](Send-Command 'Emulation.setCPUThrottlingRate' @{ rate = 1 })
    }

    $script:events.Clear()
    [void](Send-Command 'Page.navigate' @{ url = $url })
    Drain-Events $wait

    $stepOut = @()
    if ($helpers -and $s.javascript -ne $false) { [void](Invoke-Js $helpers) }
    foreach ($step in @($s.steps)) {
      if (-not $step) { continue }
      $stepOut += Invoke-Js $step
      Drain-Events 1200
    }

    $checks = [ordered]@{}
    # Again, in case a step navigated to another page.
    if ($helpers -and $s.javascript -ne $false) { [void](Invoke-Js $helpers) }
    if ($s.checks) {
      foreach ($p in $s.checks.PSObject.Properties) {
        if ($s.javascript -eq $false) {
          # Script execution is off for the page, but Runtime.evaluate still runs.
        }
        $checks[$p.Name] = Invoke-Js $p.Value
      }
    }

    $shotPath = if ($s.screenshot) { $s.screenshot } elseif ($ShotDir) { Join-Path $ShotDir ($s.name + '.png') } else { $null }
    if ($shotPath) {
      $shotParams = @{ format = 'png' }
      if ($s.fullPage) {
        $m = Send-Command 'Page.getLayoutMetrics'
        $h = [Math]::Min([int]$m.cssContentSize.height, 16000)
        $shotParams.clip = @{ x = 0; y = 0; width = $width; height = $h; scale = 1 }
        $shotParams.captureBeyondViewport = $true
      }
      $shot = Send-Command 'Page.captureScreenshot' $shotParams
      $dir = Split-Path -Parent $shotPath
      if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
      [IO.File]::WriteAllBytes($shotPath, [Convert]::FromBase64String($shot.data))
    }

    $requests = @($script:events | Where-Object { $_.method -eq 'Network.requestWillBeSent' } | ForEach-Object { $_.params.request.url } | Select-Object -Unique)
    $hosts = @($requests | ForEach-Object { try { ([Uri]$_).Host } catch { $_ } } | Where-Object { $_ } | Select-Object -Unique)
    $consoleErrors = @($script:events | Where-Object {
        ($_.method -eq 'Runtime.exceptionThrown') -or
        ($_.method -eq 'Runtime.consoleAPICalled' -and $_.params.type -eq 'error') } |
      ForEach-Object {
        if ($_.method -eq 'Runtime.exceptionThrown') { $_.params.exceptionDetails.exception.description }
        else { ($_.params.args | ForEach-Object { $_.value }) -join ' ' } })

    # Hosts that actually answered (a blocked request is announced but gets no response).
    $answered = @($script:events | Where-Object { $_.method -eq 'Network.responseReceived' } |
      ForEach-Object { try { ([Uri]$_.params.response.url).Host } catch { $null } } |
      Where-Object { $_ -and $_ -ne ([Uri]$url).Host } | Select-Object -Unique)

    # Bytes on the wire (headers + body as received) for every finished request.
    $finished = @($script:events | Where-Object { $_.method -eq 'Network.loadingFinished' })
    $transferBytes = [long]0
    foreach ($f in $finished) { $transferBytes += [long]$f.params.encodedDataLength }

    $failed = @()
    if ($file -isnot [array] -and $file.noThirdPartyResponses -and $answered.Count) {
      $failed += ("third-party hosts answered: " + ($answered -join ', '))
    }
    if ($s.expect) {
      foreach ($p in $s.expect.PSObject.Properties) {
        $want = To-Json $p.Value
        $got = if ($checks.Contains($p.Name)) { To-Json $checks[$p.Name] } else { '(no such check)' }
        if ($want -ne $got) { $failed += ("{0}: expected {1}, got {2}" -f $p.Name, $want, $got) }
      }
    }
    if ($consoleErrors.Count -and -not $s.allowConsoleErrors) { $failed += ("console errors: " + ($consoleErrors -join ' | ')) }
    foreach ($m in $failed) { [void]$failures.Add(("{0} - {1}" -f $s.name, $m)) }

    $results += [ordered]@{
      name = $s.name; url = $url; width = $width; mobile = $mobile
      passed = ($failed.Count -eq 0); failures = $failed
      steps = $stepOut; checks = $checks
      requestHosts = $hosts; requestCount = $requests.Count; thirdPartyResponses = $answered
      transferBytes = $transferBytes; requestsFinished = $finished.Count
      consoleErrors = $consoleErrors
    }
    Write-Host ("{0}  {1}" -f $(if ($failed.Count) { 'FAIL' } else { 'ok  ' }), $s.name)
    foreach ($m in $failed) { Write-Host ("      $m") }
  }
}
finally {
  try { $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'done', [Threading.CancellationToken]::None).Wait(2000) | Out-Null } catch {}
  try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch {}
  Start-Sleep -Milliseconds 500
  Remove-Item -Recurse -Force $profileDir -ErrorAction SilentlyContinue
}

$results | ConvertTo-Json -Depth 10 | Set-Content -Encoding UTF8 $Out
Write-Host "wrote $Out"
if ($failures.Count) {
  Write-Host ("{0} failure(s) in {1} scenario(s)." -f $failures.Count, $results.Count)
  exit 1
}
Write-Host ("All {0} scenario(s) passed." -f $results.Count)
