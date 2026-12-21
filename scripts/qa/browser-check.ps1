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
      "waitMs": 2500,
      "steps": [ "js expression run before the checks, e.g. a click" ],
      "screenshot": "path.png",     # optional, viewport screenshot
      "fullPage": false,
      "checks": { "label": "js expression returning a value" } }
  Results include each check's value, the URLs requested by the page (so a test
  can assert that no third party was contacted), and console errors.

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

$profileDir = Join-Path ([IO.Path]::GetTempPath()) ("corstar-qa-" + [guid]::NewGuid().ToString('N'))
$proc = Start-Process -FilePath $Chrome -PassThru -ArgumentList @(
  '--headless=new', '--disable-gpu', '--hide-scrollbars', '--no-first-run',
  '--no-default-browser-check', "--remote-debugging-port=$Port",
  "--user-data-dir=$profileDir", 'about:blank')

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
  return $r.result.value
}

$list = Get-Content -Raw -Encoding UTF8 $Scenarios | ConvertFrom-Json
$results = @()
[void](Send-Command 'Page.enable')
[void](Send-Command 'Network.enable')
[void](Send-Command 'Runtime.enable')

try {
  foreach ($s in $list) {
    $url = if ($s.url -match '^https?://') { $s.url } else { $BaseUrl.TrimEnd('/') + '/' + $s.url.TrimStart('/') }
    $origin = ([Uri]$url).GetLeftPart([UriPartial]::Authority)
    $width = if ($s.width) { [int]$s.width } else { 1440 }
    $height = if ($s.height) { [int]$s.height } else { 900 }
    $mobile = [bool]$s.mobile
    $wait = if ($s.waitMs) { [int]$s.waitMs } else { 2500 }

    if ($s.fresh -ne $false) {
      [void](Send-Command 'Network.clearBrowserCookies')
      [void](Send-Command 'Storage.clearDataForOrigin' @{ origin = $origin; storageTypes = 'all' })
    }
    [void](Send-Command 'Emulation.setDeviceMetricsOverride' @{ width = $width; height = $height; deviceScaleFactor = 1; mobile = $mobile })
    [void](Send-Command 'Emulation.setTouchEmulationEnabled' @{ enabled = $mobile })
    [void](Send-Command 'Emulation.setScriptExecutionDisabled' @{ value = ($s.javascript -eq $false) })

    $script:events.Clear()
    [void](Send-Command 'Page.navigate' @{ url = $url })
    Drain-Events $wait

    $stepOut = @()
    foreach ($step in @($s.steps)) {
      if (-not $step) { continue }
      $stepOut += Invoke-Js $step
      Drain-Events 1200
    }

    $checks = [ordered]@{}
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

    $results += [ordered]@{
      name = $s.name; url = $url; width = $width; mobile = $mobile
      steps = $stepOut; checks = $checks
      requestHosts = $hosts; requestCount = $requests.Count
      consoleErrors = $consoleErrors
    }
    Write-Host ("ok  {0}" -f $s.name)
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
