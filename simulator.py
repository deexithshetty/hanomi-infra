"""
simulator.py — Hanomi AI load simulator.

Publishes N messages to the RabbitMQ queue at a configurable rate.
Use this to pre-load the queue before a reboot test, or to stress-test
the worker's CPU throttling behaviour.

Usage examples:
    # Send 200 messages at 5 msg/s (default for reboot test)
    python simulator.py

    # Send 500 messages at 10 msg/s with a custom prefix
    python simulator.py --count 500 --rate 10 --prefix "cad-job"

    # Dry-run: print what would be sent without connecting
    python simulator.py --dry-run
"""
import argparse
import logging
import os
import sys
import time

import pika

# ---------------------------------------------------------------------------
# CLI arguments
# ---------------------------------------------------------------------------
parser = argparse.ArgumentParser(
    description="Publish test messages to the Hanomi RabbitMQ queue.",
    formatter_class=argparse.ArgumentDefaultsHelpFormatter,
)
parser.add_argument("--host",    default=os.environ.get("RABBITMQ_HOST", "localhost"),
                    help="RabbitMQ hostname")
parser.add_argument("--port",    type=int, default=int(os.environ.get("RABBITMQ_PORT", "5672")),
                    help="RabbitMQ AMQP port")
parser.add_argument("--user",    default=os.environ.get("RABBITMQ_USER", "guest"),
                    help="RabbitMQ username")
parser.add_argument("--password", default=os.environ.get("RABBITMQ_PASS", "guest"),
                    help="RabbitMQ password")
parser.add_argument("--queue",   default=os.environ.get("HANOMI_QUEUE", "hanomi_tasks"),
                    help="Target queue name")
parser.add_argument("--count",   type=int, default=200,
                    help="Number of messages to send")
parser.add_argument("--rate",    type=float, default=5.0,
                    help="Messages per second")
parser.add_argument("--prefix",  default="task",
                    help="Message body prefix (body = '<prefix>-<seq>')")
parser.add_argument("--dry-run", action="store_true",
                    help="Print messages without actually publishing")
args = parser.parse_args()

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s  [%(levelname)s]  %(message)s",
    datefmt="%Y-%m-%d %H:%M:%S",
    handlers=[logging.StreamHandler(sys.stdout)],
)
log = logging.getLogger(__name__)

# ---------------------------------------------------------------------------
# Validate arguments
# ---------------------------------------------------------------------------
if args.count < 1:
    log.error("--count must be >= 1")
    sys.exit(1)

if args.rate <= 0:
    log.error("--rate must be > 0")
    sys.exit(1)

interval = 1.0 / args.rate   # seconds between publishes

# ---------------------------------------------------------------------------
# Dry-run mode
# ---------------------------------------------------------------------------
if args.dry_run:
    log.info(f"DRY RUN — would send {args.count} messages to queue {args.queue!r} "
             f"at {args.rate} msg/s")
    for i in range(1, args.count + 1):
        log.info(f"  [DRY] {args.prefix}-{i:04d}")
    sys.exit(0)

# ---------------------------------------------------------------------------
# Connect to RabbitMQ
# ---------------------------------------------------------------------------
log.info(f"Connecting to RabbitMQ at {args.host}:{args.port} ...")
try:
    credentials = pika.PlainCredentials(args.user, args.password)
    conn = pika.BlockingConnection(
        pika.ConnectionParameters(
            host=args.host,
            port=args.port,
            credentials=credentials,
            heartbeat=60,
        )
    )
    channel = conn.channel()
except Exception as exc:
    log.error(f"Failed to connect to RabbitMQ: {exc}")
    sys.exit(1)

# Declare the queue as durable — matches what the worker expects.
# Safe to call even if the queue already exists.
channel.queue_declare(queue=args.queue, durable=True)
log.info(f"Queue {args.queue!r} ready.")

# ---------------------------------------------------------------------------
# Publish messages
# ---------------------------------------------------------------------------
log.info(
    f"Sending {args.count} messages to {args.queue!r} "
    f"at {args.rate:.1f} msg/s (interval={interval:.3f}s) ..."
)

sent = 0
start_time = time.monotonic()

for i in range(1, args.count + 1):
    body = f"{args.prefix}-{i:04d}"
    try:
        channel.basic_publish(
            exchange="",
            routing_key=args.queue,
            body=body.encode(),
            properties=pika.BasicProperties(
                # delivery_mode=2 → message is persisted to disk by the broker.
                # Combined with a durable queue this ensures messages survive
                # a RabbitMQ restart.
                delivery_mode=2,
            ),
        )
        sent += 1
        log.info(f"Sent [{sent:>{len(str(args.count))}}/{args.count}]  {body!r}")
    except Exception as exc:
        log.error(f"Failed to publish message {i}: {exc}")
        break

    # Rate limiting — sleep for the remaining fraction of the interval
    elapsed = time.monotonic() - start_time
    expected = i * interval
    remaining = expected - elapsed
    if remaining > 0:
        time.sleep(remaining)

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
total_time = time.monotonic() - start_time
actual_rate = sent / total_time if total_time > 0 else 0.0

log.info("=" * 60)
log.info(f"Done.  Sent {sent}/{args.count} messages in {total_time:.1f}s "
         f"({actual_rate:.1f} msg/s actual).")
log.info(f"Queue {args.queue!r} now has {sent} ready-to-consume messages.")
log.info("=" * 60)

conn.close()
