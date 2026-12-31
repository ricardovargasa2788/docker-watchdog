# Reading a diagnostic

[Español](diagnostico.md) · **English**

Each incident is saved in `C:\ProgramData\DockerWatchdog\incidents\<date>-incident\`. Start with `summary.txt`.

| File | What to look for |
| --- | --- |
| `summary.txt` | Automatic conclusions. They are hypotheses, not proof |
| `vm.txt` | Out of memory (`Killed process`), `hung_task` and disk errors |
| `tail-host-*.csv` | Whether memory was dropping before the failure |
| `tail-containers-*.csv` | Which container grew |
| `events.txt` | Backups, Windows Update and disk errors |
| `docker-logs\` | Recent Docker Desktop logs |

## Common causes and fixes

| Finding | Fix |
| --- | --- |
| The VM ran out of memory | Set `mem_limit` on each container and a cap in `.wslconfig` |
| Disk stalled around a backup | Change the schedule or exclude Docker's VHDX |
| Docker Desktop crashed | Check whether it matches an update |
| The VM answers nothing | Update WSL with `wsl --update` |

A memory limit per container is the best prevention: if one runs away, only that one goes down, not the whole VM.

```yaml
services:
  my-service:
    mem_limit: 2g
    memswap_limit: 2g
    restart: unless-stopped
```

See [wslconfig.example](../wslconfig.example) for a sample VM cap.
