@{
    # =====================================================================
    #  DockerWatchdog - configuración
    #  Archivo de datos de PowerShell (solo literales; no ejecuta código).
    # =====================================================================

    # --- Ciclo de chequeo ------------------------------------------------
    CheckIntervalSec          = 60    # cada cuánto se revisa el engine
    FailuresBeforeAction      = 3     # fallos CONSECUTIVOS del engine antes de remediar (3 x 60s = ~3 min)
    CommandTimeoutSec         = 25    # timeout para docker info / docker ps / wsl -l
    VmExecTimeoutSec          = 40    # timeout para comandos dentro de la VM (dmesg, /proc)
    RecoveryWaitSec           = 300   # cuánto esperar a que el engine vuelva tras una acción
    EscalationWindowMin       = 30    # si vuelve a fallar dentro de esta ventana, se sube de nivel
    MinMinutesBetweenActions  = 10    # nunca dos remediaciones más seguidas que esto
    StartupGraceSec           = 180   # espera inicial si la máquina arrancó hace < 10 min

    # --- Contenedores que DEBEN estar corriendo ---------------------------
    ExpectedContainers = @(
        # 'nginx', 'postgres'
    )
    ContainerFailuresBeforeRestart = 3     # ciclos con el contenedor caído/unhealthy antes de reiniciarlo
    ContainerRestartCooldownMin    = 15

    # --- Chequeos HTTP (opcional) -----------------------------------------
    # Container = contenedor a reiniciar si el endpoint falla con el engine SANO.
    # Container = '' -> solo informativo (p.ej. un programa nativo de Windows).
    # Cualquier respuesta HTTP < 500 cuenta como viva (401/302 incluidos).
    # Usa HTTP plano: HTTPS con certificado autofirmado se cuenta como fallo.
    HttpChecks = @(
        # @{ Name = 'mi-web'; Url = 'http://127.0.0.1:8080/'; Container = 'nginx' }
    )
    HttpFailuresBeforeAction = 3

    # --- Alertas tempranas (muestreo periódico mientras todo está sano) ----
    MetricsIntervalMin       = 5
    WarnVmMemAvailPct        = 5     # MemAvailable de la VM por debajo de este % -> alerta + snapshot
    WarnPsiMemFull60         = 10    # PSI memory 'full' avg60 (% del tiempo con TODO bloqueado por memoria)
    WarnPsiIoFull60          = 25    # PSI io 'full' avg60
    WarnHostAvailPct         = 10    # RAM disponible del host
    PreIncidentSnapshotMin   = 120   # máx. 1 snapshot preventivo cada N minutos

    # --- Reinicio de la máquina (último recurso) ---------------------------
    AllowReboot              = $false   # póngalo en $true solo después de probar con -DryRun
    MaxRebootsPer24h         = 2
    MinUptimeBeforeRebootMin = 30    # evita bucles de reinicio
    RebootDelaySec           = 120   # 'shutdown /a' cancela durante este tiempo

    # --- Rutas / nombres ----------------------------------------------------
    DockerDesktopExe   = 'C:\Program Files\Docker\Docker\Docker Desktop.exe'
    DataRoot           = 'C:\ProgramData\DockerWatchdog'
    WslDistro          = 'docker-desktop'
    VmProcessNames     = @('vmmemWSL')   # proceso host de la VM de WSL2
    EventLookbackHours = 3

    # --- Retención ------------------------------------------------------------
    LogRetentionDays      = 30
    IncidentRetentionDays = 90

    # --- Notificaciones (opcional; deja vacío para desactivar) ----------------
    DiscordWebhookUrl = ''
    NtfyUrl           = ''      # p.ej. 'https://ntfy.sh/<topico-largo-y-aleatorio>'
    AlertThrottleMin  = 30

    # --- Modo simulación: registra lo que HARÍA sin ejecutar acciones ----------
    DryRun = $false
}
