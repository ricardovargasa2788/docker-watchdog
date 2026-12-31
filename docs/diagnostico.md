# Leer un diagnóstico

**Español** · [English](diagnostics.en.md)

Cada incidente queda en `C:\ProgramData\DockerWatchdog\incidents\<fecha>-incident\`. Empiece por `summary.txt`.

| Archivo | Qué buscar |
| --- | --- |
| `summary.txt` | Conclusiones automáticas. Son hipótesis, no pruebas |
| `vm.txt` | Falta de memoria (`Killed process`), `hung_task` y errores de disco |
| `tail-host-*.csv` | Si la memoria venía bajando antes de la falla |
| `tail-containers-*.csv` | Qué contenedor creció |
| `events.txt` | Respaldos, Windows Update y errores de disco |
| `docker-logs\` | Registros recientes de Docker Desktop |

## Causas frecuentes y qué hacer

| Hallazgo | Corrección |
| --- | --- |
| La VM se quedó sin memoria | Ponga `mem_limit` a cada contenedor y un tope en `.wslconfig` |
| Disco atascado cerca de un respaldo | Cambie el horario o excluya el VHDX de Docker |
| Docker Desktop se cerró por un error | Revise si coincide con una actualización |
| La VM no responde a nada | Actualice WSL con `wsl --update` |

El límite de memoria por contenedor es la mejor prevención: si uno se desboca, cae solo ese y no toda la VM.

```yaml
services:
  mi-servicio:
    mem_limit: 2g
    memswap_limit: 2g
    restart: unless-stopped
```

En [wslconfig.example](../wslconfig.example) hay un ejemplo de tope para la VM.
