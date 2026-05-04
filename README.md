# Hanomi AI - Infrastructure Assignment

Automatic startup orchestration for Windows machines. On every boot, Docker, RabbitMQ, and the worker service come up in the correct order with no human intervention. Messages are never lost across reboots.

---

## Prerequisites

- Windows 10/11 or Windows Server 2019+
- [Docker Desktop for Windows](https://www.docker.com/products/docker-desktop/)
- Python 3.10+
- Administrator access

---

## Setup (run once)

Open **PowerShell as Administrator**:

```powershell
Set-ExecutionPolicy RemoteSigned -Scope CurrentUser
cd C:\path\to\hanomi-infra
.\install.ps1
```

This copies files to `C:\hanomi\`, installs Python deps, downloads NSSM, registers the `HanomiWorker` Windows Service, and registers the `HanomiStartup` Scheduled Task to run at every boot.

To uninstall: `.\install.ps1 -Uninstall`

---

## Files

| File | Purpose |
|---|---|
| `install.ps1` | One-time setup |
| `startup.ps1` | Boot orchestrator (runs automatically at every boot) |
| `worker.py` | RabbitMQ consumer with CPU throttling |
| `simulator.py` | Sends N test messages to the queue |
| `docker-compose.yml` | RabbitMQ container |
| `requirements.txt` | Python dependencies (`pika`, `psutil`) |

---

## Reboot test (200 messages)

**1. Pre-load the queue:**

```powershell
cd C:\hanomi
python simulator.py --count 200 --rate 5
```

Confirm 200 messages at `http://localhost:15672` (guest / guest) under queue `hanomi_tasks`.

**2. Reboot:**

```powershell
Restart-Computer
```

**3. After reboot, verify:**

- `C:\hanomi\logs\` - startup and worker logs show all phases completing and 200 messages acked
- `http://localhost:15672` - queue drained to 0
- Paint, browser, and Docker Desktop UI open automatically (Phase 4 visual check)

---

## Run manually (without rebooting)

```powershell
powershell -ExecutionPolicy Bypass -File C:\hanomi\startup.ps1
```

---

## How it works

On every boot, `startup.ps1` runs as SYSTEM via a Scheduled Task and sequences four phases:

1. **Docker** - polls `docker info` with exponential backoff until the daemon is ready
2. **RabbitMQ** - runs `docker compose up`, then checks TCP port 5672 + `rabbitmq-diagnostics ping`
3. **HanomiWorker** - starts the Windows Service only after RabbitMQ is confirmed healthy
4. **Visual check** - opens Paint, a browser, and Docker Desktop UI

The worker uses `prefetch_count=1` and manual acks so any message in-flight during a crash is automatically requeued. The queue and messages are durable (persisted to disk via a named Docker volume), so nothing is lost across reboots.

If CPU exceeds 75%, the worker pauses before fetching the next message to avoid competing with other workloads.

---

## Environment variables (worker)

| Variable | Default | Description |
|---|---|---|
| `RABBITMQ_HOST` | `localhost` | Broker host |
| `RABBITMQ_PORT` | `5672` | Broker port |
| `HANOMI_QUEUE` | `hanomi_tasks` | Queue name |
| `CPU_THRESHOLD` | `75` | CPU % above which worker pauses |
| `WORKER_LOG_DIR` | `C:\hanomi\logs` | Log directory |

---

## Event log

`startup.ps1` writes to Windows Event Log (source: `HanomiStartup`):

| Event ID | Meaning |
|---|---|
| 1000 | Startup completed successfully |
| 1001 | Docker never became ready |
| 1002 | RabbitMQ never became healthy |

View in `eventvwr.msc` → Windows Logs → Application.
