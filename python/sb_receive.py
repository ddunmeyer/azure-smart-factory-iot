"""Peek, receive or dead-letter messages from a Service Bus queue / subscription.

Examples
  python sb_receive.py --queue device-commands --peek            # look without removing
  python sb_receive.py --queue device-commands                   # receive + complete (removes)
  python sb_receive.py --queue device-commands --dlq --peek      # look at the dead-letter queue
  python sb_receive.py --queue device-commands --dead-letter     # receive and dead-letter on purpose
  python sb_receive.py --topic equipment-alerts-topic --subscription maintenance-sub
Note: stop the Function App first if you want to receive from a queue a function is also listening to.
"""
import argparse

from azure.servicebus import ServiceBusClient, ServiceBusSubQueue

from config import require

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("--queue")
p.add_argument("--topic")
p.add_argument("--subscription")
p.add_argument("--dlq", action="store_true", help="read the dead-letter sub-queue")
p.add_argument("--peek", action="store_true", help="peek only (message stays in the queue)")
p.add_argument("--dead-letter", action="store_true", help="move received messages to the DLQ")
p.add_argument("--max", type=int, default=10)
p.add_argument("--wait", type=int, default=5, help="seconds to wait for messages")
args = p.parse_args()
if not args.queue and not (args.topic and args.subscription):
    p.error("use --queue NAME, or --topic NAME --subscription NAME")

conn = require("SERVICEBUS_CONNECTION_STR")
sub_queue = ServiceBusSubQueue.DEAD_LETTER if args.dlq else None
where = args.queue or f"{args.topic}/{args.subscription}"
where += " [dead-letter]" if args.dlq else ""


def show(m):
    print("-" * 70)
    print(f"MessageId     : {m.message_id}")
    print(f"SequenceNumber: {m.sequence_number}   DeliveryCount: {m.delivery_count}")
    print(f"Enqueued      : {m.enqueued_time_utc}")
    if m.application_properties:
        props = {k.decode() if isinstance(k, bytes) else k: v.decode() if isinstance(v, bytes) else v
                 for k, v in m.application_properties.items()}
        print(f"Properties    : {props}")
    if m.dead_letter_reason:
        print(f"DLQ reason    : {m.dead_letter_reason}")
        print(f"DLQ detail    : {m.dead_letter_error_description}")
    print(f"Body          : {str(m)}")


with ServiceBusClient.from_connection_string(conn) as client:
    if args.queue:
        receiver = client.get_queue_receiver(args.queue, sub_queue=sub_queue, max_wait_time=args.wait)
    else:
        receiver = client.get_subscription_receiver(args.topic, args.subscription,
                                                    sub_queue=sub_queue, max_wait_time=args.wait)
    with receiver:
        if args.peek:
            msgs = receiver.peek_messages(max_message_count=args.max)
            print(f"PEEKED {len(msgs)} message(s) from {where} (nothing removed)")
            for m in msgs:
                show(m)
        else:
            msgs = receiver.receive_messages(max_message_count=args.max, max_wait_time=args.wait)
            print(f"RECEIVED {len(msgs)} message(s) from {where} (Peek-Lock)")
            for m in msgs:
                show(m)
                if args.dead_letter:
                    receiver.dead_letter_message(m, reason="ManualTest",
                                                 error_description="Dead-lettered by sb_receive.py")
                    print("  -> dead-lettered")
                else:
                    receiver.complete_message(m)
                    print("  -> completed (removed from queue)")
