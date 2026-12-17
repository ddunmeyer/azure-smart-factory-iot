"""IoT device simulator: send telemetry events to Event Hubs.

Examples
  python eh_send.py                       # 1 round of readings for 3 devices (random temps)
  python eh_send.py --rounds 5 --delay 2  # 5 rounds, 2 s apart
  python eh_send.py --device pump-101 --temp 74.2   # one NORMAL reading
  python eh_send.py --device pump-101 --temp 88     # WARNING alert
  python eh_send.py --device pump-101 --temp 97.5   # CRITICAL alert
  python eh_send.py --bad                 # one malformed event (not JSON)
"""
import argparse
import json
import random
import time
from datetime import datetime, timezone

from azure.eventhub import EventData, EventHubProducerClient

from config import require

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--device", help="single device id (default: pump-101, pump-102, motor-500)")
p.add_argument("--temp", type=float, help="fixed temperature (default: random 60-100)")
p.add_argument("--rounds", type=int, default=1)
p.add_argument("--delay", type=float, default=1.0, help="seconds between rounds")
p.add_argument("--bad", action="store_true", help="send one malformed event")
args = p.parse_args()

conn = require("EVENTHUB_CONNECTION_STR")
hub = require("EVENTHUB_NAME")
devices = [args.device] if args.device else ["pump-101", "pump-102", "motor-500"]


def reading(device_id):
    return {
        "deviceId": device_id,
        "temperature": args.temp if args.temp is not None else round(random.uniform(60, 100), 1),
        "pressure": round(random.uniform(90, 130), 1),
        "vibration": round(random.uniform(1, 10), 1),
        "rpm": random.randint(2200, 3200),
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }


producer = EventHubProducerClient.from_connection_string(conn, eventhub_name=hub)
with producer:
    print(f"Connected to Event Hub '{hub}', partitions: {producer.get_partition_ids()}")
    if args.bad:
        batch = producer.create_batch()
        batch.add(EventData("this-is-not-json {temperature: hot}"))
        producer.send_batch(batch)
        print("SENT 1 malformed event")
    else:
        for r in range(args.rounds):
            for device_id in devices:
                # Same partition key -> same partition -> per-device ordering is preserved.
                batch = producer.create_batch(partition_key=device_id)
                body = reading(device_id)
                batch.add(EventData(json.dumps(body)))
                producer.send_batch(batch)
                print(f"SENT round {r + 1} key={device_id}: {json.dumps(body)}")
            if r < args.rounds - 1:
                time.sleep(args.delay)
