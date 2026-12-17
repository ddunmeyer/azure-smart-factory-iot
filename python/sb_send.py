"""Send a JSON message to a Service Bus queue or topic.

Examples
  python sb_send.py --queue device-commands --device pump-101 --command RESTART
  python sb_send.py --queue device-commands --device pump-101 --command FAIL
  python sb_send.py --queue device-commands --message-id DUP-1 --command RESTART   (run twice: duplicate detection)
  python sb_send.py --topic equipment-alerts-topic --severity CRITICAL --device pump-102
"""
import argparse
import json
import uuid
from datetime import datetime, timezone

from azure.servicebus import ServiceBusClient, ServiceBusMessage

from config import require

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
target = p.add_mutually_exclusive_group(required=True)
target.add_argument("--queue", help="queue name, e.g. device-commands")
target.add_argument("--topic", help="topic name, e.g. equipment-alerts-topic")
p.add_argument("--device", default="pump-101")
p.add_argument("--command", default="RESTART", help="queue mode: RESTART | SHUTDOWN | FAIL")
p.add_argument("--severity", default="CRITICAL", help="topic mode: WARNING | CRITICAL | INFO")
p.add_argument("--temperature", type=float, default=96.5, help="topic mode: temperature in the alert")
p.add_argument("--message-id", help="fixed MessageId (to test duplicate detection)")
p.add_argument("--count", type=int, default=1)
args = p.parse_args()

conn = require("SERVICEBUS_CONNECTION_STR")

with ServiceBusClient.from_connection_string(conn) as client:
    sender = client.get_queue_sender(args.queue) if args.queue else client.get_topic_sender(args.topic)
    with sender:
        for i in range(args.count):
            if args.queue:
                body = {"commandId": f"CMD-PY-{uuid.uuid4().hex[:6].upper()}", "deviceId": args.device,
                        "command": args.command.upper(), "status": "QUEUED",
                        "queuedAt": datetime.now(timezone.utc).isoformat()}
                props = {"source": "python-test"}
            else:
                body = {"alertId": f"ALT-PY-{uuid.uuid4().hex[:6].upper()}", "deviceId": args.device,
                        "severity": args.severity.upper(), "type": "HIGH_TEMPERATURE",
                        "temperature": args.temperature}
                # Topic SQL filters read PROPERTIES, not the JSON body, so copy severity into a property.
                props = {"severity": args.severity.upper(), "source": "python-test"}

            msg = ServiceBusMessage(
                json.dumps(body),
                content_type="application/json",
                message_id=args.message_id or str(uuid.uuid4()),
                application_properties=props,
            )
            sender.send_messages(msg)
            print(f"SENT to {args.queue or args.topic}: MessageId={msg.message_id} props={props} body={json.dumps(body)}")
