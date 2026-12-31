#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Instala (o desinstala) DockerWatchdog como tarea programada.

.DESCRIPTION
    - Copia los scripts a <DataRoot>\bin y bloquea la carpeta (solo SYSTEM/Administradores
      pueden escribir). La tarea corre elevada: si un usuario estándar pudiera modificar
      el script, sería una escalada de privilegios.
    - Registra la tarea "DockerWatchdog" al iniciar sesión del usuario actual, en su sesión
      interactiva (Docker Desktop NO funciona desde la sesión 0 / cuenta SYSTEM), con
      privilegios elevados (para detener WslService si wsl --shutdown se cuelga).
    - Si la tarea muere, Task Scheduler la reinicia cada minuto.

.EXAMPLE
    .\Install-DockerWatchdog.ps1
.EXAMPLE
    .\Install-DockerWatchdog.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$DataRoot = 'C:\ProgramData\DockerWatchdog',
    [string]$TaskName = 'DockerWatchdog',
    [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'

if ($Uninstall) {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Tarea $TaskName eliminada. Los datos quedan en $DataRoot (bórralos a mano si quieres)." -ForegroundColor Yellow
    } else { Write-Host "La tarea $TaskName no existe." }
    return
}

$bin = Join-Path $DataRoot 'bin'
New-Item -ItemType Directory -Path $bin -Force | Out-Null

Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'DockerWatchdog.ps1') -Destination $bin -Force
$cfgDst = Join-Path $bin 'watchdog.config.psd1'
if (Test-Path -LiteralPath $cfgDst) {
    Write-Host "Se conserva la configuración existente: $cfgDst" -ForegroundColor Yellow
} else {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'watchdog.config.psd1') -Destination $cfgDst
}

# Valida que la configuración parsee antes de registrar nada
$null = Import-PowerShellDataFile -LiteralPath $cfgDst

# ACL: herencia cortada; SYSTEM y Administradores control total; Usuarios solo lectura.
# SIDs bien conocidos para no depender del idioma de Windows.
& icacls.exe $DataRoot /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' /T /C /Q | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Warning "icacls devolvió $LASTEXITCODE; revisa los permisos de $DataRoot" }

$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
$ps   = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$taskArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f (Join-Path $bin 'DockerWatchdog.ps1')

$action    = New-ScheduledTaskAction -Execute $ps -Argument $taskArgs -WorkingDirectory $bin
$trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
$settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
                -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
                -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'Vigila Docker Desktop/WSL2, captura diagnóstico y remedia de forma escalonada.' -Force | Out-Null

Write-Host "`nTarea '$TaskName' registrada para $user." -ForegroundColor Green
Write-Host "Scripts : $bin"
Write-Host "Datos   : $DataRoot (logs, incidents, metrics)"
Write-Host "`nSiguientes pasos:"
Write-Host "  1. Edita $cfgDst (contenedores, endpoints, webhook) desde una consola elevada."
Write-Host "  2. Prueba en seco:  & '$bin\DockerWatchdog.ps1' -Once -DryRun"
Write-Host "  3. Arranca ya:      Start-ScheduledTask -TaskName $TaskName"
Write-Host "  4. Pausa temporal:  New-Item '$DataRoot\PAUSE'   (elimínalo para reanudar)"
