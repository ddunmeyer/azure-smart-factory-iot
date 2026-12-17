<#
.SYNOPSIS
  Live demo: pump-102 heats up until Azure raises a WARNING alert. Built for a screen grab.

.DESCRIPTION
  Sends real readings for 3 devices to the deployed app (POST /api/telemetry) and draws
  a live dashboard. pump-102 climbs past the 85 °C limit; AnalyzeTelemetry turns that
  reading into a WARNING on the equipment-alerts queue and ProcessEquipmentAlert handles
  it. The script then reads the three log lines back from Application Insights and shows
  the real cloud timeline with the end-to-end time.

  Best look: Windows Terminal, maximized, dark theme, font size 14+.
  Takes about 2-4 minutes (most of it waiting for Application Insights to receive logs).

.EXAMPLE
  .\demo-warning.ps1
  It also opens Function App > Log stream in your browser and waits 15 s so the stream
  can connect; the app's own log lines then scroll there live while the dashboard runs.
  Use -NoLogStream to skip that.

.EXAMPLE
  .\demo-warning.ps1 -PeakTemp 91.7      # any value from 85 to 94.9 gives a WARNING
#>
param(
    [double]$PeakTemp = 88.4,
    [int]$WaitMinutes = 8,
    [int]$StartDelay = 15,
    [switch]$NoLogStream,
    [switch]$NoConfirm
)

# Azure resource names come from azure-resources.ps1 (git-ignored). Copy azure-resources.example.ps1 to start.
$cfg = Join-Path $PSScriptRoot 'azure-resources.ps1'
if (-not (Test-Path $cfg)) { Write-Host "Missing $cfg. Copy azure-resources.example.ps1 to azure-resources.ps1 and fill in your names." -ForegroundColor Red; exit 2 }
. $cfg
$rg = $ResourceGroup; $app = $FunctionApp; $appi = $AppInsights
$Limit = 85.0; $Crit = 95.0
if ($PeakTemp -lt $Limit -or $PeakTemp -ge $Crit) { Write-Host "PeakTemp must be from $Limit to just under $Crit for a WARNING." -ForegroundColor Red; exit 2 }

# ---------- characters ----------
$cFull = [char]0x2588; $cLight = [char]0x2591; $cBar = [char]0x2502; $cH = [char]0x2500; $cDH = [char]0x2550
$cTL = [char]0x2554; $cTR = [char]0x2557; $cBL = [char]0x255A; $cBR = [char]0x255D; $cV = [char]0x2551
$cDot = [char]0x25CF; $cUp = [char]0x25B2; $cArrow = [char]0x2192; $cDeg = [char]0x00B0; $cCheck = [char]0x2714
$spark = @([char]0x2581, [char]0x2582, [char]0x2583, [char]0x2584, [char]0x2585, [char]0x2586, [char]0x2587, [char]0x2588)
$spin  = @([char]0x280B, [char]0x2819, [char]0x2839, [char]0x2838, [char]0x283C, [char]0x2834, [char]0x2826, [char]0x2827, [char]0x2807, [char]0x280F)

# ---------- the story: pump-102 climbs, the others stay calm ----------
$plan = [ordered]@{
    'pump-101'  = @(71.8, 72.3, 71.9, 72.6, 72.4)
    'pump-102'  = @(77.2, 79.8, 82.1, 84.6, $PeakTemp)
    'motor-500' = @(69.4, 70.2, 69.8, 70.5, 70.1)
}
$rounds = 5
$state = @{}; foreach ($d in $plan.Keys) { $state[$d] = [pscustomobject]@{ Temp = $null; History = @() } }
$sent = 0; $alerts = 0

# ---------- helpers ----------
function Clear-Screen { try { Clear-Host } catch { } }
function W([string]$Text, [string]$Fg = 'Gray', [string]$Bg = '') {
    if ($Bg) { Write-Host $Text -NoNewline -ForegroundColor $Fg -BackgroundColor $Bg } else { Write-Host $Text -NoNewline -ForegroundColor $Fg }
}
function NL { Write-Host '' }

function Write-Gauge([double]$t) {
    $w = 40; $min = 60.0; $max = 100.0
    $fill = [int][math]::Round(($t - $min) / ($max - $min) * $w); $fill = [math]::Max(0, [math]::Min($w, $fill))
    $th = [int][math]::Round(($Limit - $min) / ($max - $min) * $w)
    $warmFrom = [int][math]::Round((80 - $min) / ($max - $min) * $w)
    for ($i = 0; $i -lt $w; $i++) {
        if ($i -eq $th) { W $cBar 'White'; continue }
        if ($i -lt $fill) {
            $col = if ($i -ge $th) { 'Red' } elseif ($i -ge $warmFrom) { 'Yellow' } else { 'Green' }
            W $cFull $col
        } else { W $cLight 'DarkGray' }
    }
}

function Write-Spark($hist) {
    foreach ($v in $hist) {
        $idx = [int][math]::Floor(($v - 65) / (95 - 65) * 7); $idx = [math]::Max(0, [math]::Min(7, $idx))
        $col = if ($v -ge $Limit) { 'Red' } elseif ($v -ge 80) { 'Yellow' } else { 'Cyan' }
        W $spark[$idx] $col
    }
    W (' ' * (6 - $hist.Count))
}

function Write-Header {
    NL
    W '  '; W ' SMART FACTORY ' 'White' 'DarkCyan'; W ' '; W " $cDot LIVE " 'White' 'DarkRed'
    W "   Azure Event Hubs $cArrow Functions $cArrow Service Bus" 'DarkCyan'; NL
    W ('  ' + ([string]$cH * 86)) 'DarkGray'; NL
}

function Write-Dashboard {
    Write-Header
    W ("  DEVICE       TEMP       TREND   60$cDeg" + (' ' * 15) + "LIMIT 85$cDeg" + (' ' * 9) + "100$cDeg" + '   STATUS') 'DarkGray'; NL
    foreach ($d in $plan.Keys) {
        $s = $state[$d]
        W ('  {0,-11}' -f $d) 'White'
        if ($null -eq $s.Temp) { W '   --.-     ' 'DarkGray'; W '      '; W '  '; Write-Gauge 60; W '   waiting' 'DarkGray'; NL; continue }
        $tc = if ($s.Temp -ge $Limit) { 'Red' } elseif ($s.Temp -ge 80) { 'Yellow' } else { 'Green' }
        W ('  {0,5:N1} ' -f $s.Temp) $tc; W "$cDeg" $tc; W 'C   ' $tc
        Write-Spark $s.History; W '  '
        Write-Gauge $s.Temp; W '   '
        if ($s.Temp -ge $Limit) { W " $cUp WARNING " 'Black' 'Yellow' } elseif ($s.Temp -ge 80) { W 'warm' 'Yellow' } else { W "$cCheck OK" 'Green' }
        NL
    }
    NL
    W '  readings sent ' 'DarkGray'; W ("$script:sent") 'White'; W '    alerts ' 'DarkGray'; W ("$script:alerts") $(if ($script:alerts) { 'Yellow' } else { 'White' })
    W '    region ' 'DarkGray'; W 'Central US' 'White'; W '    app ' 'DarkGray'; W $app 'White'; NL
}

function Write-AlertBox([string]$Bg = 'DarkYellow') {
    $msg = "  $cUp  WARNING   pump-102 is running hot: {0:N1} $($cDeg)C   (limit {1:N0} $($cDeg)C)  " -f $PeakTemp, $Limit
    $inner = 70
    $msg = $msg.PadRight($inner)
    NL
    W '  '; W ([string]$cTL + ([string]$cDH * $inner) + [string]$cTR) 'Yellow'; NL
    W '  '; W $cV 'Yellow'; W $msg 'Black' $Bg; W $cV 'Yellow'; NL
    W '  '; W ([string]$cBL + ([string]$cDH * $inner) + [string]$cBR) 'Yellow'; NL
}

function Invoke-Post([string]$Body) {
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$script:base/telemetry" -Headers @{ 'x-functions-key' = $script:key } `
             -ContentType 'application/json' -Body $Body -TimeoutSec 120
        return [int]$r.StatusCode
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode } else { return 0 }
    }
}

function Invoke-Kql([string]$Kql) {
    $bodyFile = Join-Path $env:TEMP ("demo-kql-{0}.json" -f $PID)
    [IO.File]::WriteAllText($bodyFile, (@{ query = $Kql } | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
    try {
        $out = az rest --method post --url "https://api.applicationinsights.io/v1/apps/$script:appId/query" `
               --resource 'https://api.applicationinsights.io' --headers 'Content-Type=application/json' --body "@$bodyFile" -o json 2> $script:azErr
        $script:lastQuery = "exit=$LASTEXITCODE lines=$(@($out).Count) err=" + ((Get-Content $script:azErr -Raw -ErrorAction SilentlyContinue) -replace '\s+',' ')
        if ($LASTEXITCODE -ne 0 -or -not $out) { return @() }
        $table = ($out | Out-String | ConvertFrom-Json).tables[0]
        $rows = @()
        foreach ($row in $table.rows) {
            $o = [ordered]@{}; for ($i = 0; $i -lt $table.columns.Count; $i++) { $o[$table.columns[$i].name] = $row[$i] }
            $rows += [pscustomobject]$o
        }
        return $rows
    } finally { Remove-Item $bodyFile -ErrorAction SilentlyContinue }
}

# ---------- connect ----------
Clear-Screen; Write-Header
W '  Connecting to Azure...' 'DarkGray'; NL
$hostName = az functionapp show -g $rg -n $app --query "properties.defaultHostName || defaultHostName" -o tsv
$key      = az functionapp keys list -g $rg -n $app --query functionKeys.default -o tsv
$appId    = az resource show -g $rg -n $appi --resource-type microsoft.insights/components --query properties.AppId -o tsv
if (-not $hostName -or -not $key -or -not $appId) { Write-Host '  Could not reach the app. Run "az login" and check the resource group exists.' -ForegroundColor Red; exit 2 }
$base = "https://$hostName/api"
if (-not $NoLogStream) {
    # Function App > Log stream in the Portal shows the app's log lines live, within seconds.
    # The tenant id in the link matters: with a bare "#@/" the Portal can hang on its sign-in page.
    $sub = az account show --query id -o tsv
    $tenant = az account show --query tenantId -o tsv
    Start-Process "https://portal.azure.com/#@$tenant/resource/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.Web/sites/$app/logStream"
    W '  Opened Function App > Log stream in your browser. Put it beside this window.' 'DarkGray'; NL
}
W '  Waking up the Function App (first call can take ~20 s)...' 'DarkGray'; NL
$warm = Invoke-Post (@{ deviceId = 'motor-500'; temperature = 69.9; pressure = 104; vibration = 2.4; rpm = 2450 } | ConvertTo-Json -Compress)
if ($warm -ne 202) { Write-Host "  The app answered HTTP $warm instead of 202." -ForegroundColor Red; exit 1 }
$sent++
if (-not $NoLogStream -and $StartDelay -gt 0) {
    # Give the Log stream time to connect before the readings start.
    W '  Log stream connecting. Starting in ' 'DarkGray'
    for ($c = $StartDelay; $c -ge 1; $c--) { W "$c " 'White'; Start-Sleep -Seconds 1 }
    NL
}
$start = (Get-Date).ToUniversalTime().AddSeconds(-5)

# ---------- stream the readings ----------
$peakSentAt = $null
for ($r = 0; $r -lt $rounds; $r++) {
    foreach ($d in $plan.Keys) {
        $t = $plan[$d][$r]
        $body = @{ deviceId = $d; temperature = $t; pressure = [math]::Round(100 + $t / 5, 1); vibration = [math]::Round(2 + ($t - 70) / 6, 1); rpm = [int](2300 + $t * 6) } | ConvertTo-Json -Compress
        $code = Invoke-Post $body
        if ($code -ne 202) { Write-Host "  HTTP $code for $d" -ForegroundColor Red; exit 1 }
        $sent++
        $state[$d].Temp = $t; $state[$d].History += $t
        if ($d -eq 'pump-102' -and $t -ge $Limit) { $peakSentAt = Get-Date; $alerts = 1 }
    }
    Clear-Screen; Write-Dashboard
    if ($r -lt $rounds - 1) { Start-Sleep -Milliseconds 1100 }
}

# Threshold crossed: flash the alert box a few times.
foreach ($bg in 'DarkYellow', 'Yellow', 'DarkYellow', 'Yellow', 'DarkYellow') {
    Clear-Screen; Write-Dashboard; Write-AlertBox $bg; Start-Sleep -Milliseconds 260
}

if ($NoConfirm) { NL; exit 0 }

# ---------- confirm in Azure ----------
$kql = @"
traces
| where timestamp > datetime($($start.ToString('o')))
| where message contains 'pump-102'
| where message contains 'Ingested reading from pump-102' or message contains 'ALERT WARNING pump-102' or message contains 'WARNING EQUIPMENT ALERT'
| project timestamp, message
| order by timestamp asc
"@
$tempText = $PeakTemp.ToString([Globalization.CultureInfo]::InvariantCulture)
$deadline = (Get-Date).AddMinutes($WaitMinutes)
$ingest = $null; $raised = $null; $handled = $null; $alertId = $null; $i = 0; $nextQuery = Get-Date
$azErr = Join-Path $env:TEMP ("demo-az-{0}.txt" -f $PID); $logFile = Join-Path $env:TEMP 'demo-warning.log'
"--- $(Get-Date -Format o) start=$($start.ToString('o')) temp=$tempText" | Add-Content $logFile
NL
W '  Confirming in Azure Application Insights ' 'Cyan'
while ((Get-Date) -lt $deadline -and -not $handled) {
    if ((Get-Date) -ge $nextQuery) {
        $rows = @(Invoke-Kql $kql)
        $ingest = $rows | Where-Object { $_.message -like "*Ingested reading from pump-102: temp=$tempText*" } | Select-Object -First 1
        $raised = $rows | Where-Object { $_.message -like "*ALERT WARNING pump-102 temp=$tempText*" } | Select-Object -First 1
        if ($raised -and $raised.message -match '(ALT-[0-9A-F]{8})') {
            $alertId = $Matches[1]
            $handled = $rows | Where-Object { $_.message -like "*WARNING EQUIPMENT ALERT $alertId*" } | Select-Object -First 1
        }
        $nextQuery = (Get-Date).AddSeconds(15)
        "$(Get-Date -Format HH:mm:ss) rows=$($rows.Count) ingest=$([bool]$ingest) raised=$([bool]$raised) handled=$([bool]$handled) $script:lastQuery" | Add-Content $logFile
    }
    if ($i % 25 -eq 0) { W ([string]$cDot + ' ') 'DarkCyan' }
    $i++; Start-Sleep -Milliseconds 120
}
Remove-Item $azErr -ErrorAction SilentlyContinue

# ---------- final frame (the screen grab) ----------
Clear-Screen; Write-Dashboard; Write-AlertBox 'DarkYellow'
NL
if (-not $handled) {
    W '  Not confirmed yet: Application Insights can take a few minutes. Check Function App > Log stream.' 'Yellow'; NL
    W "  Query log: $logFile" 'DarkGray'; NL; NL; exit 1
}
function Local($ts) { if ($ts -is [DateTime]) { return ([DateTimeOffset]$ts.ToUniversalTime()).ToLocalTime() }; ([DateTimeOffset]::Parse([string]$ts, [Globalization.CultureInfo]::InvariantCulture)).ToLocalTime() }
$t0 = Local $ingest.timestamp; $t1 = Local $raised.timestamp; $t2 = Local $handled.timestamp
W '  CONFIRMED IN AZURE' 'Cyan'; W '   real log lines from Application Insights' 'DarkGray'; NL
W ('  ' + ([string]$cH * 86)) 'DarkGray'; NL
$steps = @(
    @{ T = $t0; Fn = 'IngestTelemetry';       What = "reading {0:N1} $($cDeg)C accepted $cArrow Event Hubs (iot-telemetry)" -f $PeakTemp; C = 'Cyan' }
    @{ T = $t1; Fn = 'AnalyzeTelemetry';      What = "over the limit: WARNING $alertId $cArrow Service Bus queue"; C = 'Yellow' }
    @{ T = $t2; Fn = 'ProcessEquipmentAlert'; What = "alert handled $cArrow maintenance ticket"; C = 'Green' }
)
foreach ($s in $steps) {
    W ('  {0:HH:mm:ss.fff}  ' -f $s.T) 'DarkGray'; W "$cDot " $s.C; W ('{0,-23}' -f $s.Fn) 'White'; W $s.What $s.C; NL
}
W ('  ' + ([string]$cH * 86)) 'DarkGray'; NL
$ms = [int]($t2 - $t0).TotalMilliseconds
W '  sensor reading ' 'Gray'; W $cArrow 'DarkGray'; W ' alert handled in ' 'Gray'; W (' {0:N2} s ' -f ($ms / 1000.0)) 'Black' 'Green'
W '    serverless, event-driven, no servers to manage' 'DarkGray'; NL
NL
W '  .NET 10 Azure Functions  |  Azure Event Hubs  |  Azure Service Bus  |  Application Insights' 'DarkCyan'; NL
NL
