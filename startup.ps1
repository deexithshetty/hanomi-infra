#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Hanomi AI - Windows startup orchestration script.
    Registered as a Scheduled Task to run at every boot.

.DESCRIPTION
    Phase 1: Wait for Docker Desktop daemon (genuine readiness via 'docker info').
    Phase 2: Bring up RabbitMQ container and wait until it accepts AMQP connections.
    Phase 3: Start the HanomiWorker Windows Service.
    Phase 4: Open Paint, browser, and Docker Desktop UI for visual health check.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
$HANOMI_DIR       = "C:\hanomi"
$LOG_DIR          = "$HANOMI_DIR\logs"
$TIMESTAMP        = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
$LOG_FILE         = "$LOG_DIR\startup_$TIMESTAMP.log"
$COMPOSE_FILE     = "$HANOMI_DIR\docker-compose.yml"
$WORKER_SVC_NAME  = "HanomiWorker"

$DOCKER_MAX_RETRIES = 30    # up to ~10 minutes total with backoff
$DOCKER_BACKOFF_MAX = 30    # cap individual sleep at 30s

$RMQ_MAX_RETRIES    = 40    # up to ~2 minutes at 3s intervals
$RMQ_RETRY_SLEEP    = 3
$RMQ_PORT           = 5672
$RMQ_HOST           = "localhost"

# ---------------------------------------------------------------------------
# Logging helper
# ---------------------------------------------------------------------------
function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $line = "$timestamp  [$Level]  $Message"
    Write-Host $line
    Add-Content -Path $LOG_FILE -Value $line -Encoding UTF8
}

# ---------------------------------------------------------------------------
# Ensure log directory exists
# ---------------------------------------------------------------------------
if (-not (Test-Path $LOG_DIR)) {
    New-Item -ItemType Directory -Path $LOG_DIR -Force | Out-Null
}
Write-Log "========================================================"
Write-Log "Hanomi startup sequence initiated."
Write-Log "========================================================"

# ---------------------------------------------------------------------------
# Phase 1: Wait for Docker Desktop daemon
# ---------------------------------------------------------------------------
Write-Log "Phase 1: Waiting for Docker daemon to become ready..."

$attempt = 0
$dockerReady = $false

while ($attempt -lt $DOCKER_MAX_RETRIES) {
    $attempt++

    # Launch Docker Desktop if it is not running at all
    $dockerDesktopExe = "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
    $dockerProcess = Get-Process -Name "Docker Desktop" -ErrorAction SilentlyContinue
    if (-not $dockerProcess -and (Test-Path $dockerDesktopExe)) {
        Write-Log "Docker Desktop not running - launching it now."
        Start-Process -FilePath $dockerDesktopExe -WindowStyle Minimized
    }

    # 'docker info' exits 0 only when the daemon socket is live.
    # Run via cmd /c to avoid PowerShell's error stream interception,
    # and set DOCKER_HOST explicitly to the Desktop-managed named pipe.
    $output = $null
    $env:DOCKER_HOST = "npipe:////./pipe/docker_engine"
    try { $output = & docker info 2>&1 } catch { $output = $_ }
    $dockerExit = $LASTEXITCODE
    if ($dockerExit -eq 0) {
        Write-Log "Docker daemon is ready. (attempt $attempt)"
        $dockerReady = $true
        break
    }

    # Exponential backoff, capped at $DOCKER_BACKOFF_MAX seconds
    $sleep = [Math]::Min(5 * $attempt, $DOCKER_BACKOFF_MAX)
    Write-Log "Docker not ready (attempt $attempt / $DOCKER_MAX_RETRIES). Next check in ${sleep}s..." -Level "WARN"
    Start-Sleep -Seconds $sleep
}

if (-not $dockerReady) {
    Write-Log "FATAL: Docker daemon never became ready after $DOCKER_MAX_RETRIES attempts. Aborting." -Level "ERROR"
    # Write to Windows Event Log so ops monitoring can alert on it
    try {
        if (-not [System.Diagnostics.EventLog]::SourceExists("HanomiStartup")) {
            New-EventLog -LogName Application -Source "HanomiStartup"
        }
        Write-EventLog -LogName Application -Source "HanomiStartup" -EntryType Error `
            -EventId 1001 -Message "Hanomi startup FAILED: Docker daemon never became ready."
    } catch { <# ignore if event log write fails #> }
    exit 1
}

# ---------------------------------------------------------------------------
# Phase 2: Bring up RabbitMQ and wait for AMQP readiness
# ---------------------------------------------------------------------------
Write-Log "Phase 2: Starting RabbitMQ container..."

$composeOutput = $null
try { $composeOutput = & docker compose -f $COMPOSE_FILE up -d rabbitmq 2>&1 } catch { $composeOutput = $_ }
Write-Log "docker compose output: $composeOutput"

Write-Log "Waiting for RabbitMQ to accept connections on port $RMQ_PORT..."

$rmqReady = $false
for ($i = 1; $i -le $RMQ_MAX_RETRIES; $i++) {
    # Step A: TCP port check (fast)
    $tcpCheck = Test-NetConnection -ComputerName $RMQ_HOST -Port $RMQ_PORT -WarningAction SilentlyContinue
    if ($tcpCheck.TcpTestSucceeded) {
        # Step B: AMQP banner check - port open does not always mean broker is ready
        # Ask the container's rabbitmq-diagnostics for a health signal
        $diagOutput = $null
        try { $diagOutput = & docker exec rabbitmq rabbitmq-diagnostics ping 2>&1 } catch { $diagOutput = $_ }
        if ($LASTEXITCODE -eq 0) {
            Write-Log "RabbitMQ is healthy (port + diagnostics OK) after $i attempts."
            $rmqReady = $true
            break
        }
        Write-Log "RabbitMQ port open but broker not yet healthy (attempt $i). Waiting ${RMQ_RETRY_SLEEP}s..." -Level "WARN"
    } else {
        Write-Log "RabbitMQ port not open yet (attempt $i / $RMQ_MAX_RETRIES). Waiting ${RMQ_RETRY_SLEEP}s..." -Level "WARN"
    }
    Start-Sleep -Seconds $RMQ_RETRY_SLEEP
}

if (-not $rmqReady) {
    Write-Log "FATAL: RabbitMQ never became healthy after $RMQ_MAX_RETRIES attempts. Aborting." -Level "ERROR"
    try {
        Write-EventLog -LogName Application -Source "HanomiStartup" -EntryType Error `
            -EventId 1002 -Message "Hanomi startup FAILED: RabbitMQ never became healthy."
    } catch { <# ignore #> }
    exit 1
}

# ---------------------------------------------------------------------------
# Phase 3: Start the HanomiWorker Windows Service
# ---------------------------------------------------------------------------
Write-Log "Phase 3: Starting $WORKER_SVC_NAME service..."

$svc = Get-Service -Name $WORKER_SVC_NAME -ErrorAction SilentlyContinue
if (-not $svc) {
    Write-Log "FATAL: Service '$WORKER_SVC_NAME' is not registered. Run install.ps1 first." -Level "ERROR"
    exit 1
}

if ($svc.Status -eq "Running") {
    Write-Log "$WORKER_SVC_NAME is already running. Skipping start."
} else {
    try {
        Start-Service -Name $WORKER_SVC_NAME
        Write-Log "$WORKER_SVC_NAME service started successfully."
    } catch {
        Write-Log "FATAL: Failed to start $WORKER_SVC_NAME - $($_.Exception.Message)" -Level "ERROR"
        exit 1
    }
}

# ---------------------------------------------------------------------------
# Phase 4: Open UI apps for visual verification
# ---------------------------------------------------------------------------
Write-Log "Phase 4: Opening UI applications for visual health check..."

# Paint - simple proof the user session is usable
Start-Process -FilePath "mspaint"

# Default browser
$browserPath = (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\Shell\Associations\UrlAssociations\https\UserChoice" `
    -ErrorAction SilentlyContinue).ProgId
try {
    # Try msedge first, fall back to generic start
    $edgeExe = "$env:ProgramFiles (x86)\Microsoft\Edge\Application\msedge.exe"
    $chromeExe = "$env:ProgramFiles\Google\Chrome\Application\chrome.exe"
    if (Test-Path $edgeExe) {
        Start-Process -FilePath $edgeExe
    } elseif (Test-Path $chromeExe) {
        Start-Process -FilePath $chromeExe
    } else {
        Start-Process "https://localhost:15672"  # RabbitMQ management UI
    }
} catch {
    Write-Log "Browser launch failed (non-fatal): $($_.Exception.Message)" -Level "WARN"
}

# Docker Desktop UI
$dockerDesktopExe = "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
if (Test-Path $dockerDesktopExe) {
    Start-Process -FilePath $dockerDesktopExe
}

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
Write-Log "========================================================"
Write-Log "Hanomi startup sequence COMPLETE."
Write-Log "========================================================"

try {
    Write-EventLog -LogName Application -Source "HanomiStartup" -EntryType Information `
        -EventId 1000 -Message "Hanomi startup completed successfully."
} catch { <# ignore #> }

exit 0
