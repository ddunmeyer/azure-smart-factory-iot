using System.Globalization;
using System.Text.Json;
using Azure.Messaging.EventHubs;
using Azure.Messaging.ServiceBus;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Logging;

namespace SmartFactory.Functions;

/// <summary>
/// Alerting: Event Hub (cg-analytics) -> AnalyzeTelemetry -> Service Bus queue "equipment-alerts" -> ProcessEquipmentAlert.
/// </summary>
public class AlertFunctions(ILogger<AlertFunctions> logger)
{
    private static readonly double Threshold =
        double.TryParse(Environment.GetEnvironmentVariable("AlertTemperatureThreshold"),
            NumberStyles.Float, CultureInfo.InvariantCulture, out var v) ? v : 85.0;

    // Reads the SAME stream as ProcessTelemetry, but through consumer group cg-analytics,
    // so both functions see every event independently.
    // Every item in the returned array becomes one message on the equipment-alerts queue.
    [Function("AnalyzeTelemetry")]
    [ServiceBusOutput("equipment-alerts", Connection = "ServiceBusConnection")]
    public string[] AnalyzeTelemetry(
        [EventHubTrigger("iot-telemetry", Connection = "EventHubConnection", ConsumerGroup = "cg-analytics")] EventData[] events)
    {
        var alerts = new List<string>();

        foreach (var e in events)
        {
            Telemetry? t;
            try
            {
                t = JsonSerializer.Deserialize<Telemetry>(e.EventBody.ToString(), Json.Options);
            }
            catch (JsonException)
            {
                t = null;
            }

            if (t is null || string.IsNullOrWhiteSpace(t.DeviceId))
            {
                // Event Hubs has no dead-letter queue. Handle bad events in code
                // (log + skip here) instead of throwing, or the whole batch is lost
                // from this function's point of view once the checkpoint moves on.
                logger.LogError("[Alerts] Skipping malformed event seq={SequenceNumber}: {Body}",
                    e.SequenceNumber, e.EventBody.ToString());
                continue;
            }

            if (t.Temperature < Threshold)
            {
                logger.LogInformation("[Alerts] NORMAL {DeviceId} temp={Temperature}", t.DeviceId, t.Temperature);
                continue;
            }

            var alert = new EquipmentAlert
            {
                AlertId = "ALT-" + Guid.NewGuid().ToString("N")[..8].ToUpperInvariant(),
                DeviceId = t.DeviceId,
                Severity = t.Temperature >= 95 ? "CRITICAL" : "WARNING",
                Temperature = t.Temperature,
                Threshold = Threshold,
                ReadingTimestamp = t.Timestamp,
                SourceSequenceNumber = e.SequenceNumber,
                CreatedAt = DateTimeOffset.UtcNow
            };
            alerts.Add(JsonSerializer.Serialize(alert, Json.Options));

            logger.LogWarning("[Alerts] ALERT {Severity} {DeviceId} temp={Temperature} -> equipment-alerts ({AlertId})",
                alert.Severity, alert.DeviceId, alert.Temperature, alert.AlertId);
        }

        return alerts.ToArray();
    }

    // Fires once per alert on the equipment-alerts queue.
    [Function("ProcessEquipmentAlert")]
    public void ProcessEquipmentAlert(
        [ServiceBusTrigger("equipment-alerts", Connection = "ServiceBusConnection")] ServiceBusReceivedMessage message)
    {
        var alert = JsonSerializer.Deserialize<EquipmentAlert>(message.Body.ToString(), Json.Options)
                    ?? throw new InvalidOperationException("Empty alert message");

        logger.LogWarning(
            "[Alerts] {Severity} EQUIPMENT ALERT {AlertId}: device={DeviceId} type={Type} temp={Temperature} (DeliveryCount={DeliveryCount})",
            alert.Severity, alert.AlertId, alert.DeviceId, alert.Type, alert.Temperature, message.DeliveryCount);

        // Next steps (not built yet): create a maintenance ticket,
        // notify Teams/email, write to Cosmos DB, or send a SHUTDOWN command
        // to the device-commands queue.
        logger.LogInformation("[Alerts] Alert {AlertId} handled: maintenance ticket would be created here", alert.AlertId);
    }
}
