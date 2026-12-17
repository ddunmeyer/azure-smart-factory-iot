<#
.SYNOPSIS
  End-to-end smoke test for the Smart Factory Messaging app.

.DESCRIPTION
  Sends real test traffic through every path of the app and prints PASS / FAIL:

    1  HTTP normal reading      -> both Event Hub readers see it, no alert
    2  HTTP warm reading (88)   -> WARNING alert -> equipment-alerts queue -> handled
    3  HTTP hot reading (97.5)  -> CRITICAL alert -> handled
    4  Bad requests             -> 400 (no deviceId), 401 (no key)
    5  Device command RESTART   -> 202, handled once
    6  Device command FAIL      -> 3 attempts, then dead-letter queue +1
    7  Duplicate MessageId x2   -> handled once (duplicate detection)
    8  Python -> Event Hubs     -> CRITICAL alert, malformed event skipped,
                                   third reader (cg-python) sees new events
    9  Topic filters            -> maintenance +1, operations +2, analytics +3

  Every test uses device ids that start with a unique tag (smoke-<time>), so the
  checks only look at this run's log lines. Log checks read Application Insights,
  which takes 1-3 minutes to receive logs, so a full run takes about 3-6 minutes.

  Leaves behind on purpose: 1 new dead-lettered FAIL command and 6 new messages in
  the topic subscriptions.

  No keys are printed. The function key is read with az and kept in memory only.

.EXAMPLE
  .\smoke-test.ps1
.EXAMPLE
  .\smoke-test.ps1 -SkipPython        # HTTP tests only (skips 7, 8 and 9)
#>
param(
    [int]$WaitMinutes = 7,
    [switch]$SkipPython
)

# Azure resource names come from azure-resources.ps1 (git-ignored). Copy azure-resources.example.ps1 to start.
$cfg = Join-Path $PSScriptRoot 'azure-resources.ps1'
if (-not (Test-Path $cfg)) { Write-Host "Missing $cfg. Copy azure-resources.example.ps1 to azure-resources.ps1 and fill in your names." -ForegroundColor Red; exit 2 }
. $cfg
$rg   = $ResourceGroup
$app  = $FunctionApp
$sbns = $ServiceBusNamespace
$appi = $AppInsights
$topic = 'equipment-alerts-topic'
$subs  = 'maintenance-sub', 'operations-sub', 'analytics-sub'

$root  = $PSScriptRoot
$pyDir = Join-Path $root 'python'
$py    = Join-Path $pyDir '.venv\Scripts\python.exe'
$tag   = 'smoke-' + (Get-Date).ToUniversalTime().ToString('MMddHHmmss')
$start = (Get-Date).ToUniversalTime().AddSeconds(-30)

$results = New-Object System.Collections.Generic.List[object]
function Add-Result([string]$Id, [string]$Name, [bool]$Pass, [string]$Detail) {
    $results.Add([pscustomobject]@{ Id = $Id; Test = $Name; Result = $(if ($Pass) { 'PASS' } else { 'FAIL' }); Detail = $Detail })
    $color = if ($Pass) { 'Green' } else { 'Red' }
    Write-Host ("  {0,-4} {1,-44} {2}  {3}" -f $Id, $Name, $(if ($Pass) { 'PASS' } else { 'FAIL' }), $Detail) -ForegroundColor $color
}
function Write-Step([string]$Text) { Write-Host "`n== $Text" -ForegroundColor Cyan }

# ---------- helpers ----------
function Invoke-Post([string]$Path, [string]$Body, [switch]$NoKey) {
    $headers = @{}
    if (-not $NoKey) { $headers['x-functions-key'] = $script:key }
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$script:base/$Path" -Headers $headers `
             -ContentType 'application/json' -Body $Body -TimeoutSec 120
        return [pscustomobject]@{ Status = [int]$r.StatusCode; Body = $r.Content }
    }
    catch [System.Net.WebException] {
        $resp = $_.Exception.Response
        if ($resp) { return [pscustomobject]@{ Status = [int]$resp.StatusCode; Body = '' } }
        return [pscustomobject]@{ Status = 0; Body = $_.Exception.Message }
    }
}

function Invoke-Kql([string]$Kql) {
    $bodyFile = Join-Path $env:TEMP "smoke-kql-$tag.json"
    $json = @{ query = $Kql } | ConvertTo-Json -Compress
    [IO.File]::WriteAllText($bodyFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    try {
        $out = az rest --method post --url "https://api.applicationinsights.io/v1/apps/$script:appId/query" `
               --resource 'https://api.applicationinsights.io' --headers 'Content-Type=application/json' `
               --body "@$bodyFile" -o json
        if ($LASTEXITCODE -ne 0 -or -not $out) { return @() }
        $table = ($out | Out-String | ConvertFrom-Json).tables[0]
        $rows = @()
        foreach ($row in $table.rows) {
            $o = [ordered]@{}
            for ($i = 0; $i -lt $table.columns.Count; $i++) { $o[$table.columns[$i].name] = $row[$i] }
            $rows += [pscustomobject]$o
        }
        return $rows
    }
    finally { Remove-Item $bodyFile -ErrorAction SilentlyContinue }
}

function Get-DlqCount {
    [int](az servicebus queue show -g $rg --namespace-name $sbns -n device-commands `
          --query countDetails.deadLetterMessageCount -o tsv)
}
function Get-SubCounts {
    $h = @{}
    foreach ($s in $subs) {
        $h[$s] = [int](az servicebus topic subscription show -g $rg --namespace-name $sbns --topic-name $topic -n $s `
                       --query countDetails.activeMessageCount -o tsv)
    }
    $h
}
function Invoke-Py([string[]]$PyArgs) {
    Push-Location $pyDir
    try { & $py @PyArgs | Out-Host; return $LASTEXITCODE } finally { Pop-Location }
}

# ---------- setup ----------
Write-Host "Smart Factory Messaging smoke test   tag=$tag" -ForegroundColor White
Write-Step 'Setup'
# Flex Consumption apps return their details under "properties"; classic apps at the top level.
$hostName = az functionapp show -g $rg -n $app --query "properties.defaultHostName || defaultHostName" -o tsv
$state    = az functionapp show -g $rg -n $app --query "properties.state || state" -o tsv
$key      = az functionapp keys list -g $rg -n $app --query functionKeys.default -o tsv
$appId    = az resource show -g $rg -n $appi --resource-type microsoft.insights/components --query properties.AppId -o tsv
if (-not $hostName -or -not $key -or -not $appId) {
    Write-Host 'Could not read the app, key or App Insights id. Run "az login" and check that the resource group still exists.' -ForegroundColor Red
    exit 2
}
$base = "https://$hostName/api"
Write-Host "  app $app is $state; logs from App Insights $appi"
if ($state -ne 'Running') { Write-Host '  The app is not running: start it in the Portal first.' -ForegroundColor Red; exit 2 }
if (-not $SkipPython -and -not (Test-Path $py)) {
    Write-Host "  No Python venv at $py - running with -SkipPython." -ForegroundColor Yellow
    $SkipPython = $true
}

$dlqBefore  = Get-DlqCount
$subsBefore = if (-not $SkipPython) { Get-SubCounts } else { $null }

# ---------- send traffic ----------
Write-Step 'Sending test traffic (the first call can take ~20 s while the app wakes up)'
$reading = { param($dev, $temp) @{ deviceId = $dev; temperature = $temp; pressure = 110; vibration = 4.2; rpm = 2700 } | ConvertTo-Json -Compress }

$http = [ordered]@{}
$http['normal'] = Invoke-Post 'telemetry' (& $reading "$tag-normal" 74.2)
$http['warn']   = Invoke-Post 'telemetry' (& $reading "$tag-warn" 88.0)
$http['crit']   = Invoke-Post 'telemetry' (& $reading "$tag-crit" 97.5)
$http['bad']    = Invoke-Post 'telemetry' '{"temperature":70}'
$http['nokey']  = Invoke-Post 'telemetry' (& $reading "$tag-nokey" 70) -NoKey
$http['cmd']    = Invoke-Post 'device-command' (@{ deviceId = "$tag-cmd";  command = 'RESTART' } | ConvertTo-Json -Compress)
$http['fail']   = Invoke-Post 'device-command' (@{ deviceId = "$tag-fail"; command = 'FAIL' }    | ConvertTo-Json -Compress)
foreach ($k in $http.Keys) { Write-Host ("  POST {0,-7} -> HTTP {1}" -f $k, $http[$k].Status) }

$recvOut = $null
if (-not $SkipPython) {
    Write-Host '  Python: duplicate MessageId sent twice'
    $null = Invoke-Py @('sb_send.py', '--queue', 'device-commands', '--device', "$tag-dup", '--message-id', "$tag-dup", '--command', 'RESTART')
    $null = Invoke-Py @('sb_send.py', '--queue', 'device-commands', '--device', "$tag-dup", '--message-id', "$tag-dup", '--command', 'RESTART')

    Write-Host '  Python: hot reading + malformed event straight into Event Hubs'
    $null = Invoke-Py @('eh_send.py', '--device', "$tag-py", '--temp', '99')
    $null = Invoke-Py @('eh_send.py', '--bad')

    Write-Host '  Python: third reader (cg-python) listens for 30 s while one more event is sent'
    $recvOut = Join-Path $env:TEMP "smoke-recv-$tag.txt"
    $recv = Start-Process -FilePath $py -ArgumentList 'eh_receive.py', '--latest', '--seconds', '30' `
            -WorkingDirectory $pyDir -RedirectStandardOutput $recvOut -NoNewWindow -PassThru
    Start-Sleep -Seconds 12
    $null = Invoke-Py @('eh_send.py', '--device', "$tag-recv", '--temp', '70')

    Write-Host '  Python: one INFO, one WARNING, one CRITICAL alert onto the topic'
    foreach ($sev in 'INFO', 'WARNING', 'CRITICAL') {
        $null = Invoke-Py @('sb_send.py', '--topic', $topic, '--device', "$tag-topic", '--severity', $sev)
    }
    $null = $recv.WaitForExit(60000)
}

# ---------- immediate checks ----------
Write-Step 'Results'
Add-Result '1a' 'Normal reading accepted (202)'          ($http['normal'].Status -eq 202) "HTTP $($http['normal'].Status)"
Add-Result '4a' 'Reading without deviceId rejected (400)' ($http['bad'].Status -eq 400)    "HTTP $($http['bad'].Status)"
Add-Result '4b' 'Request without key rejected (401)'      ($http['nokey'].Status -eq 401)  "HTTP $($http['nokey'].Status)"
Add-Result '5a' 'RESTART command accepted (202)'          ($http['cmd'].Status -eq 202)    "HTTP $($http['cmd'].Status)"

if (-not $SkipPython) {
    $recvText = if (Test-Path $recvOut) { Get-Content $recvOut -Raw } else { '' }
    Add-Result '8c' 'Python reader (cg-python) saw new event' ($recvText -match [regex]::Escape("$tag-recv")) `
        $(if ($recvText -match 'Done\. (\d+) event') { "$($Matches[1]) event(s) read" } else { 'no output' })
    Remove-Item $recvOut -ErrorAction SilentlyContinue

    # Topic counts update within seconds; poll briefly.
    $deadline = (Get-Date).AddSeconds(60)
    do {
        $subsAfter = Get-SubCounts
        $d = @{}; foreach ($s in $subs) { $d[$s] = $subsAfter[$s] - $subsBefore[$s] }
        $ok = ($d['maintenance-sub'] -eq 1 -and $d['operations-sub'] -eq 2 -and $d['analytics-sub'] -eq 3)
        if (-not $ok) { Start-Sleep -Seconds 5 }
    } until ($ok -or (Get-Date) -gt $deadline)
    Add-Result '9' 'Topic filters (+1 / +2 / +3)' $ok `
        ("maintenance +{0}, operations +{1}, analytics +{2}" -f $d['maintenance-sub'], $d['operations-sub'], $d['analytics-sub'])
}

# ---------- log checks (App Insights) ----------
# Each check: id, name, scriptblock over $t (this run's trace lines) returning @(pass, detail)
function Count-Lines($t, [string[]]$Parts) {
    @($t | Where-Object { $m = $_.message; -not ($Parts | Where-Object { $m.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -lt 0 }) }).Count
}
$checks = @(
    @{ Id = '1b'; Name = 'Logger reader (cg-logger) got the reading';   Test = { param($t) $n = Count-Lines $t '[Telemetry] seq=', "$tag-normal"; @(($n -ge 1), "$n line(s)") } }
    @{ Id = '1c'; Name = 'Analytics reader: NORMAL, no alert';          Test = { param($t) $n = Count-Lines $t '[Alerts] NORMAL', "$tag-normal"; $a = Count-Lines $t '-> equipment-alerts', "$tag-normal"; @(($n -ge 1 -and $a -eq 0), "normal=$n alerts=$a") } }
    @{ Id = '2';  Name = 'Warm reading -> WARNING alert handled';       Test = { param($t) $a = Count-Lines $t 'ALERT WARNING', "$tag-warn"; $h = Count-Lines $t 'WARNING EQUIPMENT ALERT', "device=$tag-warn"; @(($a -ge 1 -and $h -ge 1), "raised=$a handled=$h") } }
    @{ Id = '3';  Name = 'Hot reading -> CRITICAL alert handled';       Test = { param($t) $a = Count-Lines $t 'ALERT CRITICAL', "$tag-crit"; $h = Count-Lines $t 'CRITICAL EQUIPMENT ALERT', "device=$tag-crit"; @(($a -ge 1 -and $h -ge 1), "raised=$a handled=$h") } }
    @{ Id = '5b'; Name = 'RESTART command handled once';                Test = { param($t) $n = Count-Lines $t 'Restarting device', "$tag-cmd"; @(($n -eq 1), "$n time(s)") } }
    @{ Id = '6a'; Name = 'FAIL command tried 3 times';                  Test = { param($t) $n = Count-Lines $t 'did not respond (attempt', "$tag-fail"; @(($n -eq 3), "$n attempt(s)") } }
)
if (-not $SkipPython) {
    $checks += @(
        @{ Id = '7';  Name = 'Duplicate MessageId handled only once';   Test = { param($t) $n = Count-Lines $t '[Commands] Received', "$tag-dup"; @(($n -eq 1), "$n time(s) for 2 sends") } }
        @{ Id = '8a'; Name = 'Python hot reading -> CRITICAL alert';    Test = { param($t) $n = Count-Lines $t 'CRITICAL EQUIPMENT ALERT', "device=$tag-py"; @(($n -ge 1), "handled=$n") } }
        @{ Id = '8b'; Name = 'Malformed event skipped, not crashed';    Test = { param($t) $n = Count-Lines $t 'Skipping malformed event'; @(($n -ge 1), "$n skipped") } }
    )
}

Write-Host "`n  Waiting for logs to reach Application Insights (up to $WaitMinutes min)..." -ForegroundColor DarkGray
$kqlStart = $start.ToString('o')
$kql = "traces | where timestamp > datetime($kqlStart) | where message contains '$tag' or message contains 'Skipping malformed event' | project message"
$deadline = (Get-Date).AddMinutes($WaitMinutes)
$extraWait = $null
do {
    Start-Sleep -Seconds 20
    $t = @(Invoke-Kql $kql)
    $pending = @($checks | Where-Object { -not (& $_.Test $t)[0] })
    Write-Host ("  {0:HH:mm:ss}  {1} log line(s), {2} of {3} log checks passing" -f (Get-Date), $t.Count, ($checks.Count - $pending.Count), $checks.Count) -ForegroundColor DarkGray
    # Once everything passes, wait one more round so late duplicates or extra retries would show up.
    if ($pending.Count -eq 0 -and -not $extraWait) { $extraWait = (Get-Date).AddSeconds(40) }
} until (($extraWait -and (Get-Date) -gt $extraWait) -or (Get-Date) -gt $deadline)

foreach ($c in $checks) {
    $r = & $c.Test $t
    Add-Result $c.Id $c.Name ([bool]$r[0]) $r[1]
}

# Dead-letter count updates with a short delay.
$deadline = (Get-Date).AddSeconds(60)
do { $dlqAfter = Get-DlqCount; if ($dlqAfter - $dlqBefore -lt 1) { Start-Sleep -Seconds 5 } }
until (($dlqAfter - $dlqBefore) -ge 1 -or (Get-Date) -gt $deadline)
Add-Result '6b' 'FAIL command moved to dead-letter queue' (($dlqAfter - $dlqBefore) -eq 1) "DLQ $dlqBefore -> $dlqAfter"

# Errors since the start: the only exceptions should be the FAIL test's "did not respond".
# (Uses the exceptions table, not requests: in this isolated-worker app some Service Bus
#  triggered runs never get a row in "requests", so a failure count there under-reports.)
$errs = @(Invoke-Kql "exceptions | where timestamp > datetime($kqlStart) | summarize n=count() by msg=tostring(outerMessage)")
$unexpected = @($errs | Where-Object { $_.msg -notlike "*$tag-fail did not respond*" })
$expected   = ($errs | Where-Object { $_.msg -like "*$tag-fail did not respond*" } | Measure-Object -Property n -Sum).Sum
Add-Result '10' 'No unexpected errors' ($unexpected.Count -eq 0) `
    $(if ($unexpected.Count) { 'unexpected: ' + (($unexpected | ForEach-Object { "$($_.msg) x$($_.n)" }) -join '; ') } else { "only the FAIL test's errors ($([int]$expected) exception rows)" })

# ---------- summary ----------
$passed = @($results | Where-Object Result -eq 'PASS').Count
$color = if ($passed -eq $results.Count) { 'Green' } else { 'Red' }
Write-Host ("`n{0} of {1} checks passed   (tag {2})" -f $passed, $results.Count, $tag) -ForegroundColor $color
if ($passed -ne $results.Count) {
    Write-Host "To look closer, run this in App Insights > Logs:" -ForegroundColor Yellow
    Write-Host "  traces | where message contains '$tag' | order by timestamp asc" -ForegroundColor Yellow
}
exit $(if ($passed -eq $results.Count) { 0 } else { 1 })
