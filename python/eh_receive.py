"""Read telemetry from Event Hubs through the consumer group cg-python.

Examples
  python eh_receive.py                    # read from the START of the stream for 20 s
  python eh_receive.py --latest --seconds 60   # only new events
Run it twice: you get the same events again. Event Hubs keeps events until retention
expires; readers only move their own position. (Service Bus removes a completed message.)
"""
import argparse
import threading
import time

from azure.eventhub import EventHubConsumerClient

from config import require

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--latest", action="store_true", help="start at the end of the stream")
p.add_argument("--seconds", type=int, default=20)
args = p.parse_args()

conn = require("EVENTHUB_CONNECTION_STR")
hub = require("EVENTHUB_NAME")
group = require("EVENTHUB_CONSUMER_GROUP")
count = 0


def on_event(partition_context, event):
    global count
    if event is None:
        return
    count += 1
    print(f"partition={partition_context.partition_id} seq={event.sequence_number} "
          f"key={event.partition_key} enqueued={event.enqueued_time:%H:%M:%S} body={event.body_as_str()}")


client = EventHubConsumerClient.from_connection_string(conn, consumer_group=group, eventhub_name=hub)
start = "@latest" if args.latest else "-1"   # "-1" = beginning of the retained stream
print(f"Reading '{hub}' via consumer group '{group}' from {'LATEST' if args.latest else 'START'} "
      f"for {args.seconds} s ...")
worker = threading.Thread(target=client.receive,
                          kwargs={"on_event": on_event, "starting_position": start}, daemon=True)
worker.start()
time.sleep(args.seconds)
client.close()
worker.join(timeout=10)
print(f"Done. {count} event(s) read.")
