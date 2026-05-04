#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Hanomi AI - one-time setup script.
    Run this ONCE on a fresh machine (as Administrator) before the first reboot.

.DESCRIPTION
    1. Creates C:\hanomi directory structure.
    2. Copies project files from the script's own directory to C:\hanomi.
    3. Downloads NSSM if not already present.
    4. Registers the HanomiWorker Python script as a Windows Service via NSSM.
    5. Registers startup.ps1 as a Scheduled Task that fires on every boot.
    6. Creates the Windows Event Log source used by startup.ps1.

.NOTES
    Run from the directory that contains all project files:
        cd C:\path\to\hanomi-infra
        .\install.ps1

    To uninstall everything:
        .\install.ps1 -Uninstall
#>

param(
    [switch]$Uninstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------------------
# Configuration - adjust paths if needed
# ---------------------------------------------------------------------------
$INSTALL_DIR     = "C:\hanomi"
$LOG_DIR         = "$INSTALL_DIR\logs"
$NSSM_DIR        = "$INSTALL_DIR\nssm"
$NSSM_EXE        = "$NSSM_DIR\nssm.exe"
$NSSM_DOWNLOAD   = "https://nssm.cc/release/nssm-2.24.zip"

$SVC_NAME        = "HanomiWorker"
$SVC_DISPLAY     = "Hanomi AI Worker"
$SVC_DESC        = "Consumes CAD processing tasks from RabbitMQ with CPU-aware throttling."

$TASK_NAME       = "HanomiStartup"

# Detect Python - prefer the version that has pika installed
$PYTHON_EXE = $null
foreach ($candidate in @(
    "$env:ProgramFiles\Python312\python.exe",
    "$env:ProgramFiles\Python311\python.exe",
    "$env:ProgramFiles\Python310\python.exe",
    "$env:LocalAppData\Programs\Python\Python312\python.exe",
    "$env:LocalAppData\Programs\Python\Python311\python.exe",
    "$env:LocalAppData\Programs\Python\Python310\python.exe"
)) {
    if (Test-Path $candidate) { $PYTHON_EXE = $candidate; break }
}
if (-not $PYTHON_EXE) {
    # Fall back to whatever 'python' resolves to in PATH
    $pythonCmd = Get-Command python -ErrorAction SilentlyContinue
    if ($pythonCmd) { $PYTHON_EXE = $pythonCmd.Source }
}
if (-not $PYTHON_EXE) {
    Write-Error "Python not found. Install Python 3.10+ and re-run this script."
    exit 1
}
Write-Host "Using Python: $PYTHON_EXE"

$WORKER_SCRIPT = "$INSTALL_DIR\worker.py"

# ---------------------------------------------------------------------------
# Helper functions
# ---------------------------------------------------------------------------
function Write-Step([string]$msg) {
    Write-Host "`n>>> $msg" -ForegroundColor Cyan
}

function Write-OK([string]$msg) {
    Write-Host "    [OK] $msg" -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# Uninstall path
# ---------------------------------------------------------------------------
if ($Uninstall) {
    Write-Step "Uninstalling Hanomi AI components..."

    # Stop + remove service
    $svc = Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue
    if ($svc) {
        if ($svc.Status -ne "Stopped") { Stop-Service -Name $SVC_NAME -Force }
        if (Test-Path $NSSM_EXE) {
            & $NSSM_EXE remove $SVC_NAME confirm
        } else {
            sc.exe delete $SVC_NAME | Out-Null
        }
        Write-OK "Service '$SVC_NAME' removed."
    }

    # Remove scheduled task
    $task = Get-ScheduledTask -TaskName $TASK_NAME -ErrorAction SilentlyContinue
    if ($task) {
        Unregister-ScheduledTask -TaskName $TASK_NAME -Confirm:$false
        Write-OK "Scheduled task '$TASK_NAME' removed."
    }

    Write-Host "`nUninstall complete. Files in $INSTALL_DIR were NOT deleted." -ForegroundColor Yellow
    exit 0
}

# ---------------------------------------------------------------------------
# Step 1: Create directory structure
# ---------------------------------------------------------------------------
Write-Step "Creating directory structure at $INSTALL_DIR ..."
foreach ($dir in @($INSTALL_DIR, $LOG_DIR, $NSSM_DIR)) {
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Write-OK "Created $dir"
    } else {
        Write-OK "$dir already exists"
    }
}

# ---------------------------------------------------------------------------
# Step 2: Copy project files
# ---------------------------------------------------------------------------
Write-Step "Copying project files to $INSTALL_DIR ..."
$SOURCE_DIR = $PSScriptRoot
$filesToCopy = @(
    "worker.py",
    "simulator.py",
    "startup.ps1",
    "docker-compose.yml",
    "requirements.txt"
)
$resolvedSource = (Resolve-Path $SOURCE_DIR).Path.TrimEnd('\')
$resolvedDest   = (Resolve-Path $INSTALL_DIR).Path.TrimEnd('\')
if ($resolvedSource -eq $resolvedDest) {
    Write-OK "Source and destination are the same directory ($INSTALL_DIR) - skipping copy."
} else {
    foreach ($f in $filesToCopy) {
        $src = Join-Path $SOURCE_DIR $f
        if (Test-Path $src) {
            Copy-Item -Path $src -Destination $INSTALL_DIR -Force
            Write-OK "Copied $f"
        } else {
            Write-Warning "    [SKIP] $f not found in $SOURCE_DIR"
        }
    }
}

# ---------------------------------------------------------------------------
# Step 3: Install Python dependencies
# ---------------------------------------------------------------------------
Write-Step "Installing Python dependencies (pika, psutil)..."
$reqFile = "$INSTALL_DIR\requirements.txt"
if (Test-Path $reqFile) {
    & $PYTHON_EXE -m pip install -r $reqFile --quiet
    Write-OK "Dependencies installed."
} else {
    & $PYTHON_EXE -m pip install pika psutil --quiet
    Write-OK "pika and psutil installed (requirements.txt not found, installed directly)."
}

# ---------------------------------------------------------------------------
# Step 4: Download NSSM
# ---------------------------------------------------------------------------
Write-Step "Setting up NSSM (Non-Sucking Service Manager)..."

if (Test-Path $NSSM_EXE) {
    Write-OK "NSSM already present at $NSSM_EXE"
} else {
    # Check if nssm is already on PATH (e.g. installed via Chocolatey)
    $nssmOnPath = Get-Command nssm -ErrorAction SilentlyContinue
    if ($nssmOnPath) {
        Copy-Item -Path $nssmOnPath.Source -Destination $NSSM_EXE -Force
        Write-OK "Copied nssm from PATH ($($nssmOnPath.Source)) to $NSSM_EXE"
    } else {
        # Try downloading
        Write-Host "    Downloading NSSM from $NSSM_DOWNLOAD ..."
        $zipPath = "$env:TEMP\nssm.zip"
        $downloaded = $false
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $NSSM_DOWNLOAD -OutFile $zipPath -UseBasicParsing
            $downloaded = $true
        } catch {
            Write-Warning "    Download failed: $_"
        }

        if ($downloaded -and (Test-Path $zipPath)) {
            $extracted = "$env:TEMP\nssm_extracted"
            Expand-Archive -Path $zipPath -DestinationPath $extracted -Force
            # The zip contains nssm-2.24\win64\nssm.exe (and win32)
            $nssmBin = Get-ChildItem -Path $extracted -Filter "nssm.exe" -Recurse |
                       Where-Object { $_.FullName -match "win64" } |
                       Select-Object -First 1
            if (-not $nssmBin) {
                $nssmBin = Get-ChildItem -Path $extracted -Filter "nssm.exe" -Recurse |
                           Select-Object -First 1
            }
            Copy-Item -Path $nssmBin.FullName -Destination $NSSM_EXE -Force
            Remove-Item $zipPath, $extracted -Recurse -Force -ErrorAction SilentlyContinue
            Write-OK "NSSM downloaded and extracted to $NSSM_EXE"
        } else {
            Write-Host ""
            Write-Host "  NSSM could not be downloaded automatically." -ForegroundColor Yellow
            Write-Host "  nssm.cc appears to be temporarily unavailable." -ForegroundColor Yellow
            Write-Host ""
            Write-Host "  To continue, install NSSM manually using ONE of these options:" -ForegroundColor Cyan
            Write-Host "    Option A (Chocolatey):  choco install nssm -y" -ForegroundColor Cyan
            Write-Host "    Option B (manual):      Download nssm-2.24.zip from https://nssm.cc/download" -ForegroundColor Cyan
            Write-Host "                            Extract win64\nssm.exe to: $NSSM_EXE" -ForegroundColor Cyan
            Write-Host ""
            Write-Host "  Then re-run: .\install.ps1" -ForegroundColor Cyan
            exit 1
        }
    }
}

# ---------------------------------------------------------------------------
# Step 5: Register HanomiWorker as a Windows Service
# ---------------------------------------------------------------------------
Write-Step "Registering '$SVC_NAME' Windows Service..."

$existingSvc = Get-Service -Name $SVC_NAME -ErrorAction SilentlyContinue
if ($existingSvc) {
    Write-Host "    Service already exists - updating configuration..."
    if ($existingSvc.Status -ne "Stopped") {
        Stop-Service -Name $SVC_NAME -Force
        Start-Sleep -Seconds 2
    }
    & $NSSM_EXE remove $SVC_NAME confirm | Out-Null
}

& $NSSM_EXE install $SVC_NAME $PYTHON_EXE $WORKER_SCRIPT
& $NSSM_EXE set $SVC_NAME DisplayName  $SVC_DISPLAY
& $NSSM_EXE set $SVC_NAME Description  $SVC_DESC
& $NSSM_EXE set $SVC_NAME AppDirectory $INSTALL_DIR
& $NSSM_EXE set $SVC_NAME AppStdout    "$LOG_DIR\worker-nssm.log"
& $NSSM_EXE set $SVC_NAME AppStderr    "$LOG_DIR\worker-nssm-error.log"
& $NSSM_EXE set $SVC_NAME AppRotateFiles  1          # enable log rotation
& $NSSM_EXE set $SVC_NAME AppRotateOnline 1          # rotate while service is running
& $NSSM_EXE set $SVC_NAME AppRotateSeconds 86400     # rotate daily
& $NSSM_EXE set $SVC_NAME AppRotateBytes  10485760   # also rotate at 10 MB

# Restart policy: restart after 5s on any failure
& $NSSM_EXE set $SVC_NAME AppExit Default Restart
& $NSSM_EXE set $SVC_NAME AppRestartDelay 5000

# Service start type: manual - startup.ps1 starts it after RabbitMQ is ready.
# Do NOT set to Automatic or the service may start before RabbitMQ is up.
& $NSSM_EXE set $SVC_NAME Start SERVICE_DEMAND_START

Write-OK "Service '$SVC_NAME' registered (start type: Manual - started by startup.ps1)."

# ---------------------------------------------------------------------------
# Step 6: Register HanomiStartup Scheduled Task
# ---------------------------------------------------------------------------
Write-Step "Registering '$TASK_NAME' Scheduled Task..."

$existingTask = Get-ScheduledTask -TaskName $TASK_NAME -ErrorAction SilentlyContinue
if ($existingTask) {
    Unregister-ScheduledTask -TaskName $TASK_NAME -Confirm:$false
    Write-Host "    Removed existing task - re-registering..."
}

$action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument "-NonInteractive -ExecutionPolicy Bypass -File `"$INSTALL_DIR\startup.ps1`""

$trigger = New-ScheduledTaskTrigger -AtStartup

$settings = New-ScheduledTaskSettingsSet `
    -ExecutionTimeLimit    (New-TimeSpan -Minutes 15) `
    -MultipleInstances     IgnoreNew `
    -RestartCount          2 `
    -RestartInterval       (New-TimeSpan -Minutes 1)

# Run as SYSTEM so the task fires before any user logs in
$principal = New-ScheduledTaskPrincipal `
    -UserId    "SYSTEM" `
    -LogonType ServiceAccount `
    -RunLevel  Highest

Register-ScheduledTask `
    -TaskName  $TASK_NAME `
    -Action    $action `
    -Trigger   $trigger `
    -Settings  $settings `
    -Principal $principal `
    -Force | Out-Null

Write-OK "Scheduled task '$TASK_NAME' registered (runs at boot as SYSTEM)."

# ---------------------------------------------------------------------------
# Step 7: Register Windows Event Log source
# ---------------------------------------------------------------------------
Write-Step "Registering Windows Event Log source 'HanomiStartup'..."
try {
    if (-not [System.Diagnostics.EventLog]::SourceExists("HanomiStartup")) {
        New-EventLog -LogName Application -Source "HanomiStartup"
        Write-OK "Event log source created."
    } else {
        Write-OK "Event log source already exists."
    }
} catch {
    Write-Warning "    Could not register event log source: $_  (non-fatal)"
}

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
Write-Host "`n" + ("=" * 60) -ForegroundColor Green
Write-Host "  Hanomi AI installation COMPLETE." -ForegroundColor Green
Write-Host ("=" * 60) -ForegroundColor Green
Write-Host ""
Write-Host "Next steps:"
Write-Host "  1. Make sure Docker Desktop is installed and you can run 'docker info'."
Write-Host "  2. Reboot to test the full startup sequence, OR run startup.ps1 manually:"
Write-Host "     powershell -ExecutionPolicy Bypass -File C:\hanomi\startup.ps1"
Write-Host ""
Write-Host "  Logs:           $LOG_DIR"
Write-Host "  RabbitMQ UI:    http://localhost:15672  (guest / guest)"
Write-Host "  Services:       services.msc - '$SVC_DISPLAY'"
Write-Host "  Scheduled task: Task Scheduler - '$TASK_NAME'"
Write-Host ""
