import logging
import os
import signal
import sys
import time

import pika
import psutil

# ---------------------------------------------------------------------------
# Configuration — override via environment variables if needed
# ---------------------------------------------------------------------------
RABBITMQ_HOST   = os.environ.get("RABBITMQ_HOST", "localhost")
RABBITMQ_PORT   = int(os.environ.get("RABBITMQ_PORT", "5672"))
RABBITMQ_USER   = os.environ.get("RABBITMQ_USER", "guest")
RABBITMQ_PASS   = os.environ.get("RABBITMQ_PASS", "guest")
QUEUE_NAME      = os.environ.get("HANOMI_QUEUE", "hanomi_tasks")
CPU_THRESHOLD   = int(os.environ.get("CPU_THRESHOLD", "75"))
RECONNECT_DELAY = int(os.environ.get("RECONNECT_DELAY", "5"))   # seconds
LOG_DIR     = os.environ.get("WORKER_LOG_DIR", r"C:\hanomi\logs")

# Build a timestamped log filename so each service start gets its own file.
_start_ts = __import__("datetime").datetime.now().strftime("%Y-%m-%d_%H-%M-%S")
LOG_FILE   = os.path.join(LOG_DIR, f"worker_{_start_ts}.log")

# ---------------------------------------------------------------------------
# Logging setup
# ---------------------------------------------------------------------------
log_format = "%(asctime)s  [%(levelname)s]  %(message)s"
date_format = "%Y-%m-%d %H:%M:%S"

handlers: list[logging.Handler] = [logging.StreamHandler(sys.stdout)]

# File handler — create directory if it does not exist yet
try:
    if not os.path.exists(LOG_DIR):
        os.makedirs(LOG_DIR, exist_ok=True)
    handlers.append(logging.FileHandler(LOG_FILE, encoding="utf-8"))
except OSError as exc:
    # Running outside Windows (e.g. dev/test on Linux) — skip file handler
    print(f"[WARN] Could not create log file {LOG_FILE}: {exc}. Logging to stdout only.")

logging.basicConfig(level=logging.INFO, format=log_format, datefmt=date_format,
                    handlers=handlers)
log = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Graceful shutdown flag
# ---------------------------------------------------------------------------
_shutdown = False

def _handle_signal(signum, frame):
    global _shutdown
    log.info(f"Received signal {signum}. Shutting down gracefully...")
    _shutdown = True

signal.signal(signal.SIGTERM, _handle_signal)
signal.signal(signal.SIGINT, _handle_signal)


# ---------------------------------------------------------------------------
# CPU throttle helper
# ---------------------------------------------------------------------------
def wait_for_cpu_headroom() -> None:
    """Block until CPU utilisation drops below CPU_THRESHOLD."""
    while not _shutdown:
        # interval=1 means psutil samples over 1 second — more accurate than 0
        cpu = psutil.cpu_percent(interval=1)
        if cpu < CPU_THRESHOLD:
            return
        log.info(
            f"CPU at {cpu:.1f}% (threshold {CPU_THRESHOLD}%). "
            f"Pausing before next message..."
        )
        time.sleep(5)


# ---------------------------------------------------------------------------
# RabbitMQ connection helper (retries forever until shutdown)
# ---------------------------------------------------------------------------
def get_connection() -> pika.BlockingConnection:
    """Return a live BlockingConnection, retrying on failure."""
    credentials = pika.PlainCredentials(RABBITMQ_USER, RABBITMQ_PASS)
    params = pika.ConnectionParameters(
        host=RABBITMQ_HOST,
        port=RABBITMQ_PORT,
        credentials=credentials,
        # Heartbeat keeps the connection alive through long CPU backoff periods.
        heartbeat=600,
        # How long to wait for the broker to respond during connection setup.
        blocked_connection_timeout=300,
    )
    while not _shutdown:
        try:
            conn = pika.BlockingConnection(params)
            log.info(f"Connected to RabbitMQ at {RABBITMQ_HOST}:{RABBITMQ_PORT}")
            return conn
        except Exception as exc:
            log.warning(
                f"RabbitMQ connection failed: {exc}. "
                f"Retrying in {RECONNECT_DELAY}s..."
            )
            time.sleep(RECONNECT_DELAY)

    # Reached only if _shutdown was set while retrying
    log.info("Shutdown requested while waiting for RabbitMQ. Exiting.")
    sys.exit(0)


# ---------------------------------------------------------------------------
# Message callback
# ---------------------------------------------------------------------------
def on_message(
    channel: pika.channel.Channel,
    method: pika.spec.Basic.Deliver,
    properties: pika.spec.BasicProperties,
    body: bytes,
) -> None:
    """
    Called by pika for each delivered message.

    Order of operations:
      1. Wait for CPU headroom  (do NOT ack yet — message stays safe in broker)
      2. Process the message
      3. basic_ack — only now does the broker discard it

    If the process dies between delivery and ack the broker requeues the
    message automatically.
    """
    delivery_tag = method.delivery_tag
    message_text = body.decode(errors="replace")

    log.info(f"Received  tag={delivery_tag}  body={message_text!r}")

    # --- CPU throttle (BEFORE ack) ---
    wait_for_cpu_headroom()

    if _shutdown:
        # Nack without requeue=False so the message goes back to the queue
        channel.basic_nack(delivery_tag=delivery_tag, requeue=True)
        log.info(f"Nacked tag={delivery_tag} (shutdown in progress, requeued).")
        return

    # --- Actual processing ---
    try:
        # TODO: replace this with real CAD processing logic
        log.info(f"Processing tag={delivery_tag} ...")
        time.sleep(0.1)   # simulate CPU work
        log.info(f"Processed  tag={delivery_tag}")
    except Exception as exc:
        # Processing failed — nack and requeue so it is not lost
        log.error(f"Processing FAILED for tag={delivery_tag}: {exc}. Requeuing.")
        channel.basic_nack(delivery_tag=delivery_tag, requeue=True)
        return

    # --- Acknowledge ONLY after successful processing ---
    channel.basic_ack(delivery_tag=delivery_tag)
    log.info(f"Acked      tag={delivery_tag}")


# ---------------------------------------------------------------------------
# Main consumer loop
# ---------------------------------------------------------------------------
def run() -> None:
    log.info("HanomiWorker starting up.")
    log.info(
        f"Config: queue={QUEUE_NAME!r}  host={RABBITMQ_HOST}:{RABBITMQ_PORT}  "
        f"cpu_threshold={CPU_THRESHOLD}%"
    )

    while not _shutdown:
        conn = None
        try:
            conn = get_connection()
            channel = conn.channel()

            # Declare queue as durable so it survives broker restarts.
            # delivery_mode=2 (persistent) on the producer side ensures
            # messages survive too.
            channel.queue_declare(queue=QUEUE_NAME, durable=True)

            # prefetch_count=1: receive one message at a time.
            # The broker does not send the next one until this one is acked.
            channel.basic_qos(prefetch_count=1)

            channel.basic_consume(
                queue=QUEUE_NAME,
                on_message_callback=on_message,
                auto_ack=False,   # manual acks only
            )

            log.info(f"Waiting for messages on queue {QUEUE_NAME!r}. CTRL+C to stop.")
            channel.start_consuming()

        except pika.exceptions.ConnectionClosedByBroker as exc:
            log.warning(f"Connection closed by broker: {exc}. Reconnecting...")
        except pika.exceptions.AMQPChannelError as exc:
            log.error(f"AMQP channel error (non-recoverable): {exc}. Reconnecting...")
        except pika.exceptions.AMQPConnectionError as exc:
            log.warning(f"AMQP connection error: {exc}. Reconnecting in {RECONNECT_DELAY}s...")
            time.sleep(RECONNECT_DELAY)
        except Exception as exc:
            log.error(f"Unexpected error: {exc}. Reconnecting in {RECONNECT_DELAY}s...")
            time.sleep(RECONNECT_DELAY)
        finally:
            if conn and not conn.is_closed:
                try:
                    conn.close()
                except Exception:
                    pass

    log.info("HanomiWorker shut down cleanly.")


if __name__ == "__main__":
    run()
