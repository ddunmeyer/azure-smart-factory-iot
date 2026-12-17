# Smart Factory Messaging on Azure (Event Hubs + Service Bus + Functions)

A proof of concept for real-time equipment monitoring. Machines stream sensor readings
(temperature, pressure, vibration, RPM) into Azure. Every reading is recorded, and any
reading over the limit becomes an alert that is handled once and never lost.

```
HTTP / devices ──► Event Hubs (iot-telemetry) ──┬─► ProcessTelemetry   (cg-logger: logs every reading)
                                                 └─► AnalyzeTelemetry   (cg-analytics: ≥ 85 °C → alert)
                                                          │
                                                          ▼
                                       Service Bus queue (equipment-alerts) ──► ProcessEquipmentAlert

HTTP commands ──► Service Bus queue (device-commands) ──► ProcessDeviceCommand  (retries, then dead-letter)
```

- **Event Hubs** is the stream: many readers, each with its own consumer group, can read
  every event; events are kept for replay.
- **Service Bus** is the work queue: each alert or command is handled once, retried on
  failure, dead-lettered after too many failures, with duplicate detection and topic
  routing (maintenance / operations / analytics subscriptions with SQL filters).
- **Azure Functions** (.NET 10 isolated worker, Flex Consumption) connect the two using
  trigger and output bindings, with no hand-written send or receive code.
- **Application Insights** traces every step end to end.

Alerts: **WARNING** at 85 °C or more, **CRITICAL** at 95 °C or more (app setting
`AlertTemperatureThreshold`).

## What's in the repo

| Path | Contents |
| --- | --- |
| `functions/` | The 7 C# functions: HTTP, Timer, Event Hub and Service Bus triggers |
| `python/` | Test clients: `eh_send.py`, `eh_receive.py`, `sb_send.py`, `sb_receive.py` |
| `samples/` | JSON bodies for the HTTP endpoints (normal, warning, critical, commands) |
| `smoke-test.ps1` | End-to-end test: real traffic down every path, 17 PASS/FAIL checks |
| `demo-warning.ps1` | Live console dashboard: pump-102 heats past 85 °C and Azure raises a WARNING |
| `azure-resources.example.ps1` | Template for your resource names, used by both scripts |

Log lines are tagged by area, `[Ingest]`, `[Telemetry]`, `[Alerts]` and `[Commands]`, so you
can filter them in the Log stream or in Application Insights.

## The functions

| Function | Triggered by | Writes to |
| --- | --- | --- |
| `IngestTelemetry` | HTTP POST `/api/telemetry` | Event Hub `iot-telemetry` |
| `GenerateTelemetry` | Timer, every 30 s (off by default) | Event Hub `iot-telemetry` |
| `ProcessTelemetry` | Event Hub, consumer group `cg-logger` | Logs |
| `AnalyzeTelemetry` | Event Hub, consumer group `cg-analytics` | Service Bus queue `equipment-alerts` |
| `ProcessEquipmentAlert` | Service Bus queue `equipment-alerts` | Logs (ticket placeholder) |
| `SendDeviceCommand` | HTTP POST `/api/device-command` | Service Bus queue `device-commands` |
| `ProcessDeviceCommand` | Service Bus queue `device-commands` | Logs; `FAIL` throws to show retries |

## Set it up

1. Create the Azure resources: a resource group; an Event Hubs namespace (Standard) with hub
   `iot-telemetry` (2 partitions) and consumer groups `cg-logger`, `cg-analytics`, `cg-python`;
   a Service Bus namespace (Standard) with queues `device-commands` (max delivery 3, duplicate
   detection) and `equipment-alerts`, plus topic `equipment-alerts-topic`; a storage account;
   and a Function App (.NET 10 isolated) with Application Insights.
2. Add app settings `EventHubConnection` and `ServiceBusConnection` to the Function App.
3. Python clients:
   ```
   cd python
   pip install -r requirements.txt
   copy .env.example .env      # paste your connection strings; .env is git-ignored
   ```
4. Deploy the functions:
   ```
   cd functions
   dotnet build
   func azure functionapp publish <your-function-app> --dotnet-isolated
   ```
5. Tell the scripts your resource names:
   ```
   copy azure-resources.example.ps1 azure-resources.ps1    # git-ignored
   ```
6. Test everything (`az login` first; the scripts look up the function key with the Azure CLI):
   ```
   powershell -ExecutionPolicy Bypass -File .\smoke-test.ps1
   ```

## Engineering notes

- **`EventData.EnqueuedTime` can crash in the isolated worker.** With
  Azure.Messaging.EventHubs 5.11.x the enqueued-time annotation arrives as `DateTime`, and the
  property throws `InvalidCastException`. `TelemetryFunctions.cs` reads it from
  `SystemProperties["x-opt-enqueued-time"]` instead.
- **Topic SQL filters read message properties, never the JSON body**, so the sender copies
  `severity` into an application property.
- **Some Service Bus-triggered runs never get a row in the App Insights `requests` table**,
  so failures are counted from the `exceptions` table instead.
- **At Information level, the host's Azure SDK logs drown the Log stream.** `host.json` keeps
  the default at Warning and the function logs at Information.

## Roadmap

- Connect real plant-floor sensors (IoT Hub / OPC UA gateway) in place of the simulator.
- Send alerts to the maintenance team in Microsoft Teams and on their phones.
- Keep every reading long term with Event Hubs Capture, then train a predictive-maintenance
  model on how temperature, vibration and RPM drift before a failure.

## Cost

Standard Event Hubs and Service Bus namespaces bill hourly, about $1 a day while idle.
