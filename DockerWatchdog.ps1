#Requires -Version 5.1
<#
.SYNOPSIS
    Watchdog para Docker Desktop + WSL2 en un servidor doméstico Windows.

.DESCRIPTION
    Detecta cuando el engine de Docker deja de responder (aunque la UI siga mostrando
    los contenedores en verde), captura un paquete forense ANTES de actuar y remedia
    de forma escalonada:

        Nivel 0  Reinicia un contenedor concreto (engine sano, contenedor caído/unhealthy)
        Nivel 1  Reinicia Docker Desktop (la VM de WSL responde)
        Nivel 2  wsl --shutdown + arranque de Docker Desktop (VM no responde o nivel 1 no bastó)
        Nivel 3  Reinicio de Windows (con tope diario y protección anti-bucle)

    Mientras todo está sano, muestrea métricas cada N minutos (host, VM, docker stats)
    para tener la tendencia previa a cada falla, y lanza alertas tempranas por presión
    de memoria / IO dentro de la VM.

.PARAMETER Once
    Ejecuta un solo ciclo y sale (para pruebas).
.PARAMETER DryRun
    No ejecuta acciones; solo registra lo que haría. Usa un archivo de estado separado.
.PARAMETER CollectDiagnostics
    Captura un paquete forense ahora mismo y sale. Úsalo cuando veas el problema en vivo.
.PARAMETER Report
    Resume incidentes, acciones y consumo por contenedor de los últimos -ReportDays días.

.EXAMPLE
    .\DockerWatchdog.ps1 -Once -DryRun
.EXAMPLE
    .\DockerWatchdog.ps1 -CollectDiagnostics
.EXAMPLE
    .\DockerWatchdog.ps1 -Report -ReportDays 14
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$Once,
    [switch]$DryRun,
    [switch]$CollectDiagnostics,
    [switch]$Report,
    [int]$ReportDays = 7
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
$env:WSL_UTF8          = '1'   # wsl.exe emite UTF-8 en vez de UTF-16LE
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

# =============================================================================
#  Configuración
# =============================================================================
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'watchdog.config.psd1' }

$Cfg = @{
    CheckIntervalSec = 60; FailuresBeforeAction = 3; CommandTimeoutSec = 25; VmExecTimeoutSec = 40
    RecoveryWaitSec = 300; EscalationWindowMin = 30; MinMinutesBetweenActions = 10; StartupGraceSec = 180
    ExpectedContainers = @(); ContainerFailuresBeforeRestart = 3; ContainerRestartCooldownMin = 15
    HttpChecks = @(); HttpFailuresBeforeAction = 3
    MetricsIntervalMin = 5; WarnVmMemAvailPct = 5; WarnPsiMemFull60 = 10; WarnPsiIoFull60 = 25
    WarnHostAvailPct = 10; PreIncidentSnapshotMin = 120
    AllowReboot = $false; MaxRebootsPer24h = 2; MinUptimeBeforeRebootMin = 30; RebootDelaySec = 120
    DockerDesktopExe = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'
    DataRoot = 'C:\ProgramData\DockerWatchdog'; WslDistro = 'docker-desktop'
    VmProcessNames = @('vmmemWSL'); EventLookbackHours = 3
    LogRetentionDays = 30; IncidentRetentionDays = 90
    DiscordWebhookUrl = ''; NtfyUrl = ''; AlertThrottleMin = 30
    DryRun = $false
}
if (Test-Path -LiteralPath $ConfigPath) {
    $userCfg = Import-PowerShellDataFile -LiteralPath $ConfigPath
    foreach ($k in $userCfg.Keys) { $Cfg[$k] = $userCfg[$k] }
}
if ($DryRun) { $Cfg.DryRun = $true }

$Paths = @{
    Root      = $Cfg.DataRoot
    Logs      = Join-Path $Cfg.DataRoot 'logs'
    Incidents = Join-Path $Cfg.DataRoot 'incidents'
    Metrics   = Join-Path $Cfg.DataRoot 'metrics'
    State     = Join-Path $Cfg.DataRoot ($(if ($Cfg.DryRun) { 'state.dryrun.json' } else { 'state.json' }))
    Pause     = Join-Path $Cfg.DataRoot 'PAUSE'
}
foreach ($d in 'Root', 'Logs', 'Incidents', 'Metrics') {
    if (-not (Test-Path -LiteralPath $Paths[$d])) { New-Item -ItemType Directory -Path $Paths[$d] -Force | Out-Null }
}

$WslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
$DockerCli = $null
$dc = Get-Command docker.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($dc) { $DockerCli = $dc.Path }
else {
    $cand = Join-Path (Split-Path $Cfg.DockerDesktopExe -Parent) 'resources\bin\docker.exe'
    if (Test-Path -LiteralPath $cand) { $DockerCli = $cand }
}
$LogicalCores = [int](Get-CimInstance Win32_ComputerSystem).NumberOfLogicalProcessors
if ($LogicalCores -lt 1) { $LogicalCores = 1 }

# Estado en memoria (no persistente)
$script:EngineFailures    = 0
$script:ContainerFailures = @{}
$script:HttpFailures      = @{}
$script:LastAlert         = @{}
$script:NextMetrics       = Get-Date
$script:LastPreSnapshot   = [datetime]::MinValue
$script:LastHousekeeping  = [datetime]::MinValue

# =============================================================================
#  Utilidades
# =============================================================================
function Write-Log {
    param([Parameter(Mandatory)][string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1,-6}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    $file = Join-Path $Paths.Logs ('watchdog-{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    try { Add-Content -LiteralPath $file -Value $line -Encoding UTF8 } catch {}
    Write-Host $line
}

function Test-IsElevated {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-Date {
    param($Value)
    if ($Value -is [datetime]) { return $Value }
    return [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind)
}

function Invoke-External {
    <# Ejecuta un proceso con timeout duro. Si se cuelga, mata el árbol completo. #>
    param([Parameter(Mandatory)][string]$FilePath, [string]$Arguments = '', [int]$TimeoutSec = 25)
    $res = [pscustomobject]@{ Ok = $false; ExitCode = $null; StdOut = ''; StdErr = ''; TimedOut = $false; DurationMs = 0 }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $FilePath
    $psi.Arguments              = $Arguments
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.CreateNoWindow         = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
    $p  = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try { [void]$p.Start() }
    catch { $res.StdErr = $_.Exception.Message; return $res }
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutSec * 1000)) {
        $res.TimedOut = $true
        & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
        [void]$p.WaitForExit(5000)
    }
    $sw.Stop()
    $res.DurationMs = $sw.ElapsedMilliseconds
    if ($outTask.Wait(3000)) { $res.StdOut = $outTask.Result }
    if ($errTask.Wait(3000)) { $res.StdErr = $errTask.Result }
    if (-not $res.TimedOut) {
        try { $res.ExitCode = $p.ExitCode } catch {}
        $res.Ok = ($res.ExitCode -eq 0)
    }
    $p.Dispose()
    return $res
}

function Get-FirstLine {
    param([string]$Text)
    if (-not $Text) { return '' }
    $x = ($Text -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 1
    if ($null -eq $x) { return '' }
    return [string]$x
}

function ConvertTo-Inv {
    <# Números a texto con punto decimal: el locale de Costa Rica usa coma y rompería los CSV. #>
    param($Value)
    if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal]) {
        return $Value.ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    return $Value
}

function ConvertFrom-Inv {
    param([string]$Text)
    $v = 0.0
    if ([double]::TryParse(($Text -replace ',', '.'), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$v)) { return $v }
    return $null
}

function Send-Alert {
    param([string]$Title, [string]$Message, [string]$Key = $Title)
    $now = Get-Date
    if ($script:LastAlert.ContainsKey($Key) -and ($now - $script:LastAlert[$Key]).TotalMinutes -lt $Cfg.AlertThrottleMin) { return }
    $script:LastAlert[$Key] = $now
    $hostName = $env:COMPUTERNAME
    if ($Cfg.DiscordWebhookUrl) {
        try {
            $json  = @{ content = "**[$hostName] $Title**`n$Message" } | ConvertTo-Json -Compress
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
            Invoke-RestMethod -Method Post -Uri $Cfg.DiscordWebhookUrl -Body $bytes `
                -ContentType 'application/json; charset=utf-8' -TimeoutSec 10 | Out-Null
        } catch { Write-Log "Fallo enviando alerta a Discord: $($_.Exception.Message)" 'WARN' }
    }
    if ($Cfg.NtfyUrl) {
        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes("$Title`n$Message")
            Invoke-RestMethod -Method Post -Uri $Cfg.NtfyUrl -Body $bytes -Headers @{ Title = "DockerWatchdog $hostName" } `
                -ContentType 'text/plain; charset=utf-8' -TimeoutSec 10 | Out-Null
        } catch { Write-Log "Fallo enviando alerta a ntfy: $($_.Exception.Message)" 'WARN' }
    }
}

# =============================================================================
#  Estado persistente (historial de acciones para escalar)
# =============================================================================
function Get-State {
    $s = $null
    if (Test-Path -LiteralPath $Paths.State) {
        try { $s = Get-Content -LiteralPath $Paths.State -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $s = $null }
    }
    $actions  = @()
    $restarts = @()
    if ($s) {
        if ($s.PSObject.Properties['Actions'])           { $actions  = @($s.Actions  | Where-Object { $_ }) }
        if ($s.PSObject.Properties['ContainerRestarts']) { $restarts = @($s.ContainerRestarts | Where-Object { $_ }) }
    }
    return [pscustomobject]@{ Actions = $actions; ContainerRestarts = $restarts }
}

function Save-State {
    param($State)
    $cut = (Get-Date).AddDays(-7)
    $State.Actions           = @($State.Actions           | Where-Object { (ConvertTo-Date $_.Time) -ge $cut })
    $State.ContainerRestarts = @($State.ContainerRestarts | Where-Object { (ConvertTo-Date $_.Time) -ge $cut })
    $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Paths.State -Encoding UTF8
}

function Add-ActionRecord {
    param([int]$Level, [string]$Name, [string]$Result, [string]$Incident)
    $st = Get-State
    $st.Actions = @($st.Actions) + [pscustomobject]@{
        Time = (Get-Date).ToString('o'); Level = $Level; Name = $Name; Result = $Result; Incident = $Incident
    }
    Save-State $st
}

# =============================================================================
#  Chequeos
# =============================================================================
function Test-DockerEngine {
    $desktopRunning = [bool](Get-Process -Name 'Docker Desktop' -ErrorAction SilentlyContinue)
    if (-not $DockerCli) {
        return [pscustomobject]@{ Ok = $false; TimedOut = $false; DesktopRunning = $desktopRunning; Detail = 'docker.exe no encontrado' }
    }
    $r = Invoke-External -FilePath $DockerCli -Arguments 'info --format "{{.ServerVersion}}"' -TimeoutSec $Cfg.CommandTimeoutSec
    $ver = (Get-FirstLine $r.StdOut).Trim()
    if ($r.TimedOut) { $detail = "timeout de docker info tras $($Cfg.CommandTimeoutSec)s" }
    elseif (-not $r.Ok) { $detail = 'error: ' + (Get-FirstLine $r.StdErr) }
    elseif (-not $ver) { $detail = 'docker info sin versión de servidor' }
    else { $detail = "engine $ver ($($r.DurationMs) ms)" }
    return [pscustomobject]@{
        Ok = ($r.Ok -and [bool]$ver); TimedOut = $r.TimedOut; DesktopRunning = $desktopRunning
        Detail = $detail; DurationMs = $r.DurationMs
    }
}

function Test-Wsl {
    <# ¿El servicio de WSL responde y la VM ejecuta comandos? #>
    $list = Invoke-External -FilePath $WslExe -Arguments '--list --verbose' -TimeoutSec $Cfg.CommandTimeoutSec
    if (-not $list.Ok) {
        $why = $(if ($list.TimedOut) { 'wsl --list colgado' } else { 'wsl --list error: ' + (Get-FirstLine ($list.StdErr + $list.StdOut)) })
        return [pscustomobject]@{ Ok = $false; ServiceOk = $false; VmOk = $false; Detail = $why; ListText = $list.StdOut }
    }
    $exec = Invoke-External -FilePath $WslExe -Arguments ('-d {0} -u root -e sh -c "echo wd-ok"' -f $Cfg.WslDistro) -TimeoutSec $Cfg.CommandTimeoutSec
    $vmOk = $exec.Ok -and ($exec.StdOut -match 'wd-ok')
    $detail = $(if ($vmOk) { "VM responde ($($exec.DurationMs) ms)" } elseif ($exec.TimedOut) { 'VM no responde (timeout)' } else { 'VM error: ' + (Get-FirstLine ($exec.StdErr + $exec.StdOut)) })
    return [pscustomobject]@{ Ok = $vmOk; ServiceOk = $true; VmOk = $vmOk; Detail = $detail; ListText = $list.StdOut }
}

function Get-ContainerTable {
    $r = Invoke-External -FilePath $DockerCli -Arguments 'ps -a --format "{{.Names}}|{{.State}}|{{.Status}}"' -TimeoutSec $Cfg.CommandTimeoutSec
    if (-not $r.Ok) { return $null }
    $map = @{}
    foreach ($line in ($r.StdOut -split "`r?`n")) {
        if (-not $line.Trim()) { continue }
        $parts = $line.Split('|')
        if ($parts.Count -ge 3) { $map[$parts[0]] = [pscustomobject]@{ State = $parts[1]; Status = $parts[2] } }
    }
    return $map
}

function Test-Http {
    param([string]$Url, [int]$TimeoutSec = 10)
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'; $req.Timeout = $TimeoutSec * 1000; $req.ReadWriteTimeout = $TimeoutSec * 1000
        $req.AllowAutoRedirect = $false
        $resp = $req.GetResponse(); $code = [int]$resp.StatusCode; $resp.Close()
    } catch {
        $ex = $_.Exception
        while ($ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
        if ($ex -and $ex.Response) { $code = [int]$ex.Response.StatusCode; $ex.Response.Close() }
        else {
            $msg = $(if ($ex) { [string]$ex.Status } else { $_.Exception.Message })
            return [pscustomobject]@{ Ok = $false; Detail = $msg }
        }
    }
    return [pscustomobject]@{ Ok = ($code -lt 500); Detail = "HTTP $code" }
}

# =============================================================================
#  Métricas
# =============================================================================
function Get-HostSnapshot {
    $filter = ($Cfg.VmProcessNames | ForEach-Object { "Name = '$_'" }) -join ' OR '
    # Las clases Formatted calculan tasas entre dos lecturas: la primera "ceba" el contador.
    $null = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter $filter -ErrorAction SilentlyContinue
    $null = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name = '_Total'" -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 1200
    $vm   = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -Filter $filter -ErrorAction SilentlyContinue | Select-Object -First 1
    $disk = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name = '_Total'" -ErrorAction SilentlyContinue
    $mem  = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction SilentlyContinue
    $os   = Get-CimInstance Win32_OperatingSystem
    $totalMB = [math]::Round($os.TotalVisibleMemorySize / 1KB)
    $availMB = $(if ($mem) { [double]$mem.AvailableMBytes } else { [math]::Round($os.FreePhysicalMemory / 1KB) })
    [pscustomobject]@{
        Timestamp     = (Get-Date).ToString('s')
        UptimeMin     = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalMinutes)
        VmmemCpuPct   = $(if ($vm) { [math]::Round($vm.PercentProcessorTime / $LogicalCores, 1) } else { $null })
        VmmemWsMB     = $(if ($vm) { [math]::Round($vm.WorkingSetPrivate / 1MB) } else { $null })
        VmmemIoMBps   = $(if ($vm) { [math]::Round($vm.IODataBytesPersec / 1MB, 1) } else { $null })
        HostTotalMB   = $totalMB
        HostAvailMB   = $availMB
        HostAvailPct  = [math]::Round(100 * $availMB / [math]::Max($totalMB, 1), 1)
        HostCommitPct = $(if ($mem) { $mem.PercentCommittedBytesInUse } else { $null })
        HostPagesSec  = $(if ($mem) { $mem.PagesPersec } else { $null })
        DiskBusyPct   = $(if ($disk) { 100 - [int]$disk.PercentIdleTime } else { $null })
        DiskQueue     = $(if ($disk) { $disk.CurrentDiskQueueLength } else { $null })
    }
}

function Get-VmSnapshot {
    <# Lectura liviana de /proc dentro de la VM: PSI, memoria y carga. #>
    param([int]$TimeoutSec = $Cfg.CommandTimeoutSec)
    $sh = 'echo M; cat /proc/pressure/memory 2>/dev/null; echo I; cat /proc/pressure/io 2>/dev/null; echo K; ' +
          'grep -E ''^(MemTotal|MemAvailable|SwapTotal|SwapFree):'' /proc/meminfo; echo L; cat /proc/loadavg'
    $r = Invoke-External -FilePath $WslExe -Arguments ('-d {0} -u root -e sh -c "{1}"' -f $Cfg.WslDistro, $sh) -TimeoutSec $TimeoutSec
    $o = [ordered]@{ VmOk = $r.Ok; VmTimedOut = $r.TimedOut; PsiMemSome60 = $null; PsiMemFull60 = $null; PsiIoSome60 = $null; PsiIoFull60 = $null
                     VmMemTotalMB = $null; VmMemAvailMB = $null; VmMemAvailPct = $null; VmSwapUsedMB = $null; VmSwapTotalMB = $null; Load1 = $null }
    if (-not $r.Ok) { return [pscustomobject]$o }
    $section = ''; $kb = @{}
    foreach ($line in ($r.StdOut -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -in 'M', 'I', 'K', 'L') { $section = $t; continue }
        if ($t -match '^(some|full)\s+avg10=[\d.]+\s+avg60=([\d.]+)') {
            $v = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
            if ($section -eq 'M') { if ($Matches[1] -eq 'some') { $o.PsiMemSome60 = $v } else { $o.PsiMemFull60 = $v } }
            if ($section -eq 'I') { if ($Matches[1] -eq 'some') { $o.PsiIoSome60  = $v } else { $o.PsiIoFull60  = $v } }
        } elseif ($section -eq 'K' -and $t -match '^(\w+):\s+(\d+)') {
            $kb[$Matches[1]] = [double]$Matches[2]
        } elseif ($section -eq 'L' -and $t -match '^([\d.]+)') {
            $o.Load1 = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
        }
    }
    if ($kb['MemTotal']) {
        $o.VmMemTotalMB  = [math]::Round($kb['MemTotal'] / 1024)
        $o.VmMemAvailMB  = [math]::Round($kb['MemAvailable'] / 1024)
        $o.VmMemAvailPct = [math]::Round(100 * $kb['MemAvailable'] / $kb['MemTotal'], 1)
        $o.VmSwapTotalMB = [math]::Round($kb['SwapTotal'] / 1024)
        $o.VmSwapUsedMB  = [math]::Round(($kb['SwapTotal'] - $kb['SwapFree']) / 1024)
    }
    return [pscustomobject]$o
}

function ConvertTo-MiB {
    param([string]$Text)
    if (-not ($Text -match '^\s*([\d.]+)\s*([KMGT]?i?B)\s*$')) { return $null }
    $n    = [double]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture)
    $unit = $Matches[2]
    switch -Regex ($unit) {
        '^B$'    { return [math]::Round($n / 1MB, 1) }
        '^Ki?B$' { return [math]::Round($n / 1024, 1) }
        '^Mi?B$' { return [math]::Round($n, 1) }
        '^Gi?B$' { return [math]::Round($n * 1024, 1) }
        '^Ti?B$' { return [math]::Round($n * 1024 * 1024, 1) }
    }
    return $null
}

function Get-ContainerStats {
    $fmt = '"{{.Name}}|{{.CPUPerc}}|{{.MemUsage}}|{{.MemPerc}}|{{.BlockIO}}|{{.NetIO}}|{{.PIDs}}"'
    $r = Invoke-External -FilePath $DockerCli -Arguments "stats --no-stream --format $fmt" -TimeoutSec 45
    if (-not $r.Ok) { return @() }
    $ts = (Get-Date).ToString('s')
    foreach ($line in ($r.StdOut -split "`r?`n")) {
        $p = $line.Split('|')
        if ($p.Count -lt 7) { continue }
        [pscustomobject]@{
            Timestamp = $ts; Name = $p[0]
            CpuPct    = ($p[1] -replace '[%\s]', '')
            MemMiB    = ConvertTo-Inv (ConvertTo-MiB (($p[2] -split '/')[0]))
            MemPct    = ($p[3] -replace '[%\s]', '')
            BlockIO   = $p[4]; NetIO = $p[5]; PIDs = $p[6]
        }
    }
}

function Save-Metrics {
    $h  = Get-HostSnapshot
    $vm = Get-VmSnapshot
    $row = [ordered]@{}
    foreach ($pr in $h.PSObject.Properties)  { $row[$pr.Name] = ConvertTo-Inv $pr.Value }
    foreach ($pr in $vm.PSObject.Properties) { if ($pr.Name -notin 'VmOk', 'VmTimedOut') { $row[$pr.Name] = ConvertTo-Inv $pr.Value } }
    $month = Get-Date -Format 'yyyyMM'
    [pscustomobject]$row | Export-Csv -LiteralPath (Join-Path $Paths.Metrics "host-$month.csv") -Append -NoTypeInformation -Encoding UTF8
    $stats = @(Get-ContainerStats)
    if ($stats.Count) { $stats | Export-Csv -LiteralPath (Join-Path $Paths.Metrics "containers-$month.csv") -Append -NoTypeInformation -Encoding UTF8 }

    # ---- Alertas tempranas: el objetivo es capturar el estado ANTES del cuelgue ----
    $warn = @()
    if ($null -ne $vm.VmMemAvailPct -and $vm.VmMemAvailPct -lt $Cfg.WarnVmMemAvailPct) { $warn += "VM con $($vm.VmMemAvailPct)% de memoria disponible ($($vm.VmMemAvailMB)/$($vm.VmMemTotalMB) MB)" }
    if ($null -ne $vm.PsiMemFull60 -and $vm.PsiMemFull60 -ge $Cfg.WarnPsiMemFull60) { $warn += "PSI memory full avg60=$($vm.PsiMemFull60)%" }
    if ($null -ne $vm.PsiIoFull60  -and $vm.PsiIoFull60  -ge $Cfg.WarnPsiIoFull60)  { $warn += "PSI io full avg60=$($vm.PsiIoFull60)%" }
    if ($h.HostAvailPct -lt $Cfg.WarnHostAvailPct) { $warn += "host con $($h.HostAvailPct)% de RAM disponible" }
    if ($warn.Count) {
        $top = ($stats | Where-Object { $_.MemMiB } | Sort-Object { [double]$_.MemMiB } -Descending | Select-Object -First 3 |
                ForEach-Object { "$($_.Name)=$($_.MemMiB)MiB" }) -join ', '
        $msg = ($warn -join '; ') + $(if ($top) { " | top mem: $top" } else { '' })
        Write-Log "PRE-FALLA: $msg" 'WARN'
        Send-Alert -Title 'Presion de recursos (pre-falla)' -Message $msg -Key 'prefail'
        if (((Get-Date) - $script:LastPreSnapshot).TotalMinutes -ge $Cfg.PreIncidentSnapshotMin) {
            $script:LastPreSnapshot = Get-Date
            $null = Save-Diagnostics -Reason "Alerta temprana: $msg" -Tag 'prefail'
        }
    }
}

# =============================================================================
#  Diagnóstico forense
# =============================================================================
function Add-Section {
    param([string]$File, [string]$Title, $Content)
    $text = $(if ($Content -is [string]) { $Content } else { ($Content | Out-String -Width 400) })
    Add-Content -LiteralPath $File -Value ("`r`n===== $Title =====`r`n" + $text) -Encoding UTF8
}

function Get-Findings {
    param($Engine, $HostSnap, $VmSnap, [string]$VmText, [bool]$VmTimedOut, $EventList, $Disks, $Vhdx, [string]$WslConfigText)
    $f = New-Object System.Collections.Generic.List[string]

    if ($Engine -and -not $Engine.Ok) {
        if (-not $Engine.DesktopRunning) { $f.Add('ENGINE: el proceso "Docker Desktop" NO está corriendo -> crash/cierre de la app. Busca "Application Error" (ID 1000/1002) en events.txt.') }
        elseif ($Engine.TimedOut)        { $f.Add('ENGINE: docker info hizo TIMEOUT -> dockerd o el backend está colgado (acepta la conexión pero no responde).') }
        else                             { $f.Add("ENGINE: error inmediato ($($Engine.Detail)) -> backend caído o named pipe ausente; no es un cuelgue.") }
    }
    if ($VmTimedOut) { $f.Add('VM: no respondió a un "cat /proc" -> problema a nivel kernel/VM (memoria o IO). Requiere wsl --shutdown.') }

    if ($VmText) {
        $killed = [regex]::Matches($VmText, 'Killed process \d+ \(([^)]+)\)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
        $oomCount = ([regex]::Matches($VmText, '(?i)out of memory|oom-kill|invoked oom-killer')).Count
        if ($oomCount -gt 0) { $f.Add("VM: $oomCount eventos OOM en dmesg. Procesos matados: $(@($killed) -join ', '). -> falta memoria en la VM o un contenedor sin límite.") }
        if ($VmText -match 'blocked for more than \d+ seconds|hung_task') { $f.Add('VM: tareas bloqueadas >120s (hung_task) -> IO atascado (VHDX, disco del host, snapshot VSS/backup o antivirus).') }
        if ($VmText -match 'EXT4-fs (error|warning)|Buffer I/O error|blk_update_request: I/O error') { $f.Add('VM: errores de I/O o EXT4 en dmesg -> posible corrupción del VHDX o problema del disco físico.') }
        if ($VmText -match 'soft lockup|rcu_sched self-detected stall|rcu.*stall') { $f.Add('VM: soft lockup / RCU stall -> la VM se quedó sin CPU (host saturado o problema de Hyper-V).') }
    }
    if ($VmSnap -and $VmSnap.VmOk) {
        if ($null -ne $VmSnap.VmMemAvailPct -and $VmSnap.VmMemAvailPct -lt 5) { $f.Add("VM: solo $($VmSnap.VmMemAvailPct)% de memoria disponible ($($VmSnap.VmMemAvailMB) de $($VmSnap.VmMemTotalMB) MB).") }
        if ($VmSnap.VmSwapTotalMB -gt 0 -and $VmSnap.VmSwapUsedMB -gt (0.5 * $VmSnap.VmSwapTotalMB)) { $f.Add("VM: swap al $([math]::Round(100*$VmSnap.VmSwapUsedMB/$VmSnap.VmSwapTotalMB))% ($($VmSnap.VmSwapUsedMB) MB) -> thrashing probable (explica CPU y disco altos de VmmemWSL).") }
        if ($null -ne $VmSnap.PsiMemFull60 -and $VmSnap.PsiMemFull60 -ge 5) { $f.Add("VM: PSI memory full avg60=$($VmSnap.PsiMemFull60)% -> todos los procesos esperando memoria una fracción relevante del tiempo.") }
        if ($null -ne $VmSnap.PsiIoFull60  -and $VmSnap.PsiIoFull60  -ge 10) { $f.Add("VM: PSI io full avg60=$($VmSnap.PsiIoFull60)% -> IO saturado dentro de la VM.") }
    }
    if ($HostSnap) {
        if ($HostSnap.HostAvailPct -lt 10) { $f.Add("HOST: solo $($HostSnap.HostAvailPct)% de RAM disponible ($($HostSnap.HostAvailMB) MB).") }
        if ($HostSnap.HostCommitPct -ge 90) { $f.Add("HOST: commit charge al $($HostSnap.HostCommitPct)% -> riesgo de agotamiento de memoria virtual (busca evento 2004).") }
        if ($Engine -and -not $Engine.Ok -and $HostSnap.VmmemCpuPct -ge 25) {
            $f.Add("HOST: VmmemWSL al $($HostSnap.VmmemCpuPct)% CPU / $($HostSnap.VmmemIoMBps) MB/s IO con el engine sin responder -> la VM está OCUPADA, no congelada. Mira PSI/top en vm.txt.")
        }
        if ($HostSnap.DiskBusyPct -ge 90) { $f.Add("HOST: discos físicos $($HostSnap.DiskBusyPct)% ocupados (cola $($HostSnap.DiskQueue)).") }
    }
    foreach ($d in @($Disks)) {
        if ($d.Size -gt 0 -and ($d.FreeSpace / $d.Size) -lt 0.10) { $f.Add("HOST: unidad $($d.DeviceID) con $([math]::Round(100*$d.FreeSpace/$d.Size,1))% libre.") }
    }
    foreach ($v in @($Vhdx)) { if ($v.SizeGB -ge 100) { $f.Add("DISCO: $($v.Path) ocupa $($v.SizeGB) GB en el host.") } }

    $ev = @($EventList)
    $checks = @(
        @{ P = 'Resource-Exhaustion-Detector'; I = @(2004);          M = 'EVENTOS: 2004 Resource-Exhaustion -> Windows se quedó sin memoria virtual.' }
        @{ P = '^(disk|stor(ahci|nvme|port))$'; I = @(7, 129, 153);  M = 'EVENTOS: resets/reintentos de IO en disco (7/129/153) -> revisa el SSD/HDD y cables.' }
        @{ P = 'Ntfs$';                         I = @(55, 98, 140);  M = 'EVENTOS: NTFS reporta corrupción/errores.' }
        @{ P = 'WHEA-Logger';                   I = @();             M = 'EVENTOS: WHEA -> errores de hardware (CPU/RAM/PCIe).' }
        @{ P = 'Kernel-Power';                  I = @(41);           M = 'EVENTOS: Kernel-Power 41 -> apagado no limpio previo.' }
        @{ P = 'Veeam';                         I = @();             M = 'EVENTOS: actividad de Veeam en la ventana -> correlaciona con el horario del backup (snapshot VSS del VHDX).' }
        @{ P = '^(VSS|volsnap)$';               I = @();             M = 'EVENTOS: actividad VSS/volsnap -> snapshots de volumen durante la ventana.' }
        @{ P = 'WindowsUpdateClient';           I = @(19, 20, 43);   M = 'EVENTOS: Windows Update instaló/inició instalación en la ventana.' }
    )
    foreach ($c in $checks) {
        $hit = @($ev | Where-Object { $_.ProviderName -match $c.P -and ($c.I.Count -eq 0 -or $c.I -contains $_.Id) })
        if ($hit.Count) { $f.Add("$($c.M) ($($hit.Count) evento(s), último $($hit[0].TimeCreated))") }
    }
    $crash = @($ev | Where-Object { $_.ProviderName -match '^Application (Error|Hang)$' -and $_.Message -match 'docker|vmmem|wsl' })
    if ($crash.Count) { $f.Add("EVENTOS: crash/hang de un binario de Docker/WSL ($($crash.Count)). Detalle en events.txt.") }

    if ($WslConfigText -notmatch '(?im)^\s*memory\s*=') { $f.Add('CONFIG: .wslconfig sin "memory=" -> la VM puede usar por defecto ~50% de la RAM del host; no hay techo explícito.') }
    if ($f.Count -eq 0) { $f.Add('Sin hallazgos concluyentes. Compara metrics\*.csv antes del incidente y los logs de Docker Desktop en docker-logs\.') }
    return $f
}

function Save-Diagnostics {
    param([string]$Reason, [string]$Tag = 'incident', $Engine)
    $id  = '{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $Tag
    $dir = Join-Path $Paths.Incidents $id
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Write-Log "Capturando diagnóstico en $dir" 'DIAG'

    # --- Host ---
    $hostSnap = Get-HostSnapshot
    $hf = Join-Path $dir 'host.txt'
    Add-Section $hf 'Snapshot host' ($hostSnap | Format-List)
    Add-Section $hf 'Top 15 procesos por memoria' (Get-Process | Sort-Object WS -Descending | Select-Object -First 15 Name, Id,
        @{ n = 'WS_MB'; e = { [math]::Round($_.WS / 1MB) } }, @{ n = 'CPU_s'; e = { [math]::Round($_.CPU) } } | Format-Table -AutoSize)
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType = 3')
    Add-Section $hf 'Discos' ($disks | Select-Object DeviceID, @{ n = 'SizeGB'; e = { [math]::Round($_.Size / 1GB, 1) } },
        @{ n = 'FreeGB'; e = { [math]::Round($_.FreeSpace / 1GB, 1) } } | Format-Table -AutoSize)
    $vhdx = @()
    $dockerLocal = Join-Path $env:LOCALAPPDATA 'Docker'
    if (Test-Path -LiteralPath $dockerLocal) {
        $vhdx = @(Get-ChildItem -LiteralPath (Join-Path $dockerLocal 'wsl') -Recurse -Filter *.vhdx -ErrorAction SilentlyContinue |
                  Select-Object @{ n = 'Path'; e = { $_.FullName } }, @{ n = 'SizeGB'; e = { [math]::Round($_.Length / 1GB, 1) } }, LastWriteTime)
    }
    Add-Section $hf 'VHDX de Docker' ($vhdx | Format-Table -AutoSize)
    Add-Section $hf 'Procesos de Docker' (Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -match '^(Docker Desktop|com\.docker\.|vmmem|wsl)' } |
        Select-Object ProcessName, Id, @{ n = 'WS_MB'; e = { [math]::Round($_.WS / 1MB) } }, StartTime | Format-Table -AutoSize)

    # --- WSL ---
    $wf = Join-Path $dir 'wsl.txt'
    $wslCfgPath = Join-Path $env:USERPROFILE '.wslconfig'
    $wslCfgText = $(if (Test-Path -LiteralPath $wslCfgPath) { Get-Content -LiteralPath $wslCfgPath -Raw } else { '' })
    Add-Section $wf '.wslconfig' $(if ($wslCfgText) { $wslCfgText } else { '(no existe)' })
    $v = Invoke-External -FilePath $WslExe -Arguments '--version' -TimeoutSec 15
    Add-Section $wf 'wsl --version' ($v.StdOut + $v.StdErr)
    $l = Invoke-External -FilePath $WslExe -Arguments '--list --verbose' -TimeoutSec 15
    Add-Section $wf 'wsl --list --verbose' $(if ($l.TimedOut) { '(TIMEOUT)' } else { $l.StdOut + $l.StdErr })

    # --- Dentro de la VM (el núcleo del diagnóstico) ---
    $vf = Join-Path $dir 'vm.txt'
    $vmSnap = Get-VmSnapshot -TimeoutSec 20
    Add-Section $vf 'Snapshot VM (PSI / memoria)' ($vmSnap | Format-List)
    $vmText = ''; $vmTimedOut = $vmSnap.VmTimedOut
    if (-not $vmSnap.VmTimedOut) {
        # String PS en comillas simples: $f llega literal a sh. Sin comillas dobles internas.
        $deep = 'echo == uptime; cat /proc/uptime /proc/loadavg; echo == meminfo; cat /proc/meminfo; ' +
                'echo == pressure; for f in cpu memory io; do echo $f; cat /proc/pressure/$f 2>/dev/null; done; ' +
                'echo == vmstat; grep -E ''^(pswp|pgmajfault|oom_kill)'' /proc/vmstat; ' +
                'echo == df; df -h 2>/dev/null; echo == top; top -b -n 1 2>/dev/null | head -n 45; ' +
                'echo == dmesg; dmesg 2>/dev/null | tail -n 400'
        $r =Invoke-External -FilePath $WslExe -Arguments ('-d {0} -u root -e sh -c "{1}"' -f $Cfg.WslDistro, $deep) -TimeoutSec $Cfg.VmExecTimeoutSec
        $vmText = $r.StdOut
        if ($r.TimedOut) { $vmTimedOut = $true; $vmText += "`n(TIMEOUT tras $($Cfg.VmExecTimeoutSec)s)" }
        Add-Section $vf 'Detalle VM' ($vmText + $r.StdErr)
    } else {
        Add-Section $vf 'Detalle VM' '(omitido: la VM no respondió al snapshot liviano)'
    }

    # --- Docker (solo si responde) ---
    $df = Join-Path $dir 'docker.txt'
    if (-not $Engine) { $Engine = Test-DockerEngine }
    Add-Section $df 'Estado engine' ($Engine | Format-List)
    if ($Engine.Ok) {
        $ps = Invoke-External -FilePath $DockerCli -Arguments 'ps -a' -TimeoutSec 20
        Add-Section $df 'docker ps -a' $ps.StdOut
        Add-Section $df 'docker stats' (Get-ContainerStats | Format-Table -AutoSize)
    }

    # --- Logs de Docker Desktop (cola de los modificados recientemente) ---
    $logRoot = Join-Path $dockerLocal 'log'
    if (Test-Path -LiteralPath $logRoot) {
        $ldir = Join-Path $dir 'docker-logs'
        New-Item -ItemType Directory -Path $ldir -Force | Out-Null
        $since = (Get-Date).AddHours(-$Cfg.EventLookbackHours)
        Get-ChildItem -LiteralPath $logRoot -Recurse -File -Filter *.log -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $since } |
            ForEach-Object {
                $rel = $_.FullName.Substring($logRoot.Length).TrimStart('\') -replace '[\\/]', '_'
                try { Get-Content -LiteralPath $_.FullName -Tail 500 -ErrorAction Stop | Set-Content -LiteralPath (Join-Path $ldir $rel) -Encoding UTF8 } catch {}
            }
    }

    # --- Eventos de Windows ---
    $start = (Get-Date).AddHours(-$Cfg.EventLookbackHours)
    $pattern = 'Veeam|^VSS$|volsnap|WindowsUpdateClient|Kernel-Power|Hyper-V|Resource-Exhaustion|WHEA|^disk$|stor|Ntfs|Application (Error|Hang)'
    $evList = @()
    foreach ($log in 'System', 'Application') {
        $evList += @(Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $start } -MaxEvents 4000 -ErrorAction SilentlyContinue |
                     Where-Object { $_.Level -in 1, 2, 3 -or $_.ProviderName -match $pattern })
    }
    foreach ($log in 'Microsoft-Windows-Hyper-V-Compute-Admin', 'Microsoft-Windows-Hyper-V-Worker-Admin') {
        $evList += @(Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $start } -MaxEvents 200 -ErrorAction SilentlyContinue)
    }
    $evList = @($evList | Sort-Object TimeCreated -Descending)
    Add-Section (Join-Path $dir 'events.txt') "Eventos últimas $($Cfg.EventLookbackHours) h" ($evList |
        Select-Object TimeCreated, LogName, ProviderName, Id, LevelDisplayName,
            @{ n = 'Message'; e = { $m = ($_.Message -replace '\s+', ' '); if ($m.Length -gt 300) { $m.Substring(0, 300) } else { $m } } } |
        Format-Table -AutoSize -Wrap)

    # --- Tendencia previa (últimas muestras de métricas) ---
    $month = Get-Date -Format 'yyyyMM'
    foreach ($n in "host-$month.csv", "containers-$month.csv") {
        $src = Join-Path $Paths.Metrics $n
        if (Test-Path -LiteralPath $src) {
            $lines = Get-Content -LiteralPath $src
            if ($lines.Count -gt 1) { (@($lines[0]) + @($lines | Select-Object -Skip 1 | Select-Object -Last 150)) | Set-Content -LiteralPath (Join-Path $dir "tail-$n") -Encoding UTF8 }
        }
    }

    # --- Conclusiones ---
    $findings = Get-Findings -Engine $Engine -HostSnap $hostSnap -VmSnap $vmSnap -VmText $vmText -VmTimedOut $vmTimedOut `
                    -EventList $evList -Disks $disks -Vhdx $vhdx -WslConfigText $wslCfgText
    $summary = @("Incidente : $id", "Motivo    : $Reason", "Hora      : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')", '', 'Hallazgos (heurísticos; confirma con los archivos):') +
               ($findings | ForEach-Object { " - $_" })
    $summary | Set-Content -LiteralPath (Join-Path $dir 'summary.txt') -Encoding UTF8
    foreach ($x in $findings) { Write-Log "  hallazgo: $x" 'DIAG' }
    return [pscustomobject]@{ Id = $id; Dir = $dir; Findings = $findings; VmTimedOut = $vmTimedOut }
}

# =============================================================================
#  Remediación
# =============================================================================
function Get-DockerDesktopProcesses {
    $names = 'Docker Desktop', 'com.docker.backend', 'com.docker.build', 'com.docker.dev-envs', 'com.docker.extensions'
    $dir = Split-Path $Cfg.DockerDesktopExe -Parent
    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $path = $null
        try { $path = $_.Path } catch {}
        $_.ProcessName -ne 'com.docker.service' -and
        ($names -contains $_.ProcessName -or ($path -and $path.StartsWith($dir, [StringComparison]::OrdinalIgnoreCase)))
    }
}

function Stop-DockerDesktop {
    if ($Cfg.DryRun) { Write-Log '[DRYRUN] detendría Docker Desktop' 'ACTION'; return }
    Write-Log 'Deteniendo Docker Desktop (docker desktop stop, 60s)' 'ACTION'
    if ($DockerCli) { $null = Invoke-External -FilePath $DockerCli -Arguments 'desktop stop' -TimeoutSec 60 }
    Start-Sleep -Seconds 5
    $procs = @(Get-DockerDesktopProcesses)
    if ($procs.Count) {
        Write-Log "Forzando cierre de $($procs.Count) proceso(s): $(($procs.ProcessName | Sort-Object -Unique) -join ', ')" 'ACTION'
        $procs | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }
}

function Start-DockerDesktop {
    if ($Cfg.DryRun) { Write-Log '[DRYRUN] iniciaría Docker Desktop' 'ACTION'; return $true }
    if (-not (Test-Path -LiteralPath $Cfg.DockerDesktopExe)) { Write-Log "No existe $($Cfg.DockerDesktopExe)" 'ERROR'; return $false }
    Write-Log 'Iniciando Docker Desktop' 'ACTION'
    if (Test-IsElevated) {
        # explorer.exe lanza la app con el token NO elevado del shell del usuario.
        Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('"{0}"' -f $Cfg.DockerDesktopExe)
    } else {
        Start-Process -FilePath $Cfg.DockerDesktopExe
    }
    return $true
}

function Get-VmProcess { Get-Process -Name $Cfg.VmProcessNames -ErrorAction SilentlyContinue }

function Invoke-WslShutdown {
    if ($Cfg.DryRun) { Write-Log '[DRYRUN] ejecutaría wsl --shutdown' 'ACTION'; return $true }
    Write-Log 'Ejecutando wsl --shutdown (90s)' 'ACTION'
    $r = Invoke-External -FilePath $WslExe -Arguments '--shutdown' -TimeoutSec 90
    if (-not $r.Ok) {
        Write-Log "wsl --shutdown falló/colgó ($(if ($r.TimedOut) {'timeout'} else {Get-FirstLine $r.StdErr}))" 'WARN'
        Get-Process -Name 'wsl', 'wslhost', 'wslrelay' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        if (Test-IsElevated) {
            foreach ($svc in 'WslService', 'LxssManager') {
                if (Get-Service -Name $svc -ErrorAction SilentlyContinue) {
                    Write-Log "Deteniendo servicio $svc" 'ACTION'
                    Stop-Service -Name $svc -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-VmProcess) -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 3 }
    if (Get-VmProcess) { Write-Log 'La VM de WSL (vmmemWSL) sigue viva tras el shutdown' 'ERROR'; return $false }
    Write-Log 'VM de WSL detenida' 'ACTION'
    return $true
}

function Test-RebootAllowed {
    if (-not $Cfg.AllowReboot) { return [pscustomobject]@{ Allowed = $false; Why = 'AllowReboot = false' } }
    $os = Get-CimInstance Win32_OperatingSystem
    $uptimeMin = ((Get-Date) - $os.LastBootUpTime).TotalMinutes
    if ($uptimeMin -lt $Cfg.MinUptimeBeforeRebootMin) {
        return [pscustomobject]@{ Allowed = $false; Why = "uptime $([math]::Round($uptimeMin)) min < $($Cfg.MinUptimeBeforeRebootMin) (anti-bucle)" }
    }
    $cut = (Get-Date).AddHours(-24)
    $n = @((Get-State).Actions | Where-Object { $_.Level -eq 3 -and (ConvertTo-Date $_.Time) -ge $cut }).Count
    if ($n -ge $Cfg.MaxRebootsPer24h) { return [pscustomobject]@{ Allowed = $false; Why = "ya hubo $n reinicio(s) en 24 h" } }
    return [pscustomobject]@{ Allowed = $true; Why = '' }
}

function Request-Reboot {
    param([string]$IncidentId, [string]$Why)
    $msg = "DockerWatchdog: Docker/WSL no se recupera ($Why). Incidente $IncidentId"
    if ($msg.Length -gt 500) { $msg = $msg.Substring(0, 500) }
    Add-ActionRecord -Level 3 -Name 'Reboot' -Result 'requested' -Incident $IncidentId
    Send-Alert -Title 'REINICIANDO el servidor' -Message "$Why. Incidente $IncidentId. Cancela con 'shutdown /a' en $($Cfg.RebootDelaySec)s." -Key "reboot-$IncidentId"
    if ($Cfg.DryRun) { Write-Log "[DRYRUN] reiniciaría Windows: $Why" 'ACTION'; return }
    Write-Log "REINICIO de Windows en $($Cfg.RebootDelaySec)s ('shutdown /a' para cancelar)" 'ACTION'
    & shutdown.exe /r /t $Cfg.RebootDelaySec /d p:4:1 /c $msg
}

function Wait-Recovery {
    param([int]$TimeoutSec = $Cfg.RecoveryWaitSec)
    if ($Cfg.DryRun) { Write-Log '[DRYRUN] esperaría la recuperación del engine' 'ACTION'; return $false }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    Start-Sleep -Seconds 20
    while ((Get-Date) -lt $deadline) {
        $e = Test-DockerEngine
        if ($e.Ok) {
            Write-Log "Engine recuperado: $($e.Detail)" 'ACTION'
            Start-Sleep -Seconds 30   # margen para restart policies
            Start-ExpectedContainers
            return $true
        }
        Start-Sleep -Seconds 15
    }
    return $false
}

function Start-ExpectedContainers {
    $map = Get-ContainerTable
    if (-not $map) { return }
    foreach ($n in $Cfg.ExpectedContainers) {
        if ($map.ContainsKey($n) -and $map[$n].State -ne 'running') {
            Write-Log "Iniciando contenedor $n (estado $($map[$n].State))" 'ACTION'
            $null = Invoke-External -FilePath $DockerCli -Arguments "start $n" -TimeoutSec 60
        }
    }
}

function Get-NextLevel {
    param([bool]$WslOk)
    $window = (Get-Date).AddMinutes(-$Cfg.EscalationWindowMin)
    $recent = @((Get-State).Actions | Where-Object { $_.Level -ge 1 -and $_.Level -le 3 -and (ConvertTo-Date $_.Time) -ge $window })
    $last = 0
    if ($recent.Count) { $last = [int](($recent | Measure-Object -Property Level -Maximum).Maximum) }
    $level = $(if ($last -eq 0) { 1 } else { [math]::Min($last + 1, 3) })
    if (-not $WslOk -and $level -lt 2) { $level = 2 }
    return $level
}

function Invoke-Remediation {
    param($Engine)
    $inc  = Save-Diagnostics -Reason "Engine sin respuesta: $($Engine.Detail)" -Tag 'incident' -Engine $Engine
    $wsl  = Test-Wsl
    if ($inc.VmTimedOut) { $wsl.Ok = $false }
    Write-Log "WSL: $($wsl.Detail)" 'INFO'
    $level = Get-NextLevel -WslOk $wsl.Ok

    if ($level -eq 3) {
        $rb = Test-RebootAllowed
        if (-not $rb.Allowed) {
            Write-Log "Reinicio bloqueado: $($rb.Why). Se repite nivel 2." 'WARN'
            Send-Alert -Title 'Reinicio bloqueado' -Message "$($rb.Why). Incidente $($inc.Id). Revisión manual recomendada." -Key 'reboot-blocked'
            $level = 2
        }
    }
    $hallazgos = ($inc.Findings | Select-Object -First 3) -join "`n- "
    Send-Alert -Title "Docker sin respuesta -> nivel $level" -Message "$($Engine.Detail)`n- $hallazgos`nIncidente $($inc.Id)" -Key "incident-$level"

    switch ($level) {
        1 {
            Stop-DockerDesktop
            $null = Start-DockerDesktop
            $ok = Wait-Recovery
            Add-ActionRecord -Level 1 -Name 'RestartDockerDesktop' -Result $(if ($ok) { 'recovered' } else { 'failed' }) -Incident $inc.Id
            if ($ok) { Send-Alert -Title 'Recuperado (nivel 1)' -Message 'Docker Desktop reiniciado.' -Key 'recovered' }
        }
        2 {
            Stop-DockerDesktop
            $vmDown = Invoke-WslShutdown
            if (-not $vmDown) {
                Add-ActionRecord -Level 2 -Name 'WslShutdown' -Result 'vm-stuck' -Incident $inc.Id
                $rb = Test-RebootAllowed
                if ($rb.Allowed) { Request-Reboot -IncidentId $inc.Id -Why 'la VM de WSL no se detiene con wsl --shutdown' }
                else { Send-Alert -Title 'VM de WSL atascada' -Message "No se detiene y el reinicio está bloqueado ($($rb.Why))." -Key 'vm-stuck' }
                return
            }
            Start-Sleep -Seconds 5
            $null = Start-DockerDesktop
            $ok = Wait-Recovery
            Add-ActionRecord -Level 2 -Name 'WslShutdownAndRestart' -Result $(if ($ok) { 'recovered' } else { 'failed' }) -Incident $inc.Id
            if ($ok) { Send-Alert -Title 'Recuperado (nivel 2)' -Message 'wsl --shutdown + Docker Desktop.' -Key 'recovered' }
        }
        3 { Request-Reboot -IncidentId $inc.Id -Why 'niveles 1 y 2 no recuperaron el engine dentro de la ventana de escalamiento' }
    }
}

function Restart-Container {
    param([string]$Name, [string]$State, [string]$Why)
    $st = Get-State
    $last = @($st.ContainerRestarts | Where-Object { $_.Name -eq $Name } | Sort-Object { ConvertTo-Date $_.Time } -Descending | Select-Object -First 1)
    if ($last.Count -and ((Get-Date) - (ConvertTo-Date $last[0].Time)).TotalMinutes -lt $Cfg.ContainerRestartCooldownMin) {
        Write-Log "Contenedor $Name sigue mal ($Why) pero está en cooldown" 'WARN'
        return
    }
    # Guarda los logs del contenedor antes de reiniciarlo
    $cdir = Join-Path $Paths.Incidents ('{0}-container-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $Name)
    New-Item -ItemType Directory -Path $cdir -Force | Out-Null
    $lg = Invoke-External -FilePath $DockerCli -Arguments "logs --tail 300 --timestamps $Name" -TimeoutSec 30
    ($lg.StdOut + "`n----- stderr -----`n" + $lg.StdErr) | Set-Content -LiteralPath (Join-Path $cdir 'container.log') -Encoding UTF8
    $insp = Invoke-External -FilePath $DockerCli -Arguments "inspect --format ""{{json .State}}"" $Name" -TimeoutSec 20
    $insp.StdOut | Set-Content -LiteralPath (Join-Path $cdir 'state.json') -Encoding UTF8
    "Motivo: $Why" | Set-Content -LiteralPath (Join-Path $cdir 'summary.txt') -Encoding UTF8

    $verb = $(if ($State -in 'exited', 'created', 'dead') { 'start' } else { 'restart -t 30' })
    if ($Cfg.DryRun) { Write-Log "[DRYRUN] docker $verb $Name ($Why)" 'ACTION' }
    else {
        Write-Log "Nivel 0: docker $verb $Name ($Why)" 'ACTION'
        $r = Invoke-External -FilePath $DockerCli -Arguments "$verb $Name" -TimeoutSec 90
        if (-not $r.Ok) { Write-Log "Fallo al reiniciar ${Name}: $(Get-FirstLine $r.StdErr)" 'ERROR' }
    }
    $st.ContainerRestarts = @($st.ContainerRestarts) + [pscustomobject]@{ Time = (Get-Date).ToString('o'); Name = $Name; Why = $Why }
    Save-State $st
    Send-Alert -Title "Contenedor $Name reiniciado" -Message $Why -Key "ctr-$Name"
}

function Invoke-ContainerChecks {
    $map = Get-ContainerTable
    if (-not $map) { return }
    foreach ($n in $Cfg.ExpectedContainers) {
        $c = $map[$n]; $bad = $null
        if (-not $c) { $bad = 'no existe' }
        elseif ($c.State -ne 'running') { $bad = "estado=$($c.State) ($($c.Status))" }
        elseif ($c.Status -match '\(unhealthy\)') { $bad = 'healthcheck unhealthy' }
        if (-not $bad) { $script:ContainerFailures[$n] = 0; continue }
        $script:ContainerFailures[$n] = 1 + [int]$script:ContainerFailures[$n]
        $cnt = $script:ContainerFailures[$n]
        Write-Log "Contenedor ${n}: $bad ($cnt/$($Cfg.ContainerFailuresBeforeRestart))" 'WARN'
        if ($cnt -lt $Cfg.ContainerFailuresBeforeRestart) { continue }
        if (-not $c) { Send-Alert -Title "Contenedor $n no existe" -Message 'Fue eliminado o renombrado (¿Watchtower a mitad de una actualización?).' -Key "missing-$n"; continue }
        Restart-Container -Name $n -State $c.State -Why $bad
        $script:ContainerFailures[$n] = 0
    }
}

function Invoke-HttpChecks {
    foreach ($h in @($Cfg.HttpChecks)) {
        $t = Test-Http -Url $h.Url
        if ($t.Ok) {
            if ([int]$script:HttpFailures[$h.Name] -ge $Cfg.HttpFailuresBeforeAction) { Write-Log "HTTP $($h.Name) recuperado" }
            $script:HttpFailures[$h.Name] = 0; continue
        }
        $script:HttpFailures[$h.Name] = 1 + [int]$script:HttpFailures[$h.Name]
        $cnt = $script:HttpFailures[$h.Name]
        Write-Log "HTTP $($h.Name) falla: $($t.Detail) ($cnt/$($Cfg.HttpFailuresBeforeAction))" 'WARN'
        if ($cnt -lt $Cfg.HttpFailuresBeforeAction) { continue }
        if ($h.Container) {
            $map = Get-ContainerTable
            $state = $(if ($map -and $map[$h.Container]) { $map[$h.Container].State } else { 'unknown' })
            Restart-Container -Name $h.Container -State $state -Why "endpoint $($h.Url) -> $($t.Detail)"
            $script:HttpFailures[$h.Name] = 0
        } else {
            Send-Alert -Title "$($h.Name) no responde" -Message "$($h.Url) -> $($t.Detail). No es un contenedor; sin acción automática." -Key "http-$($h.Name)"
        }
    }
}

# =============================================================================
#  Ciclo principal y mantenimiento
# =============================================================================
function Invoke-Cycle {
    if (Test-Path -LiteralPath $Paths.Pause) { Write-Log 'Archivo PAUSE presente; ciclo omitido'; return }
    $engine = Test-DockerEngine
    if ($engine.Ok) {
        if ($script:EngineFailures -gt 0) { Write-Log "Engine OK de nuevo tras $($script:EngineFailures) fallo(s): $($engine.Detail)" }
        $script:EngineFailures = 0
        Invoke-ContainerChecks
        Invoke-HttpChecks
        if ((Get-Date) -ge $script:NextMetrics) {
            try { Save-Metrics } catch { Write-Log "Error guardando métricas: $($_.Exception.Message)" 'WARN' }
            $script:NextMetrics = (Get-Date).AddMinutes($Cfg.MetricsIntervalMin)
        }
        return
    }

    $script:EngineFailures++
    Write-Log "Engine NO responde: $($engine.Detail) | Docker Desktop corriendo=$($engine.DesktopRunning) | fallo $($script:EngineFailures)/$($Cfg.FailuresBeforeAction)" 'WARN'
    if ($script:EngineFailures -lt $Cfg.FailuresBeforeAction) { return }

    $acts = @((Get-State).Actions | Where-Object { $_.Level -ge 1 } | Sort-Object { ConvertTo-Date $_.Time } -Descending)
    if ($acts.Count -and ((Get-Date) - (ConvertTo-Date $acts[0].Time)).TotalMinutes -lt $Cfg.MinMinutesBetweenActions) {
        Write-Log "Última acción hace < $($Cfg.MinMinutesBetweenActions) min; esperando" 'WARN'
        return
    }
    Invoke-Remediation -Engine $engine
    $script:EngineFailures = 0
}

function Invoke-Housekeeping {
    if (((Get-Date) - $script:LastHousekeeping).TotalHours -lt 24) { return }
    $script:LastHousekeeping = Get-Date
    $logCut = (Get-Date).AddDays(-$Cfg.LogRetentionDays)
    Get-ChildItem -LiteralPath $Paths.Logs -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $logCut } | Remove-Item -Force -ErrorAction SilentlyContinue
    $incCut = (Get-Date).AddDays(-$Cfg.IncidentRetentionDays)
    Get-ChildItem -LiteralPath $Paths.Incidents -Directory -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $incCut } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $Paths.Metrics -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $incCut } | Remove-Item -Force -ErrorAction SilentlyContinue
}

function Show-Report {
    param([int]$Days)
    $since = (Get-Date).AddDays(-$Days)
    Write-Host "`n=== Acciones (últimos $Days días) ===" -ForegroundColor Cyan
    $st = Get-State
    $st.Actions | Where-Object { (ConvertTo-Date $_.Time) -ge $since } |
        Select-Object @{ n = 'Hora'; e = { (ConvertTo-Date $_.Time).ToString('yyyy-MM-dd HH:mm') } }, Level, Name, Result, Incident | Format-Table -AutoSize
    $st.ContainerRestarts | Where-Object { (ConvertTo-Date $_.Time) -ge $since } |
        Select-Object @{ n = 'Hora'; e = { (ConvertTo-Date $_.Time).ToString('yyyy-MM-dd HH:mm') } }, Name, Why | Format-Table -AutoSize

    Write-Host "=== Incidentes y hallazgos ===" -ForegroundColor Cyan
    Get-ChildItem -LiteralPath $Paths.Incidents -Directory -ErrorAction SilentlyContinue | Where-Object { $_.CreationTime -ge $since } | Sort-Object Name |
        ForEach-Object {
            Write-Host "`n[$($_.Name)]" -ForegroundColor Yellow
            $s = Join-Path $_.FullName 'summary.txt'
            if (Test-Path -LiteralPath $s) { Get-Content -LiteralPath $s | Select-Object -Skip 4 | ForEach-Object { Write-Host $_ } }
        }

    $hostRows = @(Get-ChildItem -LiteralPath $Paths.Metrics -Filter 'host-*.csv' -ErrorAction SilentlyContinue | ForEach-Object { Import-Csv -LiteralPath $_.FullName } |
                  Where-Object { [datetime]$_.Timestamp -ge $since })
    if ($hostRows.Count) {
        Write-Host "`n=== Host / VM ($($hostRows.Count) muestras) ===" -ForegroundColor Cyan
        $num = { param($rows, $col) @($rows | ForEach-Object { ConvertFrom-Inv $_.$col } | Where-Object { $null -ne $_ }) }
        foreach ($col in 'VmmemWsMB', 'VmmemCpuPct', 'VmMemAvailPct', 'VmSwapUsedMB', 'PsiMemFull60', 'PsiIoFull60', 'HostAvailPct') {
            $vals = & $num $hostRows $col
            if ($vals.Count) { $m = $vals | Measure-Object -Minimum -Maximum -Average; '{0,-14} min {1,8:N1}  prom {2,8:N1}  max {3,8:N1}' -f $col, $m.Minimum, $m.Average, $m.Maximum }
        }
    }
    $ctr = @(Get-ChildItem -LiteralPath $Paths.Metrics -Filter 'containers-*.csv' -ErrorAction SilentlyContinue | ForEach-Object { Import-Csv -LiteralPath $_.FullName } |
             Where-Object { [datetime]$_.Timestamp -ge $since -and $_.MemMiB })
    if ($ctr.Count) {
        Write-Host "`n=== Contenedores: memoria y CPU ===" -ForegroundColor Cyan
        $ctr | Group-Object Name | ForEach-Object {
            $rows = @($_.Group | Sort-Object { [datetime]$_.Timestamp })
            $mem  = @($rows | ForEach-Object { ConvertFrom-Inv $_.MemMiB } | Where-Object { $null -ne $_ })
            $cpu  = @($rows | ForEach-Object { ConvertFrom-Inv $_.CpuPct } | Where-Object { $null -ne $_ })
            if (-not $mem.Count) { return }
            [pscustomobject]@{
                Contenedor = $_.Name
                MemMaxMiB  = [math]::Round(($mem | Measure-Object -Maximum).Maximum)
                MemUltMiB  = [math]::Round($mem[-1])
                CrecMiB    = [math]::Round($mem[-1] - $mem[0])   # positivo sostenido = posible fuga
                CpuProm    = [math]::Round(($cpu | Measure-Object -Average).Average, 1)
                CpuMax     = [math]::Round(($cpu | Measure-Object -Maximum).Maximum, 1)
            }
        } | Sort-Object MemMaxMiB -Descending | Format-Table -AutoSize
    }
}

# =============================================================================
#  Entrada
# =============================================================================
if ($Report) { Show-Report -Days $ReportDays; return }

if ($CollectDiagnostics) {
    $d = Save-Diagnostics -Reason 'Captura manual' -Tag 'manual'
    Write-Host "`nPaquete: $($d.Dir)" -ForegroundColor Green
    $d.Findings | ForEach-Object { Write-Host " - $_" }
    return
}

$mutex = New-Object System.Threading.Mutex($false, 'Local\DockerWatchdog')
$owns = $false
try { $owns = $mutex.WaitOne(0) } catch { $owns = $true }   # AbandonedMutexException: la instancia anterior murió
if (-not $owns) { Write-Log 'Ya hay otra instancia del watchdog en esta sesión; saliendo' 'WARN'; return }

try {
    Write-Log ("DockerWatchdog iniciado | PID {0} | elevado={1} | DryRun={2} | docker={3}" -f $PID, (Test-IsElevated), $Cfg.DryRun, $DockerCli)
    if (-not $Once) {
        $uptime = ((Get-Date) - (Get-CimInstance Win32_OperatingSystem).LastBootUpTime).TotalMinutes
        if ($uptime -lt 10) { Write-Log "Arranque reciente; esperando $($Cfg.StartupGraceSec)s para que Docker Desktop inicie"; Start-Sleep -Seconds $Cfg.StartupGraceSec }
    }
    while ($true) {
        try { Invoke-Cycle } catch { Write-Log "Excepción en ciclo: $($_.Exception.Message) @ $($_.InvocationInfo.ScriptLineNumber)" 'ERROR' }
        if ($Once) { break }
        try { Invoke-Housekeeping } catch {}
        Start-Sleep -Seconds $Cfg.CheckIntervalSec
    }
} finally {
    if ($owns) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
