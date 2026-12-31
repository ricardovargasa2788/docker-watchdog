# DockerWatchdog

Vigila Docker Desktop en Windows y lo recupera cuando se cuelga. Antes de reiniciar nada, guarda evidencia para encontrar la causa.

**Español** · [English](README.en.md)

## El problema

A veces Docker Desktop muestra los contenedores en verde, pero el motor ya no responde. En un equipo encendido 24/7 nadie lo nota hasta que un servicio falla.

## Qué hace

Cada 60 segundos consulta el motor de Docker. Tras 3 fallas seguidas guarda un diagnóstico y escala solo lo necesario:

| Nivel | Acción | Cuándo |
| --- | --- | --- |
| 0 | Reinicia un contenedor | El motor está bien, pero ese contenedor falla |
| 1 | Reinicia Docker Desktop | El motor no responde y la VM de WSL sí |
| 2 | `wsl --shutdown` y arranca Docker | La VM no responde o el nivel 1 no bastó |
| 3 | Reinicia Windows | Lo anterior no bastó. **Viene apagado** |

También registra memoria, disco y consumo por contenedor, para ver qué pasó antes de la falla.

## Así se ve

![Docker se cuelga de madrugada y el programa lo recupera](imagenes/recuperacion.gif)

*Es la salida real del programa con datos inventados.* Docker deja de responder a las 3:11; tras 3 fallas guarda un diagnóstico, reinicia Docker Desktop y todo vuelve.

## Qué gana

- Sus servicios vuelven solos, aunque se caigan de madrugada.
- Queda evidencia para encontrar la causa, no solo un reinicio.
- Puede recibir el aviso en Discord o ntfy.

**Qué esperar:** corre en segundo plano, sin ventanas. Lo que hace queda en `C:\ProgramData\DockerWatchdog\logs`.

## Protecciones

- El nivel 3 solo funciona con `AllowReboot = $true`, con un máximo de 2 reinicios cada 24 horas.
- Deja al menos 10 minutos entre reparaciones.
- `-DryRun` registra lo que haría, sin hacerlo.
- Se pausa creando el archivo `C:\ProgramData\DockerWatchdog\PAUSE`.
- Sus archivos quedan en una carpeta que solo un administrador puede modificar, porque la tarea corre con permisos elevados.

## Requisitos

- Windows con Docker Desktop sobre WSL2.
- Windows PowerShell 5.1 (viene con Windows).
- Una cuenta de administrador.
- Docker Desktop 4.37 o posterior, recomendado. En versiones anteriores, el programa cierra los procesos a la fuerza.

## Instalación

1. Descargue la [última versión](https://github.com/ricardovargasa2788/docker-watchdog/releases/latest/download/docker-watchdog.zip), y descomprímalo.
2. Abra PowerShell **como administrador** en esa carpeta.
3. Instale:

   ```powershell
   Set-ExecutionPolicy -Scope Process Bypass
   Unblock-File .\*.ps1
   .\Install-DockerWatchdog.ps1
   ```

4. Indique sus contenedores en la configuración:

   ```powershell
   notepad C:\ProgramData\DockerWatchdog\bin\watchdog.config.psd1
   ```

5. Pruebe sin cambiar nada:

   ```powershell
   & C:\ProgramData\DockerWatchdog\bin\DockerWatchdog.ps1 -Once -DryRun
   ```

6. Actívelo:

   ```powershell
   Start-ScheduledTask -TaskName DockerWatchdog
   ```

## Uso

```powershell
$dw = 'C:\ProgramData\DockerWatchdog\bin\DockerWatchdog.ps1'
& $dw -CollectDiagnostics       # guardar evidencia ahora
& $dw -Report -ReportDays 14    # resumen de los últimos 14 días
```

Para entender un diagnóstico y corregir la causa, vea [docs/diagnostico.md](docs/diagnostico.md).

Para quitarlo: `.\Install-DockerWatchdog.ps1 -Uninstall`

## Limitaciones

- **Esta versión para compartir aún no se ha probado en una PC real.** Se adaptó de la que uso en mi equipo. Empiece con `-DryRun`.
- Docker Desktop y esta tarea arrancan cuando el usuario **inicia sesión**. Tras un reinicio de Windows, nada vuelve hasta entonces.
- Asume los nombres y rutas normales de Docker Desktop. Se cambian en la configuración.

## Ayuda y seguridad

- ¿Un error o una idea? Abra un [issue](../../issues).
- Los diagnósticos pueden incluir registros de sus contenedores. **Revíselos antes de compartirlos.**
- Para reportar una vulnerabilidad, vea [SECURITY.md](SECURITY.md).

Los mensajes del programa y los comentarios del código están en español.

Vea qué cambió en cada versión en [CHANGELOG.md](CHANGELOG.md).

Hecho con ayuda de Claude (Anthropic). Licencia [MIT](LICENSE).
