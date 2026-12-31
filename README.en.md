# DockerWatchdog

[Español](README.md) · **English**

Watches Docker Desktop on Windows and recovers it when it hangs. It saves evidence before restarting anything, so you can find the cause.

## The problem

Docker Desktop sometimes shows containers in green while the engine has stopped responding. On a machine that runs 24/7, nobody notices until a service fails.

## What it does

It checks the Docker engine every 60 seconds. After 3 failures in a row it saves diagnostics, then escalates only as far as needed:

| Level | Action | When |
| --- | --- | --- |
| 0 | Restarts one container | The engine is fine but that container is failing |
| 1 | Restarts Docker Desktop | The engine is down and the WSL VM responds |
| 2 | Runs `wsl --shutdown` and starts Docker | The VM is down or level 1 was not enough |
| 3 | Restarts Windows | Nothing else worked. **Off by default** |

It also records memory, disk and per-container usage, so you can see what led up to a failure.

## What it looks like

![Docker hangs overnight and the program recovers it](imagenes/recuperacion.gif)

*Real program output with made-up data. Messages are in Spanish.*

Your services come back on their own, and you keep evidence to find the cause.

## Safeguards

- Level 3 only works with `AllowReboot = $true`, with at most 2 restarts every 24 hours.
- It leaves at least 10 minutes between repairs.
- `-DryRun` logs what it would do without doing it.
- Create the file `C:\ProgramData\DockerWatchdog\PAUSE` to pause it.
- Its files live in a folder only administrators can change, because the task runs elevated.

## Requirements

- Windows with Docker Desktop on WSL2.
- Windows PowerShell 5.1 (included with Windows).
- An administrator account.
- Docker Desktop 4.37 or later is recommended. On older versions the script force-closes the processes.

## Install

1. Download the [latest version](https://github.com/ricardovargasa2788/docker-watchdog/releases/latest/download/docker-watchdog.zip), then extract it.
2. Open PowerShell **as administrator** in that folder.
3. Install:

   ```powershell
   Set-ExecutionPolicy -Scope Process Bypass
   Unblock-File .\*.ps1
   .\Install-DockerWatchdog.ps1
   ```

4. List your containers in the configuration:

   ```powershell
   notepad C:\ProgramData\DockerWatchdog\bin\watchdog.config.psd1
   ```

5. Test without changing anything:

   ```powershell
   & C:\ProgramData\DockerWatchdog\bin\DockerWatchdog.ps1 -Once -DryRun
   ```

6. Turn it on:

   ```powershell
   Start-ScheduledTask -TaskName DockerWatchdog
   ```

## Usage

```powershell
$dw = 'C:\ProgramData\DockerWatchdog\bin\DockerWatchdog.ps1'
& $dw -CollectDiagnostics       # save evidence now
& $dw -Report -ReportDays 14    # summary of the last 14 days
```

To read a diagnostic and fix the cause, see [docs/diagnostics.en.md](docs/diagnostics.en.md).

To remove it: `.\Install-DockerWatchdog.ps1 -Uninstall`

## Limitations

- **This shared version has not been tested on a real PC yet.** It was adapted from the one I run at home. Start with `-DryRun`.
- Docker Desktop and this task start when the user **signs in**. After a Windows restart, nothing comes back until then.
- It assumes Docker Desktop's standard names and paths. You can change them in the configuration.
- Program messages and code comments are in Spanish.

## Help and security

- Found a bug or have an idea? Open an [issue](../../issues), in Spanish or English.
- Diagnostics can include your containers' logs. **Review them before sharing.**
- To report a vulnerability, see [SECURITY.md](SECURITY.md).

Made with help from Claude (Anthropic). [MIT](LICENSE) license.
